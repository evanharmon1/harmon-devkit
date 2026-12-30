#!/usr/bin/env node
// recover-retained-round.mjs — closure-only worker for retained-round recovery.
// Structurally refuses to load or run from inside any Git working tree or
// repository (Invariant 1). Re-authenticates its extracted closure bytes
// against `verifierCommit`, then re-derives one retained confidence round from
// immutable Git history and retained receipts without mutating run files.

import { createHash } from 'node:crypto'
import { execFileSync, spawnSync } from 'node:child_process'
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const MAX_COMMITS = 128
const MAX_ROUNDS = 64
const MAX_GIT_BUFFER = 16 * 1024 * 1024
const CONFIDENCE_STAGES = new Set(['challenge', 'review'])
const SHA40 = /^[0-9a-f]{40}$/
const SAFE_ID = /^[A-Za-z0-9][A-Za-z0-9._-]*$/
const CODE_CHANGING_DISPOSITIONS = new Set(['fix', 'restructure', 'delete', 'split'])

const fail = (message) => { throw new Error(message) }
const sha256 = (data) => `sha256:${createHash('sha256').update(data).digest('hex')}`

// Sanitize process.env immediately so transitive spawns inside extracted
// support modules inherit the exact single environment (Invariant 3).
delete process.env.RESULT_SCHEMAS_DIR
process.env.GIT_NO_REPLACE_OBJECTS = '1'
process.env.GIT_TERMINAL_PROMPT = '0'
for (const k of Object.keys(process.env)) {
  if (/^GIT_(DIR|WORK_TREE|INDEX_FILE|COMMON_DIR|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX|CEILING_DIRECTORIES)$/.test(k)) {
    delete process.env[k]
  }
}

// Structural working-tree refusal at module load time (Invariant 1):
// never import or execute this module from inside any Git working tree or repo;
// proceed only when Git explicitly reports there is no repository.
const SELF_FILE = realpathSync(fileURLToPath(import.meta.url))
const SELF_CLOSURE_DIR = realpathSync(join(dirname(SELF_FILE), '../..'))
{
  const probe = spawnSync('git', ['--no-replace-objects', '-C', SELF_CLOSURE_DIR, 'rev-parse', '--git-dir'], {
    cwd: SELF_CLOSURE_DIR,
    env: { ...process.env, LC_ALL: 'C', LANG: 'C', LANGUAGE: 'C' },
    encoding: 'utf8',
    maxBuffer: MAX_GIT_BUFFER,
    // Matches GIT_NETWORK_TIMEOUT_MS; runs before prove-retained-origin.mjs is imported.
    timeout: 30_000,
  })
  if (!probe.error && probe.status === 0) {
    fail('recover-retained-round must run only from an extracted temporary closure, never from a Git working tree or repository')
  }
  const isNotRepo = !probe.error
    && probe.status === 128
    && (probe.stdout || '').trim() === ''
    && /^fatal: not a git repository\b/.test((probe.stderr || '').trim())
  if (!isNotRepo) {
    fail('recover-retained-round could not establish that the worker is outside a Git working tree or repository')
  }
}

// Import shared pure helpers from the extracted closure sibling only.
const {
  GIT_NETWORK_TIMEOUT_MS,
  MAX_FILE_BYTES,
  NARRATIVE_REDACTION_MODE,
  REDACTED_NARRATIVE_PLACEHOLDER,
  RECOVERY_KIND,
  assertCleanGit,
  assertCommit,
  canonicalDir,
  canonicalFile,
  canonicalJson,
  childEnv,
  gitRaw,
  gitText,
  indexVerified,
  listClosureEntriesFromCommit,
  selectGoverningVerification,
} = await import(pathToFileURL(join(SELF_CLOSURE_DIR, 'review/assets/prove-retained-origin.mjs')).href)

// Bound the extracted exit engine (memoized local Git plumbing plus potential
// lazy fetches of untouched/rename blobs in partial clones).
export const EXIT_ENGINE_TIMEOUT_MS = 4 * GIT_NETWORK_TIMEOUT_MS

function parseNameStatusZ(output) {
  const fields = output.split('\0').filter((f) => f !== '')
  const out = []
  for (let i = 0; i < fields.length;) {
    const status = fields[i]
    const pair = /^[RC]/.test(status)
    const source = fields[i + 1]
    const target = pair ? fields[i + 2] : source
    if (source === undefined || target === undefined) fail('malformed git diff --name-status -z output')
    i += pair ? 3 : 2
    out.push({ status, source, path: target })
  }
  return out
}

function parseHunks(diffText, label) {
  const hunks = []
  for (const line of diffText.split('\n')) {
    if (!line.startsWith('@@ ')) continue
    const m = /^@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@/.exec(line)
    if (!m) fail(`${label}: unparseable hunk header`)
    hunks.push({
      oldStart: Number(m[1]),
      oldCount: Number(m[2] ?? '1'),
      newStart: Number(m[3]),
      newCount: Number(m[4] ?? '1'),
    })
  }
  return hunks
}

// Matches run-record.mjs ledgerEntries: the same settings, from the closure's
// exit engine, and otherwise the same ambient Git config.
function computeGitLedger(repoRoot, roundNum, fromSha, toSha, { LEDGER_DIFF, ledgerDiffEnv }) {
  // gitText passes process.env on; only the diffs of these rows get the settings.
  const outerEnv = process.env
  process.env = { ...outerEnv, ...ledgerDiffEnv(fromSha) }
  try { return gitLedgerRows(repoRoot, roundNum, fromSha, toSha, [...LEDGER_DIFF, '-M']) } finally { process.env = outerEnv }
}

