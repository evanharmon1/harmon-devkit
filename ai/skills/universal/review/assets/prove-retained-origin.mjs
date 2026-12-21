#!/usr/bin/env node
// prove-retained-origin.mjs — ordinary publication provenance gate and thin
// working-tree launcher for trusted-closure retained-round recovery.
// Recovery resolves origin's advertised default-branch OID, fetches with an
// empty refmap (writing no refs), verifies any operator pin as an ancestor of
// that commit, extracts the tool closure into a private temp dir, hashes it,
// and spawns the closure-only worker (`recover-retained-round.mjs`). Never
// imports repo code or runs recovery logic from a working tree.

import { createHash } from 'node:crypto'
import { spawnSync } from 'node:child_process'
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, isAbsolute, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

export const MAX_FILE_BYTES = 2 * 1024 * 1024
export const NARRATIVE_REDACTION_MODE = 'narrative-placeholders'
export const REDACTED_NARRATIVE_PLACEHOLDER = '[REDACTED]'
export const RECOVERY_KIND = 'trusted-closure-round-recovery'

const MAX_GIT_BUFFER = 16 * 1024 * 1024
const GIT_NETWORK_TIMEOUT_MS = 30_000
const CONFIDENCE_STAGES = new Set(['challenge', 'review'])
const VALID_STATUSES = new Set(['verified', 'corrected', 'unverified'])
const SHA40 = /^[0-9a-f]{40}$/
const CLOSURE_PREFIXES = ['ai/skills/universal', '.agents/skills', '.claude/skills']
const WORKER_REL_PATH = 'review/assets/recover-retained-round.mjs'
const REQUIRED_CLOSURE_FILES = [
  WORKER_REL_PATH,
  'review/assets/prove-retained-origin.mjs',
  'dev-flow-support/assets/dev-flow-exit.mjs',
  'dev-flow-support/assets/run-record.mjs',
  'dev-flow-support/assets/validate-result-schemas.mjs',
]
const FORBIDDEN_LOCATION_FLAGS = new Set([
  'exit-engine',
  'verifier-dir',
  'verifier-path',
  'tool-dir',
  'closure',
])

const fail = (message) => { throw new Error(message) }
const sha256 = (data) => `sha256:${createHash('sha256').update(data).digest('hex')}`

export function canonicalJson(value) {
  if (value === undefined) return undefined
  if (value === null || typeof value !== 'object') return JSON.stringify(value)
  if (Array.isArray(value)) return `[${value.map((v) => (v === undefined ? 'null' : canonicalJson(v))).join(',')}]`
  const keys = Object.keys(value).filter((k) => value[k] !== undefined).sort()
  return `{${keys.map((k) => `${JSON.stringify(k)}:${canonicalJson(value[k])}`).join(',')}}`
}

export function readJsonLocal(file, label) {
  let text
  try { text = readFileSync(file, 'utf8') }
  catch { fail(`${label} not found: ${file}`) }
  try { return JSON.parse(text) }
  catch { fail(`${label} is not valid JSON: ${file}`) }
}

export function canonicalDir(dirPath, label) {
  if (typeof dirPath !== 'string' || !dirPath) fail(`${label} must be a non-empty directory path`)
  const abs = resolve(dirPath)
  if (!existsSync(abs)) fail(`${label} does not exist: ${dirPath}`)
  const real = realpathSync(abs)
  if (!lstatSync(real).isDirectory()) fail(`${label} is not a directory: ${dirPath}`)
  return real
}

export function canonicalFile(filePath, label) {
  if (typeof filePath !== 'string' || !filePath) fail(`${label} must be a non-empty file path`)
  const abs = resolve(filePath)
  if (!existsSync(abs)) fail(`${label} does not exist: ${filePath}`)
  const real = realpathSync(abs)
  if (!lstatSync(real).isFile()) fail(`${label} is not a regular file: ${filePath}`)
  return real
}