function gitLedgerRows(repoRoot, roundNum, fromSha, toSha, base) {
  const entries = []
  for (const item of parseNameStatusZ(gitText(repoRoot, [...base, '--name-status', '-z', fromSha, toSha], { timeout: GIT_NETWORK_TIMEOUT_MS }))) {
    if (item.status === 'D') continue
    const renamed = /^[RC]/.test(item.status)
    const entry = {
      round: roundNum,
      path: item.path,
      added_lines: [],
      deleted_lines: [],
      renamed_from: item.status.startsWith('R') ? item.source : null,
    }
    const hunks = parseHunks(
      gitText(repoRoot, [
        ...base, '--unified=0', '--src-prefix=a/', '--dst-prefix=b/', fromSha, toSha, '--',
        ...(renamed ? [`:(literal)${item.source}`] : []), `:(literal)${item.path}`,
      ], { timeout: GIT_NETWORK_TIMEOUT_MS }),
      `ledger r${roundNum}`,
    )
    for (const h of hunks) {
      for (let i = 0; i < h.oldCount; i += 1) entry.deleted_lines.push(h.oldStart + i)
      for (let i = 0; i < h.newCount; i += 1) entry.added_lines.push(h.newStart + i)
    }
    entries.push(entry)
  }
  return entries
}

const sortLedger = (entries) => [...entries].sort(
  (a, b) => a.round - b.round
    || a.path.localeCompare(b.path)
    || String(a.renamed_from ?? '').localeCompare(String(b.renamed_from ?? '')),
)

export function redactPassesNarrative(passes) {
  return passes.map((envelope) => {
    const clone = JSON.parse(JSON.stringify(envelope))
    if (Array.isArray(clone?.payload?.findings)) {
      clone.payload.findings = clone.payload.findings.map((f) => ({ ...f, evidence: REDACTED_NARRATIVE_PLACEHOLDER }))
    }
    if (Array.isArray(clone?.payload?.attack_scenarios)) {
      clone.payload.attack_scenarios = clone.payload.attack_scenarios.map((s) => ({ ...s, description: REDACTED_NARRATIVE_PLACEHOLDER }))
    }
    return clone
  })
}

export function redactAdjudicationEntries(entries) {
  return entries.map((entry) => ({
    ...entry,
    ...(entry.match_reason !== undefined && { match_reason: REDACTED_NARRATIVE_PLACEHOLDER }),
    reason: REDACTED_NARRATIVE_PLACEHOLDER,
    evidence: REDACTED_NARRATIVE_PLACEHOLDER,
    override: entry.override && typeof entry.override === 'object' && !Array.isArray(entry.override)
      ? { ...entry.override, reason: REDACTED_NARRATIVE_PLACEHOLDER }
      : entry.override,
  }))
}

export function redactAdjudicationNarrative(adjudication) {
  return {
    ...JSON.parse(JSON.stringify(adjudication)),
    adjudications: redactAdjudicationEntries(adjudication.adjudications ?? []),
  }
}

function verifySelfExtractedClosure({ toolRepo, verifierCommit, expectedClosureSha256 }) {
  const toolRoot = canonicalDir(toolRepo, 'toolRepo')
  assertCleanGit(toolRoot)
  assertCommit(toolRoot, verifierCommit, 'verifier commit')
  const { entries } = listClosureEntriesFromCommit(toolRoot, verifierCommit)

  const onDisk = []
  const walk = (dir) => {
    for (const item of readdirSync(dir, { withFileTypes: true })) {
      const full = join(dir, item.name)
      const st = lstatSync(full)
      if (st.isSymbolicLink()) fail(`extracted closure contains symlink: ${full}`)
      if (st.isDirectory()) walk(full)
      else if (st.isFile()) onDisk.push(relative(SELF_CLOSURE_DIR, full).split('\\').join('/'))
      else fail(`extracted closure contains non-regular file: ${full}`)
    }
  }
  walk(SELF_CLOSURE_DIR)
  onDisk.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0))

  if (onDisk.length !== entries.length) {
    fail(`extracted closure file count mismatch: expected ${entries.length}, found ${onDisk.length}`)
  }
  const manifestHash = createHash('sha256')
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]
    if (onDisk[i] !== entry.relPath) {
      fail(`extracted closure path mismatch: expected ${entry.relPath}, found ${onDisk[i]}`)
    }
    const diskBytes = readFileSync(join(SELF_CLOSURE_DIR, entry.relPath))
    const gitBytes = gitRaw(toolRoot, ['cat-file', 'blob', entry.oid], { encoding: 'buffer', timeout: GIT_NETWORK_TIMEOUT_MS }).stdout
    if (!diskBytes.equals(gitBytes)) {
      fail(`extracted closure bytes differ from commit ${verifierCommit} at ${entry.relPath}`)
    }
    manifestHash.update(`${entry.mode} ${entry.relPath}\0${sha256(diskBytes)}\n`, 'utf8')
  }
  const recomputedDigest = `sha256:${manifestHash.digest('hex')}`
  if (recomputedDigest !== expectedClosureSha256) {
    fail(`extracted closure digest mismatch: expected ${expectedClosureSha256}, computed ${recomputedDigest}`)
  }
  return { closureDir: SELF_CLOSURE_DIR, toolRoot, verifierCommit, closureSha256: recomputedDigest }
}