// Single child-process environment (Invariant 3): inherits approved owner Git
// config without adding trust or disabling hooks; strips repo-targeting Git
// vars and RESULT_SCHEMAS_DIR; disables interactive Git prompts.
export function childEnv({ isolateDiff = false } = {}) {
  const env = { ...process.env, GIT_NO_REPLACE_OBJECTS: '1', GIT_TERMINAL_PROMPT: '0' }
  delete env.RESULT_SCHEMAS_DIR
  for (const k of Object.keys(env)) {
    if (/^GIT_(DIR|WORK_TREE|INDEX_FILE|COMMON_DIR|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX)$/.test(k)) {
      delete env[k]
    }
    if (isolateDiff && /^GIT_(EXTERNAL_DIFF|DIFF_OPTS)$/.test(k)) delete env[k]
  }
  return env
}

export function gitRaw(repoRoot, args, { encoding = 'utf8', allow = [0], isolateDiff = false, timeout } = {}) {
  const absRoot = canonicalDir(repoRoot, 'repoRoot')
  const res = spawnSync('git', ['--no-replace-objects', '-C', absRoot, ...args], {
    cwd: absRoot,
    env: childEnv({ isolateDiff }),
    encoding: encoding === 'buffer' ? 'buffer' : 'utf8',
    maxBuffer: MAX_GIT_BUFFER,
    ...(timeout !== undefined ? { timeout } : {}),
  })
  if (res.error || !allow.includes(res.status)) {
    let cmd = args[0] ?? ''
    for (let i = 0; i < args.length; i += 1) {
      if (args[i] === '-c') { i += 1; continue }
      if (!args[i].startsWith('-')) { cmd = args[i]; break }
    }
    const err = (res.stderr ? res.stderr.toString('utf8') : '').trim() || res.error?.message || ''
    fail(`git ${cmd} failed (exit ${res.status ?? 'unknown'})${err ? `: ${err}` : ''}`)
  }
  return res
}

export const gitText = (repoRoot, args, opts) => gitRaw(repoRoot, args, opts).stdout

export function assertCleanGit(repoRoot) {
  const graftsRaw = gitText(repoRoot, ['rev-parse', '--git-path', 'info/grafts']).trim()
  if (existsSync(isAbsolute(graftsRaw) ? graftsRaw : resolve(repoRoot, graftsRaw))) {
    fail('grafted history (info/grafts) cannot establish immutable provenance')
  }
  if (gitText(repoRoot, ['rev-parse', '--is-shallow-repository']).trim() === 'true') {
    fail('shallow repository cannot establish complete immutable history')
  }
}

export function assertCommit(repoRoot, sha, label) {
  if (typeof sha !== 'string' || !SHA40.test(sha)) fail(`${label} is not a 40-char commit SHA`)
  if (gitText(repoRoot, ['cat-file', '-t', sha]).trim() !== 'commit') fail(`${label} ${sha} is not a commit`)
}

export function isSafeRepoPath(filePath) {
  return (
    typeof filePath === 'string'
    && filePath.length > 0
    && !filePath.includes('\0')
    && !filePath.includes('\\')
    && !filePath.startsWith('/')
    && !filePath.endsWith('/')
    && !filePath.split('/').some((s) => !s || s === '.' || s === '..')
  )
}

export function indexVerified(list, label) {
  if (!Array.isArray(list)) fail(`${label}: verified_findings must be an array`)
  const map = new Map()
  for (const item of list) {
    if (
      !item || typeof item !== 'object' || Array.isArray(item)
      || typeof item.id !== 'string'
      || !VALID_STATUSES.has(item.provenance_status)
      || typeof item.verified_provenance !== 'string'
      || !VALID_STATUSES.has(item.fingerprint_status)
      || typeof item.verified_fingerprint !== 'string'
    ) {
      fail(`${label}: malformed verified_findings entry`)
    }
    if (map.has(item.id)) fail(`${label}: duplicate verified_findings entry for ${item.id}`)
    map.set(item.id, item)
  }
  return map
}

// Single governing-artifact selector shared by ordinary publication and
// closure recovery (Invariants 4 & 5):
// - An existing unusable verification.<stage>.json always refuses.
// - A same-stage verdict.json holding a verification-only projection is usable.
// - A same-stage unusable/indeterminate verdict.json refuses on the ordinary
//   path, and is tolerated in recovery only when outcome === 'indeterminate',
//   round > recoveryRound, and verification.<stage>.json is usable.
// - Two usable artifacts must agree per finding.
// - Recovery requires a usable verification.<stage>.json.
export function selectGoverningVerification(runDir, stage, { recoveryRound = null } = {}) {
  const verdictPath = join(runDir, 'verdict.json')
  const verificationPath = join(runDir, `verification.${stage}.json`)

  let verdict = null
  let verdictSameStage = false
  let verdictUsable = false
  if (existsSync(verdictPath)) {
    verdict = readJsonLocal(verdictPath, 'verdict.json')
    if (!verdict || typeof verdict !== 'object' || Array.isArray(verdict)) {
      fail('verdict.json must be a JSON object')
    }
    verdictSameStage = verdict.stage === stage
    verdictUsable = Boolean(
      verdictSameStage
      && verdict.outcome !== 'indeterminate'
      && Array.isArray(verdict.verified_findings)
      && !(verdict.diagnostics ?? []).some((d) => d?.level === 'reject'),
    )
  }

  let verification = null
  const verificationExists = existsSync(verificationPath)
  let verificationUsable = false
  if (verificationExists) {
    verification = readJsonLocal(verificationPath, `verification.${stage}.json`)
    if (!verification || typeof verification !== 'object' || Array.isArray(verification)) {
      fail(`verification.${stage}.json must be a JSON object`)
    }
    verificationUsable = Boolean(
      verification.stage === stage
      && Array.isArray(verification.rounds)
      && Array.isArray(verification.verified_findings)
      && !(verification.diagnostics ?? []).some((d) => d?.level === 'reject'),
    )
  }

  if (verificationExists && !verificationUsable) {
    fail(`governing verification.${stage}.json is unusable`)
  }
  const laterIndeterminate = Boolean(
    recoveryRound !== null
    && verdictSameStage
    && verdict.outcome === 'indeterminate'
    && Number.isSafeInteger(verdict.round)
    && verdict.round > recoveryRound,
  )
  if (verdictSameStage && !verdictUsable && !(laterIndeterminate && verificationUsable)) {
    fail(`governing verdict.json for stage ${stage} is unusable (${verdict.outcome ?? 'invalid'})`)
  }
  if (recoveryRound !== null && !verificationUsable) {
    fail(`recovery requires a usable verification.${stage}.json for stage ${stage}`)
  }

  const verificationById = verificationUsable
    ? indexVerified(verification.verified_findings, `verification.${stage}.json`)
    : null
  const verdictById = verdictUsable
    ? indexVerified(verdict.verified_findings, 'verdict.json')
    : null
  if (verificationById && verdictById) {
    for (const id of new Set([...verificationById.keys(), ...verdictById.keys()])) {
      const ve = verdictById.get(id)
      const vire = verificationById.get(id)
      if (!ve || !vire || canonicalJson(ve) !== canonicalJson(vire)) {
        fail(`verdict.json and verification.${stage}.json disagree on finding ${id}`)
      }
    }
  }

  return {
    verification,
    verificationUsable,
    verdict,
    verdictUsable,
    primary: verificationUsable ? verification : (verdictUsable ? verdict : null),
    byId: verificationById ?? verdictById,
  }
}

// ---------------------------------------------------------------------------
// Thin trusted-closure launcher (resolve, fetch, pin check, extract, digest, spawn)
// ---------------------------------------------------------------------------