function extractCommitBlobIfPresent(repoRoot, commit, relPath, destPath) {
  const entries = gitText(repoRoot, [
    '-c', 'core.quotePath=false', 'ls-tree', '--full-tree', '-z', commit, '--', `:(literal)${relPath}`,
  ], { timeout: GIT_NETWORK_TIMEOUT_MS }).split('\0').filter(Boolean)
  if (entries.length === 0) return false
  if (entries.length !== 1) fail(`unexpected ls-tree result for ${relPath} at ${commit}`)
  const tab = entries[0].indexOf('\t')
  const [mode, type, oid] = entries[0].slice(0, tab).split(' ')
  if (entries[0].slice(tab + 1) !== relPath || type !== 'blob' || (mode !== '100644' && mode !== '100755') || !SHA40.test(oid)) {
    fail(`${relPath} at ${commit} is not a regular file blob`)
  }
  const size = Number(gitText(repoRoot, ['cat-file', '-s', oid], { timeout: GIT_NETWORK_TIMEOUT_MS }).trim())
  if (!Number.isSafeInteger(size) || size < 0 || size > MAX_FILE_BYTES) {
    fail(`${relPath} at ${commit} exceeds ${MAX_FILE_BYTES}-byte bound`)
  }
  writeFileSync(destPath, gitRaw(repoRoot, ['cat-file', 'blob', oid], { encoding: 'buffer', timeout: GIT_NETWORK_TIMEOUT_MS }).stdout, { flag: 'wx', mode: 0o600 })
  return true
}

function buildUnverifiedReason({ finding, te, droppedRounds, priorById }) {
  const parts = []
  if (droppedRounds.length > 0) {
    parts.push(`ancestry filtering dropped earlier round(s) ${droppedRounds.join(', ')}`)
  }
  if (te.provenance_status === 'unverified') {
    const anchor = Number.isInteger(finding.line) ? `${finding.path}:${finding.line}` : finding.path
    parts.push(`provenance unverified at ${anchor} (its history is missing, grafted, in conflict with the change ledger, or not completely readable)`)
  }
  if (te.fingerprint_status === 'unverified') {
    const m = /^(repeat-of|supersedes):(.+)$/.exec(finding.fingerprint ?? '')
    if (m) {
      const targetId = m[2]
      const target = priorById.get(targetId)
      if (!target) {
        parts.push(`fingerprint unverified (referenced id ${JSON.stringify(targetId)} is not a known earlier finding)`)
      } else if (CODE_CHANGING_DISPOSITIONS.has(target.disposition)) {
        parts.push(`fingerprint unverified (${finding.fingerprint} names fixed earlier finding at ${target.path}:${target.line} with disposition ${JSON.stringify(target.disposition)} and lacks ledger fix proof at ${finding.path}:${finding.line})`)
      } else {
        parts.push(`fingerprint unverified (${finding.fingerprint} could not be proven against ${target.path}:${target.line})`)
      }
    } else {
      parts.push(`fingerprint unverified (${JSON.stringify(finding.fingerprint)})`)
    }
  }
  return parts.join('; ') || 'unverified under trusted verifier'
}

// Invariant 7: take the retained heads chain's explicit root when it is an
// ancestor of `head`, or a missing-entry terminal only when no merge commit
// lies between and the map has exactly one explicit root of which that
// terminal is an ancestor; otherwise refuse naming stage and round. Never guess default.
function resolveHistoricalHeadsChain(laneRoot, retainedHeads, head, stage, round) {
  if (!retainedHeads || typeof retainedHeads !== 'object' || Array.isArray(retainedHeads) || !Object.hasOwn(retainedHeads, head)) {
    fail(`cannot establish historical base for ${stage} round ${round} from retained heads.json chain: missing reviewed head ${head}`)
  }
  const roots = Object.keys(retainedHeads).filter(
    (k) => retainedHeads[k] && typeof retainedHeads[k] === 'object' && !Array.isArray(retainedHeads[k]) && retainedHeads[k].parent === null,
  )
  const roundHeadsMap = {}
  const chainOrder = []
  const seenHeads = new Set()
  let cur = head
  let sawMerge = false
  let historicalMergeBase = null

  while (cur !== null) {
    if (seenHeads.has(cur) || chainOrder.length > MAX_COMMITS) fail(`heads.json chain invalid or exceeds ${MAX_COMMITS} commits`)
    seenHeads.add(cur)
    assertCommit(laneRoot, cur, 'heads.json commit')
    chainOrder.push(cur)
    if (!Object.hasOwn(retainedHeads, cur)) {
      roundHeadsMap[cur] = { parent: null }
      if (roots.length === 1 && SHA40.test(roots[0]) && gitRaw(laneRoot, ['merge-base', '--is-ancestor', roots[0], head], { allow: [0, 1] }).status === 0) {
        assertCommit(laneRoot, roots[0], 'heads.json root')
        historicalMergeBase = roots[0]
      } else if (
        !sawMerge
        && roots.length === 1
        && SHA40.test(roots[0])
        && gitRaw(laneRoot, ['merge-base', '--is-ancestor', cur, roots[0]], { allow: [0, 1] }).status === 0
      ) {
        assertCommit(laneRoot, roots[0], 'heads.json root')
        historicalMergeBase = cur
      } else {
        fail(`cannot establish historical base for ${stage} round ${round} from retained heads.json chain`)
      }
      break
    }
    const entry = retainedHeads[cur]
    if (!entry || typeof entry !== 'object' || Array.isArray(entry) || !Object.hasOwn(entry, 'parent')) {
      fail(`heads.json entry for ${cur} is malformed`)
    }
    if (entry.parent !== null) {
      if (typeof entry.parent !== 'string' || !SHA40.test(entry.parent)) fail(`heads.json parent for ${cur} is malformed`)
      const parts = gitText(laneRoot, ['rev-list', '--parents', '-n', '1', cur]).trim().split(/\s+/)
      if ((parts[1] ?? null) !== entry.parent) {
        fail(`heads.json parent mismatch at ${cur}: recorded ${entry.parent}, Git first-parent is ${parts[1] ?? null}`)
      }
      if (parts.length > 2) sawMerge = true
      roundHeadsMap[cur] = { parent: entry.parent }
      cur = entry.parent
    } else {
      if (roots.length !== 1 || roots[0] !== cur) {
        fail(`cannot establish historical base for ${stage} round ${round} from retained heads.json chain`)
      }
      roundHeadsMap[cur] = { parent: null }
      historicalMergeBase = cur
      cur = null
    }
  }
  return { roundHeadsMap, chainIndex: new Map(chainOrder.map((sha, i) => [sha, i])), historicalMergeBase }
}