export function listClosureEntriesFromCommit(toolRoot, commit) {
  for (const prefix of CLOSURE_PREFIXES) {
    const topChecks = gitText(toolRoot, [
      '-c', 'core.quotePath=false', 'ls-tree', '-z', commit, '--',
      `${prefix}/dev-flow-support`, `${prefix}/review`,
    ]).split('\0').filter(Boolean)
    if (topChecks.length === 0) continue
    if (topChecks.some((e) => { const [m, t] = e.slice(0, e.indexOf('\t')).split(' '); return m !== '040000' || t !== 'tree' })) continue

    const raw = gitText(toolRoot, [
      '-c', 'core.quotePath=false', 'ls-tree', '-r', '-z', commit, '--',
      `${prefix}/dev-flow-support/assets`, `${prefix}/review/assets`,
    ]).split('\0').filter(Boolean)
    if (raw.length === 0) continue

    const entries = []
    for (const line of raw) {
      const tab = line.indexOf('\t')
      if (tab < 0) fail(`malformed git ls-tree output at ${commit}`)
      const [mode, type, oid] = line.slice(0, tab).split(' ')
      const fullPath = line.slice(tab + 1)
      if (!fullPath.startsWith(`${prefix}/`)) fail(`unexpected tree path ${JSON.stringify(fullPath)} at ${commit}`)
      const relPath = fullPath.slice(prefix.length + 1)
      if (!isSafeRepoPath(relPath)) fail(`unsafe tool closure path ${JSON.stringify(relPath)} at ${commit}`)
      if (/(?:^|\/)test-[^/]+\.sh$/.test(relPath)) continue
      if (type !== 'blob' || (mode !== '100644' && mode !== '100755') || !SHA40.test(oid)) {
        fail(`trusted verifier closure path ${JSON.stringify(fullPath)} at ${commit} is not a regular blob (${mode} ${type})`)
      }
      entries.push({ mode, oid, fullPath, relPath })
    }
    const relSet = new Set(entries.map((e) => e.relPath))
    if (REQUIRED_CLOSURE_FILES.every((req) => relSet.has(req))) {
      entries.sort((a, b) => (a.relPath < b.relPath ? -1 : a.relPath > b.relPath ? 1 : 0))
      return { sourcePrefix: prefix, entries }
    }
  }
  fail(`commit ${commit} does not contain a complete review and dev-flow-support closure with ${WORKER_REL_PATH}; pin a release containing the recovery worker`)
}

function resolveDefaultBranchCommit(toolRoot) {
  if (!gitText(toolRoot, ['remote', 'get-url', 'origin']).trim()) fail('tool repository has no origin remote')
  const symref = gitText(toolRoot, ['ls-remote', '--symref', 'origin', 'HEAD'], { timeout: GIT_NETWORK_TIMEOUT_MS })
  const refMatch = /^ref: (refs\/heads\/[^\s]+)\s+HEAD$/m.exec(symref)
  const oidMatch = /^([0-9a-f]{40})\s+HEAD$/m.exec(symref)
  if (!refMatch || !oidMatch) fail('origin has no resolvable default branch')
  const defaultBranchRef = refMatch[1]
  const defaultCommit = oidMatch[1]
  gitRaw(toolRoot, ['fetch', '--no-tags', '--no-write-fetch-head', '--refmap=', 'origin', defaultBranchRef], { timeout: GIT_NETWORK_TIMEOUT_MS })
  assertCommit(toolRoot, defaultCommit, `default branch ${defaultBranchRef}`)
  return { defaultBranchRef, defaultCommit }
}

function resolveOperatorPin(toolRoot, verifierRef, defaultBranchRef, defaultCommit) {
  if (typeof verifierRef !== 'string' || !verifierRef) fail('verifierRef must be a non-empty commit SHA or release tag')
  if (/[\s~^:]|\.\.|@\{|^-|^HEAD$|^refs\/(?:heads|remotes)\//.test(verifierRef)) {
    fail(`verifier pin ${JSON.stringify(verifierRef)} is refused; pin a 40-char commit SHA or release tag that is an ancestor of ${defaultBranchRef}`)
  }
  let pinnedCommit
  if (SHA40.test(verifierRef)) {
    const check = gitRaw(toolRoot, ['cat-file', '-t', verifierRef], { allow: [0, 128] })
    if (check.status !== 0 || check.stdout.trim() !== 'commit') {
      fail(`verifier pin ${verifierRef} is not an available commit in ${toolRoot}`)
    }
    pinnedCommit = verifierRef
  } else {
    const tag = verifierRef.startsWith('refs/tags/') ? verifierRef.slice('refs/tags/'.length) : verifierRef
    if (!tag || tag.startsWith('refs/') || !/^[A-Za-z0-9][A-Za-z0-9._/-]*$/.test(tag) || tag.includes('//') || tag.endsWith('/') || tag.endsWith('.lock')) {
      fail(`verifier pin ${JSON.stringify(verifierRef)} is not a valid commit SHA or release tag`)
    }
    const lsOut = gitText(toolRoot, ['ls-remote', 'origin', `refs/tags/${tag}`, `refs/tags/${tag}^{}`], { timeout: GIT_NETWORK_TIMEOUT_MS }).trim()
    if (!lsOut) fail(`verifier tag ${JSON.stringify(verifierRef)} does not exist on origin (branch names and local-only refs are refused)`)
    let direct = null
    let peeled = null
    for (const line of lsOut.split('\n').filter(Boolean)) {
      const [oid, ref] = line.split(/\s+/)
      if (ref === `refs/tags/${tag}^{}` && SHA40.test(oid)) peeled = oid
      else if (ref === `refs/tags/${tag}` && SHA40.test(oid)) direct = oid
    }
    const candidate = peeled ?? direct
    if (!candidate) fail(`verifier tag ${JSON.stringify(verifierRef)} did not resolve to a commit on origin`)
    const check = gitRaw(toolRoot, ['cat-file', '-t', candidate], { allow: [0, 128] })
    if (check.status !== 0 || check.stdout.trim() !== 'commit') {
      fail(`verifier tag ${JSON.stringify(verifierRef)} (${candidate}) is not an ancestor commit of ${defaultBranchRef} (${defaultCommit})`)
    }
    pinnedCommit = candidate
  }
  if (gitRaw(toolRoot, ['merge-base', '--is-ancestor', pinnedCommit, defaultCommit], { allow: [0, 1] }).status !== 0) {
    fail(`verifier pin ${JSON.stringify(verifierRef)} (${pinnedCommit}) is not an ancestor of default branch ${defaultBranchRef} (${defaultCommit}); a verifier from a lane branch or non-ancestor revision is refused`)
  }
  return pinnedCommit
}

function extractTrustedClosure(toolRepoArg, verifierRef = null) {
  const toolRoot = canonicalDir(toolRepoArg, 'toolRepo')
  assertCleanGit(toolRoot)
  const { defaultBranchRef, defaultCommit } = resolveDefaultBranchCommit(toolRoot)
  const verifierCommit = verifierRef !== null && verifierRef !== undefined
    ? resolveOperatorPin(toolRoot, verifierRef, defaultBranchRef, defaultCommit)
    : defaultCommit
  const { entries } = listClosureEntriesFromCommit(toolRoot, verifierCommit)
  const closureDir = mkdtempSync(join(tmpdir(), 'devflow-recovery-closure-'))
  chmodSync(closureDir, 0o700)
  try {
    const manifestHash = createHash('sha256')
    for (const entry of entries) {
      const size = Number(gitText(toolRoot, ['cat-file', '-s', entry.oid]).trim())
      if (!Number.isSafeInteger(size) || size < 0 || size > MAX_FILE_BYTES) {
        fail(`trusted verifier closure file ${JSON.stringify(entry.fullPath)} exceeds ${MAX_FILE_BYTES}-byte bound`)
      }
      const bytes = gitRaw(toolRoot, ['cat-file', 'blob', entry.oid], { encoding: 'buffer' }).stdout
      const dest = join(closureDir, entry.relPath)
      mkdirSync(dirname(dest), { recursive: true, mode: 0o700 })
      writeFileSync(dest, bytes, { flag: 'wx', mode: entry.mode === '100755' ? 0o700 : 0o600 })
      manifestHash.update(`${entry.mode} ${entry.relPath}\0${sha256(bytes)}\n`, 'utf8')
    }
    return { toolRoot, closureDir, verifierCommit, closureSha256: `sha256:${manifestHash.digest('hex')}` }
  } catch (error) {
    rmSync(closureDir, { recursive: true, force: true })
    throw error
  }
}

export async function proveRetainedOrigin({
  repoRoot: repoRootArg,
  conductorRoot: conductorRootArg = null,
  toolRepo: toolRepoArg = null,
  verifierRef = null,
  runPath: runPathArg,
  stage,
  round,
  head,
  findingId = null,
  redactNarrative = false,
  exitEngine = null,
  verifierDir = null,
}) {
  if (exitEngine !== null && exitEngine !== undefined) {
    fail('location-selected verifier (--exit-engine) is refused; recovery runs only from a Git-extracted trusted closure')
  }
  if (verifierDir !== null && verifierDir !== undefined) {
    fail('location-selected verifier (--verifier-dir) is refused; recovery runs only from a Git-extracted trusted closure')
  }
  const normalizedRepoRoot = canonicalDir(repoRootArg, 'repoRoot')
  const normalizedConductorRoot = conductorRootArg ? canonicalDir(conductorRootArg, 'conductorRoot') : normalizedRepoRoot
  const normalizedToolRepo = toolRepoArg ? canonicalDir(toolRepoArg, 'toolRepo') : normalizedConductorRoot
  const normalizedRunPath = canonicalFile(runPathArg, 'runPath')

  const closure = extractTrustedClosure(normalizedToolRepo, verifierRef)
  try {
    const workerPath = join(closure.closureDir, WORKER_REL_PATH)
    const workerArgs = [
      workerPath,
      '--tool-repo', closure.toolRoot,
      '--verifier-commit', closure.verifierCommit,
      '--verifier-closure-sha256', closure.closureSha256,
      '--repo-root', normalizedRepoRoot,
      '--conductor-root', normalizedConductorRoot,
      '--run', normalizedRunPath,
      '--stage', stage,
      '--round', String(round),
      '--head', head,
    ]
    if (findingId !== null) workerArgs.push('--finding', findingId)
    if (redactNarrative) workerArgs.push('--redact-narrative')
    const res = spawnSync(process.execPath, workerArgs, {
      cwd: closure.closureDir,
      env: childEnv(),
      encoding: 'utf8',
      maxBuffer: MAX_GIT_BUFFER,
    })
    if (res.error || res.status !== 0) {
      const detail = (res.stderr || res.error?.message || '').trim()
      fail(detail.replace(/^recover-retained-round:\s*/, '') || `recovery worker failed (exit ${res.status ?? 'unknown'})`)
    }
    return JSON.parse(res.stdout)
  } finally {
    rmSync(closure.closureDir, { recursive: true, force: true })
  }
}

// ---------------------------------------------------------------------------
// Publication provenance gate (ordinary path unchanged; recovery delegates)
// ---------------------------------------------------------------------------

export async function validatePublicationProvenance({
  runDir,
  runPath,
  laneRoot,
  conductorRoot = null,
  toolRepo = null,
  verifierRef = null,
  reservedReplay = false,
  stage,
  round,
  head,
  receiptedPasses,
  adjudication: _adjudication,
  projection,
}) {
  const hasRecoveryPayload = projection.recovery !== undefined || projection.legacy_origin_proofs !== undefined
  if (!CONFIDENCE_STAGES.has(stage)) {
    if (hasRecoveryPayload) fail('recovery payload is only permitted for challenge or review')
    if (projection.narrative_redaction !== undefined) fail('narrative_redaction is only permitted with recovery')
    return
  }
  if (projection.findingAttributions !== undefined && projection.findingAttributions !== null) {
    if (!Array.isArray(projection.findingAttributions)) fail('projection findingAttributions must be an array or null')
    if (projection.findingAttributions.some((a) => a?.provenance_status === 'unverified' || a?.fingerprint_status === 'unverified')) {
      fail('projection carries unverified attribution; unproven claims remain blocked')
    }
  }

  const retainedFindings = receiptedPasses.flatMap(
    (name) => readJsonLocal(join(runDir, 'passes', name), `pass ${name}`).payload?.findings ?? [],
  )
  if (retainedFindings.length === 0) {
    if (hasRecoveryPayload) fail('recovery payload is not permitted for a round with no findings')
    if (projection.narrative_redaction !== undefined) fail('narrative_redaction is only permitted with recovery')
    return
  }

  const gov = selectGoverningVerification(runDir, stage, {
    recoveryRound: projection.recovery !== undefined ? round : null,
  })
  if (!gov.primary) {
    if (hasRecoveryPayload) fail(`recovery requires a usable verification.${stage}.json`)
    if (projection.narrative_redaction !== undefined) fail('narrative_redaction is only permitted with recovery')
    if (Array.isArray(projection.exit?.verified_findings)) {
      const byId = indexVerified(projection.exit.verified_findings, 'projection.exit')
      for (const f of retainedFindings) {
        const v = byId.get(f.id)
        if (!v || v.provenance_status === 'unverified' || v.fingerprint_status === 'unverified') {
          fail(`unverified finding ${f.id}; unproven claims cannot be published`)
        }
      }
    }
    return
  }

  const byId = gov.byId
  const unverifiedProvIds = []
  const unverifiedFpIds = []
  for (const f of retainedFindings) {
    const v = byId.get(f.id)
    if (!v) fail(`governing verification omits finding ${f.id}`)
    if (v.fingerprint_status === 'unverified') unverifiedFpIds.push(f.id)
    if (v.provenance_status === 'unverified') unverifiedProvIds.push(f.id)
  }
  const unverifiedIds = [...new Set([...unverifiedProvIds, ...unverifiedFpIds])]

  if (unverifiedIds.length === 0) {
    if (hasRecoveryPayload) fail('recovery payload supplied when governing verification has no unverified findings')
    if (projection.narrative_redaction !== undefined) fail('narrative_redaction is only permitted with recovery')
    const published = new Map(projection.passes.flatMap((p) => p.payload.findings).map((f) => [f.id, f]))
    for (const f of retainedFindings) {
      const v = byId.get(f.id)
      const pub = published.get(f.id)
      if (!pub || pub.provenance !== v.verified_provenance || pub.fingerprint !== v.verified_fingerprint) {
        fail(`projection finding ${f.id} disagrees with governing verified provenance/fingerprint`)
      }
    }
    return
  }

  if (projection.legacy_origin_proofs !== undefined) {
    fail('legacy_origin_proofs is superseded by trusted-closure recovery; re-derive with prove-retained-origin.mjs')
  }
  if (!projection.recovery || typeof projection.recovery !== 'object' || Array.isArray(projection.recovery)) {
    if (unverifiedFpIds.length > 0) {
      fail(`unverified fingerprint for ${unverifiedFpIds[0]}; recover retained round before publication`)
    }
    fail(`unverified provenance for ${unverifiedProvIds[0]}; recover retained round before publication`)
  }
  if (projection.exit !== undefined) {
    fail('recovery projection must not carry a historical exit decision')
  }
  const redactNarrative = projection.narrative_redaction !== undefined
  if (redactNarrative && projection.narrative_redaction !== NARRATIVE_REDACTION_MODE) {
    fail(`unsupported narrative_redaction mode ${JSON.stringify(projection.narrative_redaction)}`)
  }

  let effectiveVerifierRef = verifierRef
  if (reservedReplay && effectiveVerifierRef === null) {
    const recordedCommit = projection.recovery.verifier_commit
    if (typeof recordedCommit !== 'string' || !SHA40.test(recordedCommit)) {
      fail('reserved recovery record is missing a valid 40-char verifier_commit')
    }
    effectiveVerifierRef = recordedCommit
  }
  const effectiveConductor = conductorRoot ?? laneRoot
  const effectiveToolRepo = toolRepo ?? effectiveConductor
  const recomputed = await proveRetainedOrigin({
    repoRoot: laneRoot,
    conductorRoot: effectiveConductor,
    toolRepo: effectiveToolRepo,
    verifierRef: effectiveVerifierRef,
    runPath,
    stage,
    round,
    head,
    redactNarrative,
  })

  if (canonicalJson(projection.recovery) !== canonicalJson(recomputed.projection.recovery)) {
    fail('projection recovery record does not match freshly re-derived trusted-closure recovery')
  }
  if (canonicalJson(projection.findingAttributions) !== canonicalJson(recomputed.projection.findingAttributions)) {
    fail('projection findingAttributions does not match freshly re-derived proven attributions')
  }
  if (canonicalJson(projection.passes) !== canonicalJson(recomputed.projection.passes)) {
    fail(redactNarrative
      ? 'projection passes do not match freshly recomputed deterministic narrative-redacted passes'
      : 'projection passes do not match freshly recomputed verification-bound passes')
  }
  const expectedAdjudication = recomputed.projection.adjudication
  if (
    canonicalJson(projection.adjudication) !== canonicalJson(expectedAdjudication)
    && canonicalJson(projection.adjudication) !== canonicalJson(expectedAdjudication.adjudications)
  ) {
    fail(redactNarrative
      ? 'projection adjudication does not match deterministic narrative-redacted round adjudication'
      : 'projection adjudication does not match the retained round adjudication')
  }
}

const isMain = process.argv[1] && (() => {
  try { return realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1]) }
  catch { return fileURLToPath(import.meta.url) === process.argv[1] }
})()