async function runRecoveryWithClosure({
  closure,
  repoRoot: repoRootArg,
  conductorRoot: conductorRootArg = null,
  runPath: runPathArg,
  stage,
  round,
  head,
  findingId = null,
  redactNarrative = false,
}) {
  if (!CONFIDENCE_STAGES.has(stage)) fail(`stage must be challenge or review, got ${JSON.stringify(stage)}`)
  if (!Number.isSafeInteger(round) || round < 2 || round > MAX_ROUNDS) fail(`round must be an integer in 2..${MAX_ROUNDS}`)
  if (typeof head !== 'string' || !SHA40.test(head)) fail('head must be a 40-char commit SHA')
  if (findingId !== null && (typeof findingId !== 'string' || !findingId)) fail('findingId must be a non-empty string when supplied')
  if (typeof redactNarrative !== 'boolean') fail('redactNarrative must be a boolean')

  const supportDir = join(closure.closureDir, 'dev-flow-support/assets')
  const validatorPath = join(supportDir, 'validate-result-schemas.mjs')
  const exitEnginePath = join(supportDir, 'dev-flow-exit.mjs')
  const { validateFile, readJson, branchHead } = await import(
    pathToFileURL(join(supportDir, 'run-record.mjs')).href
  )
  const ledgerDiff = await import(pathToFileURL(exitEnginePath).href)

  const normalizedRepoRoot = canonicalDir(repoRootArg, 'repoRoot')
  const normalizedConductorRoot = conductorRootArg ? canonicalDir(conductorRootArg, 'conductorRoot') : normalizedRepoRoot
  const runPath = canonicalFile(runPathArg, 'runPath')
  const runDir = dirname(runPath)

  try {
    validateFile('run', runPath, 'run record')
  } catch {
    fail(`retained run record does not validate for ${stage} round ${round}`)
  }
  const run = readJson(runPath, 'run.json')
  if (typeof run.run_id !== 'string' || !SAFE_ID.test(run.run_id) || !run.stage_transitions?.some((t) => t.stage === stage)) {
    fail(`run.json does not record stage ${stage}`)
  }

  let lane = { repoRoot: normalizedRepoRoot, head: null }
  if (existsSync(join(runDir, 'branch.json'))) {
    try {
      lane = branchHead(runDir, normalizedConductorRoot, (file, args, options) => (
        execFileSync(file, args, file === 'git' ? { ...options, timeout: GIT_NETWORK_TIMEOUT_MS } : options)
      ))
    } catch {
      fail(`lane binding for retained run could not be established for ${stage} round ${round}`)
    }
  }
  const laneRoot = canonicalDir(lane.repoRoot, 'laneRoot')
  assertCleanGit(laneRoot)

  // Invariant 8: confine every receipt name before any read or snapshot write.
  const expectedRole = stage === 'challenge' ? 'challenger' : 'reviewer'
  const byRound = new Map()
  const seenPass = new Set()
  const seenFindings = new Set()
  const passMetaByName = new Map()
  for (const r of (run.receipts ?? []).filter((e) => e.kind === 'pass')) {
    if (typeof r.file !== 'string' || !SAFE_ID.test(r.file)) {
      fail(`unsafe pass receipt name ${JSON.stringify(r.file)}`)
    }
    if (seenPass.has(r.file)) fail(`duplicate pass receipt ${r.file}`)
    seenPass.add(r.file)
    const passPath = join(runDir, 'passes', `${r.file}.json`)
    const env = readJson(passPath, `pass ${r.file}`)
    passMetaByName.set(r.file, { passPath, envelope: env })
    for (const f of env?.payload?.findings ?? []) {
      if (typeof f?.id !== 'string' || seenFindings.has(f.id)) {
        fail(`duplicate or invalid finding id ${JSON.stringify(f?.id)}`)
      }
      seenFindings.add(f.id)
    }
    if (env.role === 'integrator' || env.payload?.stage !== stage) continue
    if (
      env.status !== 'completed'
      || env.role !== expectedRole
      || env.run?.run_id !== run.run_id
      || env.run?.initiated_by !== run.initiated_by
      || env.head !== env.payload?.reviewed_head
      || !SHA40.test(env.head)
    ) {
      fail(`receipted pass ${r.file} fails scope binding`)
    }
    if (env.payload.round > round) continue
    const v = spawnSync(
      process.execPath,
      [validatorPath, 'envelope', passPath, '--run-id', run.run_id, '--initiated-by', run.initiated_by],
      { env: childEnv(), encoding: 'utf8', maxBuffer: MAX_GIT_BUFFER },
    )
    if (v.error || v.status !== 0) fail(`receipted pass ${r.file} failed envelope validation`)
    if (!byRound.has(env.payload.round)) byRound.set(env.payload.round, [])
    byRound.get(env.payload.round).push({ name: r.file, path: passPath, envelope: env })
  }

  const roundHeads = []
  for (let r = 1; r <= round; r += 1) {
    const list = byRound.get(r)
    if (!list?.length) fail(`missing receipted pass for ${stage} round ${r}`)
    const rh = list[0].envelope.head
    if (list.some((p) => p.envelope.head !== rh)) fail(`conflicting reviewed_head values in ${stage} round ${r}`)
    if (r === round && rh !== head) fail(`round ${stage}-r${round} head ${rh} does not match requested --head ${head}`)
    assertCommit(laneRoot, rh, `${stage} round ${r} head`)
    roundHeads.push({ round: r, head: rh })
  }

  const adjudicationsByRound = new Map()
  const priorById = new Map()
  for (const rh of roundHeads) {
    const adjPath = join(runDir, 'adjudications', `${stage}-r${rh.round}.json`)
    if (!existsSync(adjPath)) fail(`missing retained adjudication for ${stage} round ${rh.round}`)
    const adj = readJson(adjPath, `adjudication ${stage}-r${rh.round}`)
    if (adj.run_id !== run.run_id || adj.stage !== stage || adj.round !== rh.round || adj.reviewed_head !== rh.head) {
      fail(`adjudication ${stage}-r${rh.round} scope mismatch`)
    }
    const roundPasses = byRound.get(rh.round)
    const av = spawnSync(
      process.execPath,
      [
        validatorPath, 'adjudication', adjPath,
        ...roundPasses.flatMap((rp) => ['--pass', rp.path]),
        '--run-id', run.run_id, '--initiated-by', run.initiated_by,
      ],
      { env: childEnv(), encoding: 'utf8', maxBuffer: MAX_GIT_BUFFER },
    )
    if (av.error || av.status !== 0) fail(`adjudication ${stage}-r${rh.round} failed schema/pass binding validation`)
    adjudicationsByRound.set(rh.round, { path: adjPath, doc: adj })
    if (rh.round < round) {
      const dispMap = new Map((adj.adjudications ?? []).flatMap((entry) =>
        (entry.sources ?? [entry]).map((source) => [source.finding_id, entry.disposition])))
      for (const rp of roundPasses) {
        for (const f of rp.envelope.payload.findings) {
          priorById.set(f.id, { ...f, round: rh.round, disposition: dispMap.get(f.id) ?? null })
        }
      }
    }
  }

  const targetPasses = byRound.get(round)
  const adjudication = adjudicationsByRound.get(round).doc

  // Invariant 5: single governing-artifact selector.
  const gov = selectGoverningVerification(runDir, stage, { recoveryRound: round })
  const governingById = gov.byId

  for (const rh of roundHeads) {
    const vr = gov.verification.rounds.find((x) => x.round === rh.round)
    if (!vr || vr.status !== 'complete' || vr.reviewed_head !== rh.head) {
      fail(`verification.${stage}.json conflicts with receipted round ${rh.round}`)
    }
    const roundPasses = byRound.get(rh.round)
    if (!Array.isArray(vr.passes) || vr.passes.length !== roundPasses.length) {
      fail(`verification.${stage}.json round ${rh.round} passes count conflicts with receipted passes`)
    }
    for (const rp of roundPasses) {
      const vp = vr.passes.find((p) => p?.name === rp.name)
      if (!vp || canonicalJson(vp.envelope) !== canonicalJson(rp.envelope)) {
        fail(`verification.${stage}.json round ${rh.round} pass ${rp.name} envelope conflicts with receipted pass`)
      }
    }
    // Invariant 6: compare retained adjudication for every earlier round
    // regardless of the verification file's has_adjudication flag.
    if (rh.round < round || vr.has_adjudication === true) {
      const retainedAdj = adjudicationsByRound.get(rh.round).doc
      if (
        vr.has_adjudication !== true
        || !vr.adjudication
        || typeof vr.adjudication !== 'object'
        || Array.isArray(vr.adjudication)
        || canonicalJson(vr.adjudication) !== canonicalJson(retainedAdj)
      ) {
        fail(`adjudication ${stage}-r${rh.round} conflicts with governing verification.${stage}.json adjudication`)
      }
    }
  }

  const roundFindings = targetPasses.flatMap((p) => p.envelope.payload.findings)
  const adjudicatedIds = new Set((adjudication.adjudications ?? []).flatMap((entry) => entry.sources ?? [entry]).map((source) => source.finding_id))
  if (findingId !== null && !roundFindings.some((f) => f.id === findingId)) {
    fail(`finding ${findingId} is not in ${stage}-r${round}`)
  }

  const vRoundFindings = new Map(
    (gov.verification.rounds.find((x) => x.round === round)?.findings ?? []).map((f) => [f.id, f]),
  )
  const unverifiedIds = []
  for (const f of roundFindings) {
    if (!adjudicatedIds.has(f.id)) fail(`finding ${f.id} is missing from adjudication`)
    const ge = governingById.get(f.id)
    if (!ge) fail(`governing verification omits finding ${f.id}`)
    const vrf = vRoundFindings.get(f.id)
    if (
      !vrf
      || vrf.provenance_status !== ge.provenance_status
      || vrf.verified_provenance !== ge.verified_provenance
      || vrf.fingerprint_status !== ge.fingerprint_status
      || vrf.verified_fingerprint !== ge.verified_fingerprint
    ) {
      fail(`verification.${stage}.json top-level and round entries disagree on finding ${f.id}`)
    }
    if (ge.provenance_status === 'unverified' || ge.fingerprint_status === 'unverified') {
      unverifiedIds.push(f.id)
    }
  }
  if (unverifiedIds.length === 0) {
    if (findingId !== null) {
      const ge = governingById.get(findingId)
      fail(`finding ${findingId} is not unverified (provenance=${ge.provenance_status}, fingerprint=${ge.fingerprint_status})`)
    }
    fail(`no unverified findings in ${stage}-r${round}`)
  }
  if (findingId !== null && !unverifiedIds.includes(findingId)) {
    const ge = governingById.get(findingId)
    fail(`finding ${findingId} is not unverified (provenance=${ge.provenance_status}, fingerprint=${ge.fingerprint_status})`)
  }

  if (lane.head !== null && gitRaw(laneRoot, ['merge-base', '--is-ancestor', head, lane.head], { allow: [0, 1] }).status !== 0) {
    fail(`target head ${head} is not an ancestor of run branch tip ${lane.head}`)
  }
  const retainedHeads = readJson(join(runDir, 'heads.json'), 'heads.json')
  const { roundHeadsMap, chainIndex, historicalMergeBase } = resolveHistoricalHeadsChain(
    laneRoot, retainedHeads, head, stage, round,
  )

  const retainedRoundHeads = []
  const droppedRounds = []
  let prevIdx = Infinity
  for (const rh of roundHeads) {
    if (rh.round === round) {
      retainedRoundHeads.push(rh)
      continue
    }
    const isAnc = gitRaw(laneRoot, ['merge-base', '--is-ancestor', rh.head, head], { allow: [0, 1] }).status === 0
    if (!isAnc || !chainIndex.has(rh.head)) {
      droppedRounds.push(rh.round)
      continue
    }
    const idx = chainIndex.get(rh.head)
    if (idx > prevIdx) fail(`round ${rh.round} head ${rh.head} violates first-parent history order`)
    prevIdx = idx
    retainedRoundHeads.push(rh)
  }

  const roundHistory = []
  for (let i = 0; i < retainedRoundHeads.length - 1; i += 1) {
    roundHistory.push(...computeGitLedger(
      laneRoot,
      retainedRoundHeads[i].round,
      retainedRoundHeads[i].head,
      retainedRoundHeads[i + 1].head,
      ledgerDiff,
    ))
  }
  const historyPath = join(runDir, `history.${stage}.json`)
  if (existsSync(historyPath) && droppedRounds.length === 0) {
    const retainedHistory = readJson(historyPath, `history.${stage}.json`)
    if (!Array.isArray(retainedHistory)) fail(`history.${stage}.json must be an array`)
    const actualPrior = retainedHistory.filter((e) => e.round < round)
    if (canonicalJson(sortLedger(actualPrior)) !== canonicalJson(sortLedger(roundHistory))) {
      fail(`history.${stage}.json conflicts with immutable Git diffs across ${stage} rounds 1..${round}`)
    }
  }

  const runPolicy = readJson(join(runDir, 'policy.json'), 'policy.json')
  const rigor = runPolicy?.rigor?.level
  if (typeof rigor !== 'string' || !rigor) fail('policy.json is missing rigor.level for trusted re-derivation')

  // Invariant 8: exclusive snapshot files, stage_transitions copied whole.
  const snapDir = mkdtempSync(join(tmpdir(), 'devflow-recovery-snap-'))
  chmodSync(snapDir, 0o700)
  try {
    mkdirSync(join(snapDir, 'passes'), { recursive: true, mode: 0o700 })
    mkdirSync(join(snapDir, 'adjudications'), { recursive: true, mode: 0o700 })

    const allReceipts = run.receipts ?? []
    const targetPassNames = new Set(targetPasses.map((rp) => rp.name))
    let lastTargetIdx = -1
    for (let i = 0; i < allReceipts.length; i += 1) {
      if (allReceipts[i].kind === 'pass' && targetPassNames.has(allReceipts[i].file)) lastTargetIdx = i
    }
    if (lastTargetIdx < 0) fail(`run.json receipts omit ${stage} round ${round} passes`)

    const snapReceipts = []
    const includedPasses = []
    for (let i = 0; i <= lastTargetIdx; i += 1) {
      const entry = allReceipts[i]
      if (entry.kind === 'transition') {
        snapReceipts.push(entry)
      } else if (entry.kind === 'pass') {
        const meta = passMetaByName.get(entry.file)
        if (!meta) fail(`missing pass file for receipt ${entry.file}`)
        if (meta.envelope.payload?.stage === stage && meta.envelope.payload?.round > round) continue
        snapReceipts.push(entry)
        includedPasses.push({ name: entry.file, path: meta.passPath, envelope: meta.envelope })
      }
    }
    for (const ip of includedPasses) {
      writeFileSync(join(snapDir, 'passes', `${ip.name}.json`), readFileSync(ip.path), { flag: 'wx', mode: 0o600 })
    }
    const copiedAdj = new Set()
    for (const ip of includedPasses) {
      const pStage = ip.envelope.payload?.stage
      const pRound = ip.envelope.payload?.round
      if (!CONFIDENCE_STAGES.has(pStage) || !Number.isSafeInteger(pRound) || pRound < 1 || pRound > MAX_ROUNDS) continue
      const key = `${pStage}-r${pRound}.json`
      if (copiedAdj.has(key)) continue
      const src = join(runDir, 'adjudications', key)
      if (existsSync(src)) {
        writeFileSync(join(snapDir, 'adjudications', key), readFileSync(src), { flag: 'wx', mode: 0o600 })
        copiedAdj.add(key)
      }
    }

    const snapSlotFailures = (run.slot_failures ?? []).filter((sf) => sf.stage !== stage || sf.round <= round)
    const snapRun = {
      ...JSON.parse(JSON.stringify(run)),
      receipts: snapReceipts,
      slot_failures: snapSlotFailures,
      outcome: null,
      outcome_transitions: [],
      promotion: null,
      evidence_comments: [],
      evidence_registrations: [],
    }
    writeFileSync(join(snapDir, 'run.json'), `${JSON.stringify(snapRun, null, 2)}\n`, { flag: 'wx', mode: 0o600 })
    writeFileSync(join(snapDir, 'policy.json'), readFileSync(join(runDir, 'policy.json')), { flag: 'wx', mode: 0o600 })
    const snapHeadsPath = join(snapDir, 'heads.json')
    const snapHistoryPath = join(snapDir, `history.${stage}.json`)
    writeFileSync(snapHeadsPath, `${JSON.stringify(roundHeadsMap, null, 2)}\n`, { flag: 'wx', mode: 0o600 })
    writeFileSync(snapHistoryPath, `${JSON.stringify(roundHistory, null, 2)}\n`, { flag: 'wx', mode: 0o600 })

    const mbPolicyPath = join(snapDir, 'merge-base.devflow.toml')
    const headPolicyPath = join(snapDir, 'head.devflow.toml')
    const hasMbPolicy = extractCommitBlobIfPresent(laneRoot, historicalMergeBase, '.devflow.toml', mbPolicyPath)
    const hasHeadPolicy = extractCommitBlobIfPresent(laneRoot, head, '.devflow.toml', headPolicyPath)
    const policyArgs = [
      '--policy', hasHeadPolicy ? headPolicyPath : join(snapDir, 'absent.devflow.toml'),
      ...(hasMbPolicy ? ['--merge-base-policy', mbPolicyPath] : (hasHeadPolicy ? ['--merge-base-policy-absent'] : [])),
    ]
    const registryPath = join(snapDir, 'agent-registry.json')
    if (run.finder_selection?.length && extractCommitBlobIfPresent(laneRoot, historicalMergeBase, 'agent-registry.json', registryPath)) {
      policyArgs.push('--registry', registryPath, '--merge-base-registry', registryPath)
    }

    const exitArgs = [
      exitEnginePath,
      '--run', snapDir,
      '--stage', stage,
      ...policyArgs,
      '--rigor', rigor,
      '--current-head', head,
      '--repo-root', laneRoot,
      '--history', snapHistoryPath,
      '--heads', snapHeadsPath,
      '--validator', validatorPath,
      '--verification-only',
      '--json',
    ]
    const res = spawnSync(process.execPath, exitArgs, {
      cwd: closure.closureDir,
      env: childEnv(),
      encoding: 'utf8',
      maxBuffer: MAX_GIT_BUFFER,
      timeout: EXIT_ENGINE_TIMEOUT_MS,
    })
    // Invariant 11: never echo child verifier stdout or stderr into errors.
    if (res.error?.code === 'ETIMEDOUT') {
      fail(`trusted verifier timed out for ${stage} round ${round} after ${EXIT_ENGINE_TIMEOUT_MS}ms`)
    }
    if (res.error || res.status !== 0) {
      fail(`trusted verifier failed for ${stage} round ${round} (exit ${res.status ?? 'unknown'})`)
    }
    let doc
    try { doc = JSON.parse(res.stdout) }
    catch { fail(`trusted verifier returned invalid JSON for ${stage} round ${round}`) }
    if (
      doc?.stage !== stage
      || !Array.isArray(doc?.verified_findings)
      || (doc.diagnostics ?? []).some((d) => d?.level === 'reject')
    ) {
      fail(`trusted verifier returned an invalid verification projection for ${stage} round ${round}`)
    }

    const teById = indexVerified(doc.verified_findings, 'trusted verifier')
    const corrByKey = new Map((doc.corrections ?? []).map((c) => [`${c.finding_id}:${c.field}`, c.evidence]))
    const recoveredFindings = []
    const resolvedById = new Map()

    for (const f of roundFindings) {
      const ge = governingById.get(f.id)
      const te = teById.get(f.id)
      if (!te) {
        fail(`finding ${f.id} could not be recovered: omitted from trusted re-derivation${droppedRounds.length ? ` (ancestry filtering dropped earlier round(s) ${droppedRounds.join(', ')})` : ''}`)
      }
      if (te.provenance_status === 'unverified' || te.fingerprint_status === 'unverified') {
        const reason = buildUnverifiedReason({ finding: f, te, droppedRounds, priorById })
        fail(`finding ${f.id} cannot be recovered: ${reason}`)
      }
      resolvedById.set(f.id, {
        provenance: te.verified_provenance,
        provenance_status: te.provenance_status,
        fingerprint: te.verified_fingerprint,
        fingerprint_status: te.fingerprint_status,
      })
      if (ge.provenance_status === 'unverified' || ge.fingerprint_status === 'unverified') {
        const provReason = te.provenance_status === 'corrected' ? (corrByKey.get(`${f.id}:provenance`) ?? null) : null
        const fpReason = te.fingerprint_status === 'corrected' ? (corrByKey.get(`${f.id}:fingerprint`) ?? null) : null
        recoveredFindings.push({
          finding_id: f.id,
          legacy_provenance_status: ge.provenance_status,
          provenance_status: te.provenance_status,
          verified_provenance: te.verified_provenance,
          legacy_fingerprint_status: ge.fingerprint_status,
          fingerprint_status: te.fingerprint_status,
          verified_fingerprint: te.verified_fingerprint,
          ...(provReason ? { provenance_correction_reason: provReason } : {}),
          // A decided origin the finder had already claimed is no correction.
          ...(te.provenance_status === 'verified' && te.provenance_reason ? { provenance_reason: te.provenance_reason } : {}),
          ...(fpReason ? { fingerprint_correction_reason: fpReason } : {}),
        })
      }
    }

    const findingAttributions = roundFindings.map((f) => {
      const r = resolvedById.get(f.id)
      return {
        id: f.id,
        provenance: r.provenance,
        provenance_status: r.provenance_status,
        fingerprint: r.fingerprint,
        fingerprint_status: r.fingerprint_status,
      }
    })

    const projectedPasses = targetPasses.map(({ envelope }) => {
      const clone = JSON.parse(JSON.stringify(envelope))
      clone.payload.findings = clone.payload.findings.map((f) => {
        const r = resolvedById.get(f.id)
        return { ...f, provenance: r.provenance, fingerprint: r.fingerprint }
      })
      return clone
    })

    // Invariant 9: recovery record holds only verifier commit, closure digest,
    // and recovered findings. No historical exit decision is emitted.
    const recoveryRecord = {
      schema: 1,
      kind: RECOVERY_KIND,
      verifier_commit: closure.verifierCommit,
      verifier_closure_sha256: closure.closureSha256,
      recovered_findings: recoveredFindings,
    }

    return {
      schema: 1,
      kind: RECOVERY_KIND,
      run_id: run.run_id,
      stage,
      round,
      reviewed_head: head,
      verifier_commit: closure.verifierCommit,
      verifier_closure_sha256: closure.closureSha256,
      recovered_findings: recoveredFindings,
      projection: {
        run_id: run.run_id,
        stage,
        round,
        reviewed_head: head,
        passes: redactNarrative ? redactPassesNarrative(projectedPasses) : projectedPasses,
        adjudication: redactNarrative ? redactAdjudicationNarrative(adjudication) : adjudication,
        findingAttributions,
        recovery: recoveryRecord,
        ...(redactNarrative ? { narrative_redaction: NARRATIVE_REDACTION_MODE } : {}),
      },
    }
  } finally {
    rmSync(snapDir, { recursive: true, force: true })
  }
}

const isMain = process.argv[1] && (() => {
  try { return realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1]) }
  catch { return fileURLToPath(import.meta.url) === process.argv[1] }
})()

if (isMain) {
  // Invariant 10: worker accepts only what it can check (no default commit).
  const usage = 'usage: recover-retained-round.mjs --tool-repo DIR --verifier-commit SHA --verifier-closure-sha256 DIGEST --repo-root DIR [--conductor-root DIR] --run FILE --stage challenge|review --round N --head SHA [--finding ID] [--redact-narrative]'
  try {
    const argv = process.argv.slice(2)
    const opts = {}
    let redactNarrative = false
    const allowed = new Set([
      'tool-repo', 'verifier-commit', 'verifier-closure-sha256',
      'repo-root', 'conductor-root', 'run', 'stage', 'round', 'head', 'finding',
    ])
    for (let i = 0; i < argv.length; i += 1) {
      if (argv[i] === '--redact-narrative') {
        if (redactNarrative) fail(usage)
        redactNarrative = true
        continue
      }
      const name = argv[i]?.startsWith('--') ? argv[i].slice(2) : ''
      if (!allowed.has(name) || !argv[i + 1] || opts[name]) fail(usage)
      opts[name] = argv[++i]
    }
    const required = ['tool-repo', 'verifier-commit', 'verifier-closure-sha256', 'repo-root', 'run', 'stage', 'round', 'head']
    if (required.some((k) => !opts[k]) || !/^[1-9][0-9]*$/.test(opts.round)) fail(usage)

    const closure = verifySelfExtractedClosure({
      toolRepo: opts['tool-repo'],
      verifierCommit: opts['verifier-commit'],
      expectedClosureSha256: opts['verifier-closure-sha256'],
    })
    const proof = await runRecoveryWithClosure({
      closure,
      repoRoot: opts['repo-root'],
      conductorRoot: opts['conductor-root'] ?? null,
      runPath: opts.run,
      stage: opts.stage,
      round: Number(opts.round),
      head: opts.head,
      findingId: opts.finding ?? null,
      redactNarrative,
    })
    process.stdout.write(`${JSON.stringify(proof, null, 2)}\n`)
  } catch (error) {
    process.stderr.write(`recover-retained-round: ${error.message}\n`)
    process.exitCode = 2
  }
}