if (isMain) {
  const usage = 'usage: prove-retained-origin.mjs --repo-root DIR [--conductor-root DIR] [--tool-repo DIR] [--verifier-ref SHA|TAG] --run FILE --stage challenge|review --round N --head SHA [--finding ID] [--redact-narrative]'
  try {
    const argv = process.argv.slice(2)
    const opts = {}
    let redactNarrative = false
    const allowed = new Set(['repo-root', 'conductor-root', 'tool-repo', 'verifier-ref', 'run', 'stage', 'round', 'head', 'finding'])
    for (let i = 0; i < argv.length; i += 1) {
      if (argv[i] === '--redact-narrative') {
        if (redactNarrative) fail(usage)
        redactNarrative = true
        continue
      }
      const name = argv[i]?.startsWith('--') ? argv[i].slice(2) : ''
      if (FORBIDDEN_LOCATION_FLAGS.has(name)) {
        fail(`location-selected verifier (--${name}) is refused; recovery runs only from a Git-extracted trusted closure`)
      }
      if (!allowed.has(name) || !argv[i + 1] || opts[name]) fail(usage)
      opts[name] = argv[++i]
    }
    if (['repo-root', 'run', 'stage', 'round', 'head'].some((k) => !opts[k]) || !/^[1-9][0-9]*$/.test(opts.round)) fail(usage)
    const proof = await proveRetainedOrigin({
      repoRoot: opts['repo-root'],
      conductorRoot: opts['conductor-root'] ?? null,
      toolRepo: opts['tool-repo'] ?? null,
      verifierRef: opts['verifier-ref'] ?? null,
      runPath: opts.run,
      stage: opts.stage,
      round: Number(opts.round),
      head: opts.head,
      findingId: opts.finding ?? null,
      redactNarrative,
    })
    process.stdout.write(`${JSON.stringify(proof, null, 2)}\n`)
  } catch (error) {
    process.stderr.write(`prove-retained-origin: ${error.message}\n`)
    process.exitCode = 2
  }
}
