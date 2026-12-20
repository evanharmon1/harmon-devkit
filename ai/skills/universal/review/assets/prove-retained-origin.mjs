#!/usr/bin/env node
// prove-retained-origin.mjs — narrow mechanical proof for retained confidence
// rounds blocked under a legacy merge-base verifier: shifted-line same-path
// `original` provenance and/or unresolved `repeat-of:` claims targeting a
// retained deferred, declined, or filed earlier-round finding. Read-only
// (stdout JSON only; never writes or mutates run files).

import { createHash } from 'node:crypto'
import { spawnSync } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, isAbsolute, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const ASSET_DIR = dirname(realpathSync(fileURLToPath(import.meta.url)))
const SUPPORT_DIR = realpathSync(join(ASSET_DIR, '../../dev-flow-support/assets'))
const TRUSTED_EXIT_ENGINE_PATH = join(SUPPORT_DIR, 'dev-flow-exit.mjs')
const VALIDATOR_PATH = join(SUPPORT_DIR, 'validate-result-schemas.mjs')
let runRecordHelpers = null
let engineHelpers = null

export const TARGET_BLOCK_LINES = 9
export const MIN_BLOCK_LINES = 5
export const MAX_COMMITS = 128
export const MAX_ROUNDS = 64
export const MAX_FILE_BYTES = 2 * 1024 * 1024
export const MAX_FILE_LINES = 50000
export const NARRATIVE_REDACTION_MODE = 'narrative-placeholders'
export const REDACTED_NARRATIVE_PLACEHOLDER = '[REDACTED]'

const MAX_GIT_BUFFER = 16 * 1024 * 1024
const CONFIDENCE_STAGES = new Set(['challenge', 'review'])
const FINAL_OUTCOMES = new Set(['continue', 'converged', 'diverging', 'capped'])
const VALID_STATUSES = new Set(['verified', 'corrected', 'unverified'])
const SHA40 = /^[0-9a-f]{40}$/
const SAFE_ID = /^[A-Za-z0-9][A-Za-z0-9._-]*$/
const VERIFIER_PATHS = [
  'ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs',
  '.claude/skills/dev-flow-support/assets/dev-flow-exit.mjs',
  '.agents/skills/dev-flow-support/assets/dev-flow-exit.mjs',
]
const UNRESOLVED_DISPOSITIONS = new Set(['defer', 'decline', 'file'])
// Pinned whole-file SHA-256 digests of known legacy `dev-flow-exit.mjs`
// engines that predate shifted-line or unresolved repeat-of support. Unknown,
// newer, or missing merge-base engines fail closed with no branch execution or
// override path.
const KNOWN_LEGACY_VERIFIER_SHA256 = new Set([
  'sha256:c144e71fe2e150e678a9e4d36e9430b8d3f872438553c021901bc0f03842979a',
  'sha256:4c5b4ed318afe5bdf89155eac7e01601093bd22b1f9487d29864e28edcdf257f',
  'sha256:348917ec02e482e9431d84bdf077cc46cb1c303fabe326c565d9498976cfee26',
])

const TRACE_DIFF_CONFIG = [
  '-c', 'core.quotePath=false',
  '-c', 'diff.renames=false',
  '-c', 'diff.external=',
  '-c', 'diff.mnemonicPrefix=false',
  '-c', 'diff.noprefix=false',
  '-c', 'diff.interHunkContext=0',
]

// Inherit owner Git configuration (including approved safe.directory entries)
// without adding trust or disabling hooks; strip only repo-targeting overrides
// (and diff env flags during isolated anchor tracing).
function gitEnv({ isolateDiff = false } = {}) {
  const env = { ...process.env, GIT_NO_REPLACE_OBJECTS: '1' }
  for (const k of Object.keys(env)) {
    if (/^GIT_(DIR|WORK_TREE|INDEX_FILE|COMMON_DIR|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX)$/.test(k)) {
      delete env[k]
    }
    if (isolateDiff && /^GIT_(EXTERNAL_DIFF|DIFF_OPTS)$/.test(k)) {
      delete env[k]
    }
  }
  return env
}

const fail = (message) => { throw new Error(message) }
const sha256 = (data) => `sha256:${createHash('sha256').update(data).digest('hex')}`

function gitRaw(repoRoot, args, { encoding = 'utf8', allow = [0], isolateDiff = false } = {}) {
  const res = spawnSync('git', [
    '--no-replace-objects',
    '-C', repoRoot,
    ...args,
  ], { cwd: repoRoot, env: gitEnv({ isolateDiff }), encoding: encoding === 'buffer' ? 'buffer' : 'utf8', maxBuffer: MAX_GIT_BUFFER })
  if (res.error || !allow.includes(res.status)) {
    let cmd = args[0] ?? ''
    for (let i = 0; i < args.length; i += 1) {
      if (args[i] === '-c') { i += 1; continue }
      if (!args[i].startsWith('-')) { cmd = args[i]; break }
    }
    const err = (res.stderr ? res.stderr.toString('utf8') : '').trim()
    fail(`git ${cmd} failed (exit ${res.status ?? 'unknown'})${err ? `: ${err}` : ''}`)
  }
  return res
}

const gitText = (repoRoot, args, opts) => gitRaw(repoRoot, args, opts).stdout

function assertCleanGit(repoRoot) {
  const graftsRaw = gitText(repoRoot, ['rev-parse', '--git-path', 'info/grafts']).trim()
  if (existsSync(isAbsolute(graftsRaw) ? graftsRaw : resolve(repoRoot, graftsRaw))) {
    fail('grafted history (info/grafts) cannot establish immutable provenance')
  }
  if (gitText(repoRoot, ['rev-parse', '--is-shallow-repository']).trim() === 'true') {
    fail('shallow repository cannot establish complete immutable history')
  }
}

function assertCommit(repoRoot, sha, label) {
  if (typeof sha !== 'string' || !SHA40.test(sha)) fail(`${label} is not a 40-char commit SHA`)
  if (gitText(repoRoot, ['cat-file', '-t', sha]).trim() !== 'commit') fail(`${label} ${sha} is not a commit`)
}

function readBlobLines(repoRoot, commit, filePath, cache) {
  const key = `${commit}:${filePath}`
  if (cache.has(key)) return cache.get(key)
  const entries = gitText(repoRoot, ['-c', 'core.quotePath=false', 'ls-tree', '--full-tree', '-z', commit, '--', `:(literal)${filePath}`]).split('\0').filter(Boolean)
  if (entries.length !== 1) fail(`path ${JSON.stringify(filePath)} is absent at commit ${commit}`)
  const tab = entries[0].indexOf('\t')
  const [mode, type, oid] = entries[0].slice(0, tab).split(' ')
  if (entries[0].slice(tab + 1) !== filePath || type !== 'blob' || (mode !== '100644' && mode !== '100755') || !SHA40.test(oid)) {
    fail(`path ${JSON.stringify(filePath)} at ${commit} is not a regular file blob`)
  }
  const size = Number(gitText(repoRoot, ['cat-file', '-s', oid]).trim())
  if (!Number.isSafeInteger(size) || size < 0 || size > MAX_FILE_BYTES) fail(`path ${JSON.stringify(filePath)} exceeds ${MAX_FILE_BYTES}-byte bound`)
  const buf = gitRaw(repoRoot, ['cat-file', 'blob', oid], { encoding: 'buffer' }).stdout
  if (buf.includes(0)) fail(`path ${JSON.stringify(filePath)} at ${commit} is binary`)
  const text = buf.toString('utf8')
  if (!Buffer.from(text, 'utf8').equals(buf)) fail(`path ${JSON.stringify(filePath)} at ${commit} is not valid UTF-8`)
  const lines = text.length ? text.match(/[^\n]*\n|[^\n]+$/g) || [] : []
  if (lines.length > MAX_FILE_LINES) fail(`path ${JSON.stringify(filePath)} exceeds ${MAX_FILE_LINES}-line bound`)
  cache.set(key, lines)
  return lines
}

function parseNameStatusZ(output) {
  const fields = output.split('\0').filter((f) => f !== '')
  const out = []
  for (let i = 0; i < fields.length; ) {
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
    hunks.push({ oldStart: Number(m[1]), oldCount: Number(m[2] ?? '1'), newStart: Number(m[3]), newCount: Number(m[4] ?? '1') })
  }
  return hunks
}

// Matches run-record.mjs ledgerEntries ambient Git config (including settings
// like diff.interHunkContext) while preserving --no-ext-diff and --no-textconv.
function computeGitLedger(repoRoot, roundNum, fromSha, toSha) {
  const base = ['-c', 'core.quotePath=false', 'diff', '--no-ext-diff', '--no-color', '--no-textconv', '-M']
  const entries = []
  for (const item of parseNameStatusZ(gitText(repoRoot, [...base, '--name-status', '-z', fromSha, toSha]))) {
    if (item.status === 'D') continue
    const renamed = /^[RC]/.test(item.status)
    const entry = { round: roundNum, path: item.path, added_lines: [], deleted_lines: [], renamed_from: item.status.startsWith('R') ? item.source : null }
    const hunks = parseHunks(
      gitText(repoRoot, [...base, '--unified=0', '--src-prefix=a/', '--dst-prefix=b/', fromSha, toSha, '--', ...(renamed ? [`:(literal)${item.source}`] : []), `:(literal)${item.path}`]),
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

const sortLedger = (entries) => [...entries].sort((a, b) => a.round - b.round || a.path.localeCompare(b.path) || String(a.renamed_from ?? '').localeCompare(String(b.renamed_from ?? '')))

// Traces one anchor line backward across `prevSha -> nextSha` under both Myers
// and Histogram diffs with isolated diff options and explicit
// --inter-hunk-context=0, failing if the path was renamed/deleted/added or if
// any hunk touches `curAnchor`, and returning both `prevAnchor` and the maximal
// untouched relative span `(safeBefore, safeAfter)` around `curAnchor`.
function traceAnchorStep(repoRoot, prevSha, nextSha, filePath, curAnchor, nextLineCount, prevLineCount, label) {
  for (const flag of ['--no-renames', '-M']) {
    for (const item of parseNameStatusZ(gitText(repoRoot, [...TRACE_DIFF_CONFIG, 'diff', '--no-ext-diff', '--no-color', '--no-textconv', flag, '--name-status', '-z', prevSha, nextSha], { isolateDiff: true }))) {
      if ((item.path === filePath || item.source === filePath) && item.status !== 'M') {
        fail(`path ${JSON.stringify(filePath)} has non-modification status ${item.status} between ${prevSha} and ${nextSha}`)
      }
    }
  }
  let prevAnchor = null
  let safeBefore = Math.min(curAnchor - 1, prevLineCount)
  let safeAfter = nextLineCount - curAnchor
  for (const algo of ['myers', 'histogram']) {
    const hunks = parseHunks(
      gitText(repoRoot, [...TRACE_DIFF_CONFIG, 'diff', '--no-ext-diff', '--no-color', '--no-textconv', '--no-renames', `--diff-algorithm=${algo}`, '--unified=0', '--inter-hunk-context=0', '--src-prefix=a/', '--dst-prefix=b/', prevSha, nextSha, '--', `:(literal)${filePath}`], { isolateDiff: true }),
      `${label} (${algo})`,
    )
    let deltaAbove = 0
    let safeStart = 1
    let safeEnd = nextLineCount
    for (const h of hunks) {
      if (h.newCount > 0) {
        const end = h.newStart + h.newCount - 1
        if (end < curAnchor) { deltaAbove += h.newCount - h.oldCount; safeStart = Math.max(safeStart, end + 1) }
        else if (h.newStart > curAnchor) safeEnd = Math.min(safeEnd, h.newStart - 1)
        else fail(`${label} (${algo}): diff hunk +${h.newStart},${h.newCount} touches anchor line ${curAnchor}`)
      } else {
        if (h.newStart < curAnchor) { deltaAbove -= h.oldCount; safeStart = Math.max(safeStart, h.newStart + 1) }
        else safeEnd = Math.min(safeEnd, h.newStart)
      }
    }
    const mapped = curAnchor - deltaAbove
    if (mapped < 1 || mapped > prevLineCount) fail(`${label} (${algo}): mapped anchor line ${mapped} is out of bounds`)
    if (prevAnchor === null) prevAnchor = mapped
    else if (prevAnchor !== mapped) fail(`${label}: diff algorithms disagree on anchor mapping (${prevAnchor} vs ${mapped})`)
    safeBefore = Math.min(safeBefore, curAnchor - safeStart, mapped - 1)
    safeAfter = Math.min(safeAfter, safeEnd - curAnchor, prevLineCount - mapped)
  }
  return { prevAnchor, safeBefore, safeAfter }
}

function findBlockOccurrences(lines, block) {
  const matches = []
  for (let i = 0; i <= lines.length - block.length; i += 1) {
    if (lines[i] !== block[0]) continue
    let ok = true
    for (let j = 1; j < block.length; j += 1) if (lines[i + j] !== block[j]) { ok = false; break }
    if (ok) matches.push(i + 1)
  }
  return matches
}

function indexVerified(list, label) {
  if (!Array.isArray(list)) fail(`${label}: verified_findings must be an array`)
  const map = new Map()
  for (const item of list) {
    if (!item || typeof item !== 'object' || Array.isArray(item) || typeof item.id !== 'string' || !VALID_STATUSES.has(item.provenance_status) || typeof item.verified_provenance !== 'string' || !VALID_STATUSES.has(item.fingerprint_status) || typeof item.verified_fingerprint !== 'string') {
      fail(`${label}: malformed verified_findings entry`)
    }
    if (map.has(item.id)) fail(`${label}: duplicate verified_findings entry for ${item.id}`)
    map.set(item.id, item)
  }
  return map
}

function legacyAmbiguousTouch(finding, round, priorHistory) {
  const relevant = priorHistory.filter((e) => e.path === finding.path).sort((a, b) => a.round - b.round)
  let intro = null
  for (const e of relevant) if ((e.added_lines || []).includes(finding.line)) intro = e.round
  return relevant.some((e) => (intro === null || e.round > intro) && [...(e.added_lines || []), ...(e.deleted_lines || [])].some((l) => l <= finding.line))
}

function assertKnownLegacyMergeBaseVerifier(repoRoot, recordedBase, targetHead) {
  let defaultRef
  try {
    defaultRef = gitText(repoRoot, ['symbolic-ref', 'refs/remotes/origin/HEAD']).trim()
  } catch {
    fail('cannot resolve merge base: refs/remotes/origin/HEAD is unset')
  }
  const actualBase = gitText(repoRoot, ['merge-base', defaultRef, targetHead]).trim()
  if (!SHA40.test(actualBase) || actualBase !== recordedBase) {
    fail(`recorded merge base ${recordedBase} disagrees with actual Git merge base ${actualBase}`)
  }
  const found = []
  for (const relPath of VERIFIER_PATHS) {
    const entries = gitText(repoRoot, ['-c', 'core.quotePath=false', 'ls-tree', '--full-tree', '-z', actualBase, '--', `:(literal)${relPath}`]).split('\0').filter(Boolean)
    if (entries.length !== 1) continue
    const tab = entries[0].indexOf('\t')
    const [mode, type, oid] = entries[0].slice(0, tab).split(' ')
    if (entries[0].slice(tab + 1) === relPath && type === 'blob' && (mode === '100644' || mode === '100755') && SHA40.test(oid)) {
      found.push({ path: relPath, oid })
    }
  }
  if (found.length === 0) fail(`merge base ${actualBase} lacks a governing dev-flow-exit.mjs`)
  if (found.some((entry) => entry.oid !== found[0].oid)) fail(`merge base ${actualBase} has conflicting dev-flow-exit.mjs blobs`)
  const size = Number(gitText(repoRoot, ['cat-file', '-s', found[0].oid]).trim())
  if (!Number.isSafeInteger(size) || size <= 0 || size > MAX_FILE_BYTES) fail(`merge-base dev-flow-exit.mjs exceeds ${MAX_FILE_BYTES}-byte bound`)
  const raw = gitRaw(repoRoot, ['cat-file', 'blob', found[0].oid], { encoding: 'buffer' }).stdout
  const verifierSha256 = sha256(raw)
  if (!KNOWN_LEGACY_VERIFIER_SHA256.has(verifierSha256)) {
    fail(`merge-base dev-flow-exit.mjs digest ${verifierSha256} is not a known legacy verifier`)
  }
  return { mergeBase: actualBase, verifierPath: found[0].path, verifierSha256 }
}

function isSafeRepoPath(filePath) {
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

function validateHeadsChain(repoRoot, headsMap, roundHeads, targetHead, branchTip, { requireBranchTipInHeads = true } = {}) {
  if (!headsMap || typeof headsMap !== 'object' || Array.isArray(headsMap) || !Object.hasOwn(headsMap, targetHead)) {
    fail(`heads.json is missing target head ${targetHead}`)
  }
  if (branchTip !== null) {
    if (gitRaw(repoRoot, ['merge-base', '--is-ancestor', targetHead, branchTip], { allow: [0, 1] }).status !== 0) {
      fail(`target head ${targetHead} is not on run branch tip ${branchTip}`)
    }
    if (requireBranchTipInHeads && !Object.hasOwn(headsMap, branchTip)) {
      fail(`heads.json is stale: missing current branch tip ${branchTip}`)
    }
  }
  const walk = (start) => {
    const chain = []
    const seen = new Set()
    let cur = start
    while (cur !== null) {
      if (seen.has(cur) || chain.length > MAX_COMMITS + 1) fail(`heads.json chain invalid or exceeds ${MAX_COMMITS} commits`)
      seen.add(cur)
      assertCommit(repoRoot, cur, 'heads.json commit')
      const entry = Object.hasOwn(headsMap, cur) ? headsMap[cur] : null
      if (!entry || typeof entry !== 'object' || Array.isArray(entry) || !Object.hasOwn(entry, 'parent')) fail(`heads.json entry for ${cur} is missing or malformed`)
      if (entry.parent !== null) {
        if (typeof entry.parent !== 'string' || !SHA40.test(entry.parent)) fail(`heads.json parent for ${cur} is malformed`)
        const parts = gitText(repoRoot, ['rev-list', '--parents', '-n', '1', cur]).trim().split(/\s+/)
        if ((parts[1] ?? null) !== entry.parent) fail(`heads.json parent mismatch at ${cur}: recorded ${entry.parent}, Git first-parent is ${parts[1] ?? null}`)
      }
      chain.push(cur)
      cur = entry.parent
    }
    return chain
  }
  if (branchTip !== null && branchTip !== targetHead && Object.hasOwn(headsMap, branchTip) && !walk(branchTip).includes(targetHead)) {
    fail(`target head ${targetHead} is not on heads.json first-parent chain of ${branchTip}`)
  }
  const desc = walk(targetHead)
  const index = new Map(desc.map((sha, i) => [sha, i]))
  let prevIdx = Infinity
  for (const rh of roundHeads) {
    assertCommit(repoRoot, rh.head, `round ${rh.round} head`)
    if (!index.has(rh.head) || index.get(rh.head) > prevIdx) fail(`round ${rh.round} head ${rh.head} violates first-parent history order`)
    prevIdx = index.get(rh.head)
  }
  const asc = desc.slice(0, index.get(roundHeads[0].head) + 1).reverse()
  if (asc.length > MAX_COMMITS) fail(`commit chain exceeds ${MAX_COMMITS}-commit bound`)
  return { commitChainAsc: asc, recordedBase: desc.at(-1) }
}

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

function assertTrustedToolLocation(repoRoot, runPath = null) {
  if (typeof repoRoot !== 'string' || !repoRoot || !existsSync(repoRoot)) {
    fail('repoRoot must be an existing directory')
  }
  const laneTop = realpathSync(gitText(repoRoot, ['rev-parse', '--show-toplevel']).trim())
  const toolTopRes = gitRaw(SUPPORT_DIR, ['rev-parse', '--show-toplevel'], { allow: [0, 128] })
  const toolTop = toolTopRes.status === 0 ? realpathSync(toolTopRes.stdout.trim()) : null
  const engineReal = existsSync(TRUSTED_EXIT_ENGINE_PATH) ? realpathSync(TRUSTED_EXIT_ENGINE_PATH) : TRUSTED_EXIT_ENGINE_PATH
  if ((toolTop !== null && toolTop === laneTop) || (toolTop === null && engineReal.startsWith(`${laneTop}/`))) {
    fail('prover must not be executed from the lane checkout (a branch must not judge its own evidence)')
  }
  if (toolTop !== null) {
    const gitDir = realpathSync(gitText(toolTop, ['rev-parse', '--path-format=absolute', '--git-dir']).trim())
    const gitCommonDir = realpathSync(gitText(toolTop, ['rev-parse', '--path-format=absolute', '--git-common-dir']).trim())
    if (gitDir !== gitCommonDir) {
      fail('prover must not be executed from a linked lane worktree (use the trusted default-branch tool tree)')
    }
    if (runPath && existsSync(runPath)) {
      const branchMetaPath = join(dirname(realpathSync(runPath)), 'branch.json')
      if (existsSync(branchMetaPath)) {
        const branchMeta = JSON.parse(readFileSync(branchMetaPath, 'utf8'))
        const toolBranchRes = gitRaw(toolTop, ['symbolic-ref', '--short', 'HEAD'], { allow: [0, 128] })
        const toolBranch = toolBranchRes.status === 0 ? toolBranchRes.stdout.trim() : null
        if (toolBranch && typeof branchMeta?.branch === 'string' && toolBranch === branchMeta.branch) {
          fail(`prover must not be executed from the run branch checkout ${JSON.stringify(toolBranch)}`)
        }
      }
    }
  }
  return toolTop
}

async function loadRunRecordHelpers(repoRoot, runPath) {
  assertTrustedToolLocation(repoRoot, runPath)
  if (!runRecordHelpers) {
    runRecordHelpers = await import(pathToFileURL(join(SUPPORT_DIR, 'run-record.mjs')).href)
  }
  return runRecordHelpers
}

async function loadEngineHelpers(repoRoot, runPath) {
  assertTrustedToolLocation(repoRoot, runPath)
  if (!engineHelpers) {
    engineHelpers = await import(pathToFileURL(TRUSTED_EXIT_ENGINE_PATH).href)
  }
  return engineHelpers
}

function loadVerifiedRepeatContext({ repoRoot, runDir, run, stage, round, roundHeads, byRound, verification, createGitProvenanceContext, canonicalJson }) {
  const allByStageId = new Map()
  const adjMetaByRound = new Map()
  const roundsForContext = []
  for (const rh of roundHeads) {
    roundsForContext.push({ round: rh.round, status: 'complete', reviewedHead: rh.head })
    if (rh.round >= round) continue
    const priorAdjPath = join(runDir, 'adjudications', `${stage}-r${rh.round}.json`)
    if (!existsSync(priorAdjPath)) fail(`missing retained adjudication for ${stage} round ${rh.round}`)
    const priorAdjBytes = readFileSync(priorAdjPath)
    let priorAdj
    try {
      priorAdj = JSON.parse(priorAdjBytes.toString('utf8'))
    } catch {
      fail(`adjudication ${stage}-r${rh.round} is not valid JSON`)
    }
    if (priorAdj.run_id !== run.run_id || priorAdj.stage !== stage || priorAdj.round !== rh.round || priorAdj.reviewed_head !== rh.head) {
      fail(`adjudication ${stage}-r${rh.round} scope mismatch`)
    }
    const priorPasses = byRound.get(rh.round)
    const priorPassPaths = priorPasses.map((rp) => join(runDir, 'passes', `${rp.name}.json`))
    const av = spawnSync(
      process.execPath,
      [VALIDATOR_PATH, 'adjudication', priorAdjPath, ...priorPassPaths.flatMap((p) => ['--pass', p]), '--run-id', run.run_id, '--initiated-by', run.initiated_by],
      { encoding: 'utf8', maxBuffer: MAX_GIT_BUFFER },
    )
    if (av.error || av.status !== 0) fail(`adjudication ${stage}-r${rh.round} failed schema/pass binding validation`)
    const vr = verification.rounds.find((x) => x.round === rh.round)
    if (!vr || vr.has_adjudication !== true || !vr.adjudication || typeof vr.adjudication !== 'object' || Array.isArray(vr.adjudication)) {
      fail(`verification.${stage}.json is missing the bound adjudication for ${stage} round ${rh.round}`)
    }
    const priorAdjCanonSha = sha256(canonicalJson(priorAdj))
    const vrAdjCanonSha = sha256(canonicalJson(vr.adjudication))
    if (priorAdjCanonSha !== vrAdjCanonSha) {
      fail(`adjudication ${stage}-r${rh.round} conflicts with governing verification.${stage}.json adjudication (digest mismatch)`)
    }
    if (!Array.isArray(vr.findings)) {
      fail(`verification.${stage}.json round ${rh.round} is missing findings`)
    }
    const vrDispById = new Map(vr.findings.map((vf) => [vf.id, vf.disposition]))
    const receiptedPriorIds = new Set(priorPasses.flatMap((rp) => rp.envelope.payload.findings.map((pf) => pf.id)))
    const dispById = new Map()
    for (const entry of priorAdj.adjudications ?? []) {
      if (!receiptedPriorIds.has(entry.finding_id)) {
        fail(`adjudication ${stage}-r${rh.round} references non-receipted finding ${entry.finding_id}`)
      }
      if (!vrDispById.has(entry.finding_id) || vrDispById.get(entry.finding_id) !== entry.disposition) {
        fail(`adjudication ${stage}-r${rh.round} disposition for ${entry.finding_id} conflicts with verification.${stage}.json`)
      }
      dispById.set(entry.finding_id, entry.disposition)
    }
    adjMetaByRound.set(rh.round, { sha256: sha256(priorAdjBytes), head: rh.head })
    for (const rp of priorPasses) {
      for (const pf of rp.envelope.payload.findings) {
        if (!dispById.has(pf.id)) {
          fail(`receipted finding ${pf.id} is missing from bound adjudication ${stage}-r${rh.round}`)
        }
        allByStageId.set(pf.id, {
          ...pf,
          round: rh.round,
          reviewedHead: rp.envelope.head,
          disposition: dispById.get(pf.id),
        })
      }
    }
  }
  const gitCtx = createGitProvenanceContext(repoRoot, roundsForContext)
  return { allByStageId, adjMetaByRound, gitCtx }
}

function proveRepeatClaim({ round, head, finding, vEntry, repeatCtx, actualPrior, legacyVerifier, verifyFingerprint }) {
  const repeatMatch = /^repeat-of:(.+)$/.exec(finding.fingerprint)
  if (!repeatMatch || vEntry.verified_fingerprint !== finding.fingerprint) {
    fail(`finding ${finding.id} has unverified fingerprint; only retained repeat-of claims can be recovered`)
  }
  if (!isSafeRepoPath(finding.path)) {
    fail(`unsafe finding path ${JSON.stringify(finding.path)}`)
  }
  const repeatTarget = repeatCtx.allByStageId.get(repeatMatch[1])
  if (!repeatTarget || repeatTarget.round >= round || !UNRESOLVED_DISPOSITIONS.has(repeatTarget.disposition)) {
    fail(`finding ${finding.id} has unverified fingerprint; target ${JSON.stringify(repeatMatch[1])} is not a deferred, declined, or filed earlier-round finding`)
  }
  const fv = verifyFingerprint({ ...finding, round, reviewedHead: head }, repeatCtx.allByStageId, actualPrior, repeatCtx.gitCtx)
  if (fv.status !== 'verified' && fv.status !== 'corrected') {
    fail(`finding ${finding.id} has unverified fingerprint: ${fv.reason ?? 'undecidable'}`)
  }
  return {
    proofEntry: {
      kind: 'legacy-retained-repeat-proof',
      finding_id: finding.id,
      path: finding.path,
      line: finding.line,
      asserted_fingerprint: finding.fingerprint,
      verified_fingerprint: fv.value,
      fingerprint_status: fv.status,
      legacy_fingerprint_status: 'unverified',
      ...(fv.status === 'corrected' ? { correction_reason: fv.reason } : {}),
      target_id: repeatTarget.id,
      target_round: repeatTarget.round,
      target_head: repeatTarget.reviewedHead,
      target_path: repeatTarget.path,
      target_line: repeatTarget.line,
      target_disposition: repeatTarget.disposition,
      target_adjudication_sha256: repeatCtx.adjMetaByRound.get(repeatTarget.round).sha256,
      merge_base: legacyVerifier.mergeBase,
      merge_base_verifier_sha256: legacyVerifier.verifierSha256,
    },
    fingerprint: fv.value,
    fingerprint_status: fv.status,
  }
}

function proveShiftedOrigin({ repoRoot, stage, round, head, finding, vEntry, resolvedFp, resolvedFpStatus, commitChainAsc, roundHeads, actualPrior, legacyVerifier, blobCache }) {
  if (finding.provenance !== 'original' || vEntry.verified_provenance !== 'original') {
    fail(`finding ${finding.id} originally asserted ${JSON.stringify(finding.provenance)}, not "original"`)
  }
  if (resolvedFpStatus !== 'verified' && resolvedFpStatus !== 'corrected') {
    fail(`finding ${finding.id} requires a verified or corrected fingerprint`)
  }
  if (!isSafeRepoPath(finding.path)) {
    fail(`unsafe finding path ${JSON.stringify(finding.path)}`)
  }
  if (!Number.isSafeInteger(finding.line) || finding.line < 1) fail(`finding ${finding.id} is not line-anchored`)
  if (actualPrior.some((e) => e.renamed_from !== null && (e.path === finding.path || e.renamed_from === finding.path))) {
    fail(`path ${JSON.stringify(finding.path)} involves a rename in history.${stage}.json`)
  }
  if (!legacyAmbiguousTouch(finding, round, actualPrior)) {
    fail(`finding ${finding.id} unverified status is not explained by earlier-round shifts`)
  }

  // Pass 1: trace the anchor line backward across every commit in the first-parent
  // chain and intersect the maximal untouched span (before, after) around it.
  const targetLines = readBlobLines(repoRoot, head, finding.path, blobCache)
  if (finding.line > targetLines.length) fail(`${finding.id}: anchor line ${finding.line} exceeds file length ${targetLines.length}`)
  const anchorByCommit = new Map([[head, finding.line]])
  let curAnchor = finding.line
  let maxBefore = finding.line - 1
  let maxAfter = targetLines.length - finding.line

  for (let i = commitChainAsc.length - 1; i > 0; i -= 1) {
    const prevCommit = commitChainAsc[i - 1]
    const nextCommit = commitChainAsc[i]
    const nextLines = readBlobLines(repoRoot, nextCommit, finding.path, blobCache)
    const prevLines = readBlobLines(repoRoot, prevCommit, finding.path, blobCache)
    const step = traceAnchorStep(repoRoot, prevCommit, nextCommit, finding.path, curAnchor, nextLines.length, prevLines.length, `${finding.id} ${prevCommit.slice(0, 7)}..${nextCommit.slice(0, 7)}`)
    if (prevLines[step.prevAnchor - 1] !== targetLines[finding.line - 1]) fail(`${finding.id}: anchor line bytes changed at ${prevCommit}`)
    maxBefore = Math.min(maxBefore, step.safeBefore)
    maxAfter = Math.min(maxAfter, step.safeAfter)
    curAnchor = step.prevAnchor
    anchorByCommit.set(prevCommit, curAnchor)
  }

  // Corroborate every round-to-round boundary directly against the commit trace.
  for (let i = roundHeads.length - 1; i > 0; i -= 1) {
    const prevRh = roundHeads[i - 1]
    const nextRh = roundHeads[i]
    if (prevRh.head === nextRh.head) continue
    const nextLines = readBlobLines(repoRoot, nextRh.head, finding.path, blobCache)
    const prevLines = readBlobLines(repoRoot, prevRh.head, finding.path, blobCache)
    const step = traceAnchorStep(repoRoot, prevRh.head, nextRh.head, finding.path, anchorByCommit.get(nextRh.head), nextLines.length, prevLines.length, `${finding.id} r${prevRh.round}->r${nextRh.round}`)
    if (step.prevAnchor !== anchorByCommit.get(prevRh.head)) fail(`${finding.id}: round ${prevRh.round}->${nextRh.round} direct diff conflicts with commit trace`)
    maxBefore = Math.min(maxBefore, step.safeBefore)
    maxAfter = Math.min(maxAfter, step.safeAfter)
  }

  // Select the canonical untouched multi-line context window (prefer symmetric
  // 4+1+4, shifting into the opposite untouched side when an adjacent edit or
  // file boundary caps one side — e.g. 5+1+3 for lines 1263..1271 when 1272 changed).
  let after = Math.min(4, maxAfter)
  let before = Math.min(4, maxBefore)
  if (before + 1 + after < TARGET_BLOCK_LINES) before = Math.min(maxBefore, TARGET_BLOCK_LINES - 1 - after)
  if (before + 1 + after < TARGET_BLOCK_LINES) after = Math.min(maxAfter, TARGET_BLOCK_LINES - 1 - before)
  const blockLen = before + 1 + after
  if (before < 1 || after < 1 || blockLen < MIN_BLOCK_LINES) {
    fail(`${finding.id}: insufficient unchanged context around anchor line ${finding.line} (before=${before}, after=${after}; need >=1 each and >=${MIN_BLOCK_LINES} total)`)
  }
  const blockLines = targetLines.slice(finding.line - 1 - before, finding.line + after)
  if (!blockLines.some((line) => line.trim().length > 0)) fail(`${finding.id}: context block contains only whitespace`)

  // Pass 2: verify global uniqueness of `blockLines` at the exact mapped start
  // line in every commit across the chain, ruling out any alternative mapping.
  for (const commit of commitChainAsc) {
    const lines = readBlobLines(repoRoot, commit, finding.path, blobCache)
    const expectedStart = anchorByCommit.get(commit) - before
    const matches = findBlockOccurrences(lines, blockLines)
    if (matches.length !== 1) fail(`${finding.id}: context block has ${matches.length} match(es) at ${commit} (unique mapping required)`)
    if (matches[0] !== expectedStart) fail(`${finding.id}: unique block at ${commit} starts at line ${matches[0]}, conflicting with mapped line ${expectedStart}`)
  }

  return {
    finding_id: finding.id,
    path: finding.path,
    line: finding.line,
    asserted_provenance: 'original',
    verified_provenance: 'original',
    provenance_status: 'verified',
    legacy_provenance_status: 'unverified',
    fingerprint: resolvedFp,
    fingerprint_status: resolvedFpStatus,
    preceding_lines: before,
    following_lines: after,
    block_line_count: blockLen,
    anchor_offset: before,
    block_sha256: sha256(Buffer.from(blockLines.join(''), 'utf8')),
    merge_base: legacyVerifier.mergeBase,
    merge_base_verifier_sha256: legacyVerifier.verifierSha256,
    revision_trace: roundHeads.map((rh) => {
      const line = anchorByCommit.get(rh.head)
      return { round: rh.round, head: rh.head, line, block_start: line - before, block_end: line + after }
    }),
    commit_count: commitChainAsc.length,
  }
}

function runTrustedExitVerification({ repoRoot, runDir, stage, head, recordedBase, historyPath, headsPath, toolTop, readJson }) {
  const runPolicy = readJson(join(runDir, 'policy.json'), 'policy.json')
  const rigor = runPolicy?.rigor?.level
  if (typeof rigor !== 'string' || !rigor) {
    fail('policy.json is missing rigor.level for trusted exit re-derivation')
  }
  const tmpDir = mkdtempSync(join(tmpdir(), 'trusted-exit-'))
  try {
    const baseEntries = gitText(repoRoot, ['-c', 'core.quotePath=false', 'ls-tree', '--full-tree', '-z', recordedBase, '--', ':(literal).devflow.toml']).split('\0').filter(Boolean)
    const tmpPolicy = join(tmpDir, '.devflow.toml')
    const policyArgs = ['--policy', tmpPolicy]
    if (baseEntries.length === 1) {
      const tab = baseEntries[0].indexOf('\t')
      const [mode, type, oid] = baseEntries[0].slice(0, tab).split(' ')
      if (baseEntries[0].slice(tab + 1) !== '.devflow.toml' || type !== 'blob' || (mode !== '100644' && mode !== '100755') || !SHA40.test(oid)) {
        fail(`merge-base .devflow.toml at ${recordedBase} is not a regular file blob`)
      }
      writeFileSync(tmpPolicy, gitRaw(repoRoot, ['cat-file', 'blob', oid], { encoding: 'buffer' }).stdout)
      policyArgs.push('--merge-base-policy', tmpPolicy)
    } else {
      const trustedPolicy = toolTop ? join(toolTop, '.devflow.toml') : null
      if (!trustedPolicy || !existsSync(trustedPolicy)) fail(`merge base ${recordedBase} lacks .devflow.toml and trusted tool root lacks .devflow.toml`)
      writeFileSync(tmpPolicy, readFileSync(trustedPolicy))
      policyArgs.push('--merge-base-policy-absent')
    }
    const args = [
      TRUSTED_EXIT_ENGINE_PATH,
      '--run', runDir,
      '--stage', stage,
      ...policyArgs,
      '--rigor', rigor,
      '--current-head', head,
      '--repo-root', repoRoot,
      '--history', historyPath,
      '--heads', headsPath,
      '--verification-only',
      '--json',
    ]
    const res = spawnSync(process.execPath, args, { cwd: toolTop ?? SUPPORT_DIR, env: gitEnv(), encoding: 'utf8', maxBuffer: MAX_GIT_BUFFER })
    if (res.error || res.status !== 0) {
      const detail = (res.stderr || res.stdout || res.error?.message || '').trim()
      fail(`trusted exit engine verification failed (exit ${res.status ?? 'unknown'})${detail ? `: ${detail}` : ''}`)
    }
    let doc
    try {
      doc = JSON.parse(res.stdout)
    } catch {
      fail('trusted exit engine returned invalid JSON')
    }
    if (doc?.stage !== stage || !Array.isArray(doc?.verified_findings) || (doc.diagnostics ?? []).some((d) => d?.level === 'reject')) {
      fail(`trusted exit engine returned an invalid verification projection for stage ${stage}`)
    }
    const engineSha256 = sha256(readFileSync(TRUSTED_EXIT_ENGINE_PATH))
    const byId = indexVerified(doc.verified_findings, 'trusted dev-flow-exit.mjs')
    const corrByKey = new Map((doc.corrections ?? []).map((c) => [`${c.finding_id}:${c.field}`, c.evidence]))
    return { engineSha256, byId, corrByKey }
  } finally {
    rmSync(tmpDir, { recursive: true, force: true })
  }
}

export async function proveRetainedOrigin({ repoRoot: repoRootArg, runPath: runPathArg, stage, round, head, findingId = null, redactNarrative = false, useTrustedEngine = false }) {
  if (!CONFIDENCE_STAGES.has(stage)) fail(`stage must be challenge or review, got ${JSON.stringify(stage)}`)
  if (!Number.isSafeInteger(round) || round < 2 || round > MAX_ROUNDS) fail(`round must be an integer in 2..${MAX_ROUNDS}`)
  if (typeof head !== 'string' || !SHA40.test(head)) fail('head must be a 40-char commit SHA')
  if (findingId !== null && (typeof findingId !== 'string' || !findingId)) fail('findingId must be a non-empty string when supplied')
  if (typeof redactNarrative !== 'boolean') fail('redactNarrative must be a boolean')
  if (typeof useTrustedEngine !== 'boolean') fail('useTrustedEngine must be a boolean')

  const toolTop = assertTrustedToolLocation(repoRootArg, runPathArg)
  const { validateFile, canonicalJson, readJson, branchHead } = await loadRunRecordHelpers(repoRootArg, runPathArg)
  const runPath = realpathSync(runPathArg)
  const runDir = dirname(runPath)
  validateFile('run', runPath, 'run record')
  const run = readJson(runPath, 'run.json')
  if (typeof run.run_id !== 'string' || !SAFE_ID.test(run.run_id) || !run.stage_transitions?.some((t) => t.stage === stage)) {
    fail(`run.json does not record stage ${stage}`)
  }
  const transitions = run.stage_transitions
  let lastStageIdx = -1
  for (let i = transitions.length - 1; i >= 0; i -= 1) {
    if (transitions[i].stage === stage) { lastStageIdx = i; break }
  }
  const hasLaterStage = lastStageIdx >= 0 && lastStageIdx < transitions.length - 1

  const lane = existsSync(join(runDir, 'branch.json'))
    ? branchHead(runDir, realpathSync(repoRootArg))
    : { repoRoot: realpathSync(repoRootArg), head: null }
  const repoRoot = realpathSync(lane.repoRoot)
  assertCleanGit(repoRoot)

  // Load and validate receipted passes for stage rounds 1..round.
  const expectedRole = stage === 'challenge' ? 'challenger' : 'reviewer'
  const byRound = new Map()
  const seenPass = new Set()
  const seenFindings = new Set()
  let hasLaterStageRound = false
  for (const r of (run.receipts ?? []).filter((e) => e.kind === 'pass')) {
    if (seenPass.has(r.file)) fail(`duplicate pass receipt ${r.file}`)
    seenPass.add(r.file)
    const passPath = join(runDir, 'passes', `${r.file}.json`)
    const env = readJson(passPath, `pass ${r.file}`)
    for (const f of env?.payload?.findings ?? []) {
      if (typeof f?.id !== 'string' || seenFindings.has(f.id)) fail(`duplicate or invalid finding id ${JSON.stringify(f?.id)}`)
      seenFindings.add(f.id)
    }
    if (env.role === 'integrator' || env.payload?.stage !== stage) continue
    if (env.status !== 'completed' || env.role !== expectedRole || env.run?.run_id !== run.run_id || env.run?.initiated_by !== run.initiated_by || env.head !== env.payload?.reviewed_head || !SHA40.test(env.head)) {
      fail(`receipted pass ${r.file} fails scope binding`)
    }
    if (env.payload.round > round) {
      hasLaterStageRound = true
      continue
    }
    const v = spawnSync(process.execPath, [VALIDATOR_PATH, 'envelope', passPath, '--run-id', run.run_id, '--initiated-by', run.initiated_by], { encoding: 'utf8', maxBuffer: MAX_GIT_BUFFER })
    if (v.error || v.status !== 0) fail(`receipted pass ${r.file} failed envelope validation`)
    if (!byRound.has(env.payload.round)) byRound.set(env.payload.round, [])
    byRound.get(env.payload.round).push({ name: r.file, envelope: env })
  }
  const isAdvancedLane = hasLaterStageRound || hasLaterStage

  const roundHeads = []
  for (let r = 1; r <= round; r += 1) {
    const list = byRound.get(r)
    if (!list?.length) fail(`missing receipted pass for ${stage} round ${r}`)
    const rh = list[0].envelope.head
    if (list.some((p) => p.envelope.head !== rh)) fail(`conflicting reviewed_head values in ${stage} round ${r}`)
    if (r === round && rh !== head) fail(`round ${stage}-r${round} head ${rh} does not match requested --head ${head}`)
    roundHeads.push({ round: r, head: rh })
  }
  const targetPasses = byRound.get(round)
  const adjudication = readJson(join(runDir, 'adjudications', `${stage}-r${round}.json`), `adjudication ${stage}-r${round}`)
  if (adjudication.run_id !== run.run_id || adjudication.stage !== stage || adjudication.round !== round || adjudication.reviewed_head !== head) {
    fail(`adjudication ${stage}-r${round} scope mismatch`)
  }

  // Canonical governing verdict.json (when belonging to this stage and final)
  // and verification.<stage>.json from runDir only. When a lane has already
  // advanced past this round or stage, recover from verification.<stage>.json
  // without requiring verdict.json, the active stage, or branch tip to match.
  const verdictPath = join(runDir, 'verdict.json')
  const verificationPath = join(runDir, `verification.${stage}.json`)
  const hasVerdictFile = existsSync(verdictPath)
  const rawVerdict = hasVerdictFile ? readJson(verdictPath, 'verdict.json') : null
  const useVerdict = Boolean(rawVerdict && rawVerdict.stage === stage && FINAL_OUTCOMES.has(rawVerdict.outcome))
  if (useVerdict && (rawVerdict.diagnostics ?? []).some((d) => d?.level === 'reject')) {
    fail(`verdict.json is not a clean final governing verdict for stage ${stage}`)
  }
  if (!useVerdict && !isAdvancedLane) {
    fail(`verdict.json is not a clean final governing verdict for stage ${stage}`)
  }
  const verification = readJson(verificationPath, `verification.${stage}.json`)
  if (verification.stage !== stage || !Array.isArray(verification.rounds) || (verification.diagnostics ?? []).some((d) => d?.level === 'reject')) {
    fail(`verification.${stage}.json is invalid for stage ${stage}`)
  }
  for (const rh of roundHeads) {
    if (useVerdict && Array.isArray(rawVerdict.retained_rounds) && !rawVerdict.retained_rounds.includes(rh.round)) {
      fail(`verdict.json excludes ${stage} round ${rh.round}`)
    }
    const vr = verification.rounds.find((x) => x.round === rh.round)
    if (!vr || vr.status !== 'complete' || vr.reviewed_head !== rh.head) fail(`verification.${stage}.json conflicts with receipted round ${rh.round}`)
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
  }
  const curVr = verification.rounds.find((x) => x.round === round)
  if (curVr?.has_adjudication === true) {
    if (!curVr.adjudication || typeof curVr.adjudication !== 'object' || sha256(canonicalJson(adjudication)) !== sha256(canonicalJson(curVr.adjudication))) {
      fail(`adjudication ${stage}-r${round} conflicts with governing verification.${stage}.json adjudication (digest mismatch)`)
    }
  }

  const verificationById = indexVerified(verification.verified_findings, `verification.${stage}.json`)
  const verdictById = useVerdict ? indexVerified(rawVerdict.verified_findings, 'verdict.json') : null
  const governingById = useVerdict ? verdictById : verificationById
  const vRoundFindings = new Map((curVr?.findings ?? []).map((f) => [f.id, f]))

  // Cross-check owner Git-derived heads.json, merge-base legacy verifier, and history.<stage>.json against immutable Git.
  const headsPath = join(runDir, 'heads.json')
  const historyPath = join(runDir, `history.${stage}.json`)
  const headsMap = readJson(headsPath, 'heads.json')
  const history = readJson(historyPath, `history.${stage}.json`)
  if (!Array.isArray(history)) fail(`history.${stage}.json must be an array`)
  const { commitChainAsc, recordedBase } = validateHeadsChain(repoRoot, headsMap, roundHeads, head, lane.head, { requireBranchTipInHeads: !isAdvancedLane })
  const legacyVerifier = assertKnownLegacyMergeBaseVerifier(repoRoot, recordedBase, head)
  const expectedPrior = []
  for (let i = 0; i < roundHeads.length - 1; i += 1) {
    expectedPrior.push(...computeGitLedger(repoRoot, roundHeads[i].round, roundHeads[i].head, roundHeads[i + 1].head))
  }
  const actualPrior = history.filter((e) => e.round < round)
  if (canonicalJson(sortLedger(actualPrior)) !== canonicalJson(sortLedger(expectedPrior))) {
    fail(`history.${stage}.json conflicts with immutable Git diffs across ${stage} rounds 1..${round}`)
  }

  // Validate every finding in this round and prove every unverified provenance
  // and/or repeat-of fingerprint; refuse only when a specific finding cannot be
  // proven, naming it.
  const roundFindings = targetPasses.flatMap((p) => p.envelope.payload.findings)
  const adjudicatedIds = new Set((adjudication.adjudications ?? []).map((a) => a.finding_id))
  if (findingId !== null && !roundFindings.some((f) => f.id === findingId)) {
    fail(`finding ${findingId} is not in ${stage}-r${round}`)
  }
  let hasUnverified = false
  let needsRepeatContext = false
  for (const f of roundFindings) {
    if (!adjudicatedIds.has(f.id)) fail(`finding ${f.id} is missing from adjudication`)
    const ge = governingById.get(f.id)
    const vire = verificationById.get(f.id)
    const vrf = vRoundFindings.get(f.id)
    if (!ge || !vire || !vrf || canonicalJson(ge) !== canonicalJson(vire) || vrf.provenance_status !== ge.provenance_status || vrf.verified_provenance !== ge.verified_provenance || vrf.fingerprint_status !== ge.fingerprint_status || vrf.verified_fingerprint !== ge.verified_fingerprint) {
      fail(`verdict.json and verification.${stage}.json disagree on finding ${f.id}`)
    }
    if (ge.provenance_status === 'unverified' || ge.fingerprint_status === 'unverified') hasUnverified = true
    if (ge.fingerprint_status === 'unverified') needsRepeatContext = true
  }
  if (!hasUnverified) {
    if (findingId !== null) {
      const ve = governingById.get(findingId)
      fail(`finding ${findingId} is not legacy-unverified (status=${ve.provenance_status})`)
    }
    fail(`no unverified findings in ${stage}-r${round}`)
  }

  const helpers = needsRepeatContext ? await loadEngineHelpers(repoRoot, runPath) : null
  const repeatCtx = needsRepeatContext
    ? loadVerifiedRepeatContext({ repoRoot, runDir, run, stage, round, roundHeads, byRound, verification, createGitProvenanceContext: helpers.createGitProvenanceContext, canonicalJson })
    : null
  const trustedResult = useTrustedEngine
    ? runTrustedExitVerification({ repoRoot, runDir, stage, head, recordedBase, historyPath, headsPath, toolTop, readJson })
    : null
  const blobCache = new Map()
  const provenFindings = []
  const resolvedById = new Map()

  for (const f of roundFindings) {
    const ve = governingById.get(f.id)
    const te = trustedResult?.byId.get(f.id) ?? null
    let resolvedProv = ve.verified_provenance
    let resolvedProvStatus = ve.provenance_status
    let resolvedFp = ve.verified_fingerprint
    let resolvedFpStatus = ve.fingerprint_status
    let repeatProof = null
    let originProof = null
    let trustedFpResolved = false
    let trustedProvResolved = false
    let fpCorrectionReason = null
    let provCorrectionReason = null

    if (ve.fingerprint_status === 'unverified') {
      if (te && (te.fingerprint_status === 'verified' || te.fingerprint_status === 'corrected')) {
        resolvedFp = te.verified_fingerprint
        resolvedFpStatus = te.fingerprint_status
        trustedFpResolved = true
        if (te.fingerprint_status === 'corrected') {
          fpCorrectionReason = trustedResult.corrByKey.get(`${f.id}:fingerprint`) ?? null
        }
      } else {
        const res = proveRepeatClaim({ round, head, finding: f, vEntry: ve, repeatCtx, actualPrior, legacyVerifier, verifyFingerprint: helpers.verifyFingerprint })
        repeatProof = res.proofEntry
        resolvedFp = res.fingerprint
        resolvedFpStatus = res.fingerprint_status
      }
    }
    if (ve.provenance_status === 'unverified') {
      if (te && (te.provenance_status === 'verified' || te.provenance_status === 'corrected')) {
        resolvedProv = te.verified_provenance
        resolvedProvStatus = te.provenance_status
        trustedProvResolved = true
        if (te.provenance_status === 'corrected') {
          provCorrectionReason = trustedResult.corrByKey.get(`${f.id}:provenance`) ?? null
        }
      } else {
        originProof = proveShiftedOrigin({
          repoRoot,
          stage,
          round,
          head,
          finding: f,
          vEntry: ve,
          resolvedFp,
          resolvedFpStatus,
          commitChainAsc,
          roundHeads,
          actualPrior,
          legacyVerifier,
          blobCache,
        })
        resolvedProv = 'original'
        resolvedProvStatus = 'verified'
      }
    }
    if (trustedProvResolved || trustedFpResolved) {
      provenFindings.push({
        kind: 'legacy-trusted-exit-engine-proof',
        finding_id: f.id,
        provenance_status: resolvedProvStatus,
        verified_provenance: resolvedProv,
        legacy_provenance_status: ve.provenance_status,
        fingerprint_status: resolvedFpStatus,
        verified_fingerprint: resolvedFp,
        legacy_fingerprint_status: ve.fingerprint_status,
        ...(provCorrectionReason ? { provenance_correction_reason: provCorrectionReason } : {}),
        ...(fpCorrectionReason ? { fingerprint_correction_reason: fpCorrectionReason } : {}),
        trusted_engine_sha256: trustedResult.engineSha256,
        merge_base: legacyVerifier.mergeBase,
        merge_base_verifier_sha256: legacyVerifier.verifierSha256,
      })
    }
    if (originProof) provenFindings.push(originProof)
    if (repeatProof) provenFindings.push(repeatProof)
    if (trustedProvResolved || trustedFpResolved || originProof || repeatProof) {
      resolvedById.set(f.id, {
        provenance: resolvedProv,
        provenance_status: resolvedProvStatus,
        fingerprint: resolvedFp,
        fingerprint_status: resolvedFpStatus,
      })
    }
  }

  const hasTrustedProof = provenFindings.some((p) => p.kind === 'legacy-trusted-exit-engine-proof')
  const hasOriginProof = provenFindings.some((p) => p.kind === undefined)
  const hasRepeatProof = provenFindings.some((p) => p.kind === 'legacy-retained-repeat-proof')
  const proofKindsCount = (hasTrustedProof ? 1 : 0) + (hasOriginProof ? 1 : 0) + (hasRepeatProof ? 1 : 0)
  const topKind = proofKindsCount > 1
    ? 'legacy-retained-round-proof'
    : hasTrustedProof
      ? 'legacy-trusted-exit-engine-proof'
      : hasRepeatProof
        ? 'legacy-retained-repeat-proof'
        : 'legacy-retained-origin-proof'
  const earliestOrigin = provenFindings.map((p) => (
    p.kind === 'legacy-retained-repeat-proof'
      ? { round: p.target_round, head: p.target_head }
      : { round: roundHeads[0].round, head: roundHeads[0].head }
  )).sort((a, b) => a.round - b.round)[0]

  const findingAttributions = roundFindings.map((f) => {
    const ve = governingById.get(f.id)
    const r = resolvedById.get(f.id)
    return {
      id: f.id,
      provenance: r ? r.provenance : ve.verified_provenance,
      provenance_status: r ? r.provenance_status : ve.provenance_status,
      fingerprint: r ? r.fingerprint : ve.verified_fingerprint,
      fingerprint_status: r ? r.fingerprint_status : ve.fingerprint_status,
    }
  })

  const projectedPasses = targetPasses.map(({ envelope }) => {
    const clone = JSON.parse(JSON.stringify(envelope))
    clone.payload.findings = clone.payload.findings.map((f) => {
      const ve = governingById.get(f.id)
      const r = resolvedById.get(f.id)
      return {
        ...f,
        provenance: r ? r.provenance : ve.verified_provenance,
        fingerprint: r ? r.fingerprint : ve.verified_fingerprint,
      }
    })
    return clone
  })

  // A recovered round (advanced past this round or stage, or without a clean
  // final verdict.json for this stage) publishes ONLY round-bound proven facts:
  // receipts, adjudication, and verified/corrected finding attributions — never
  // a later round's exit decision or a pre-adjudication action.
  const includeExit = useVerdict && !isAdvancedLane

  return {
    schema: 1,
    kind: topKind,
    run_id: run.run_id,
    stage,
    round,
    reviewed_head: head,
    origin_round: earliestOrigin.round,
    origin_head: earliestOrigin.head,
    merge_base: legacyVerifier.mergeBase,
    merge_base_verifier_path: legacyVerifier.verifierPath,
    merge_base_verifier_sha256: legacyVerifier.verifierSha256,
    governing_verdict_sha256: includeExit ? sha256(readFileSync(verdictPath)) : null,
    governing_verification_sha256: sha256(readFileSync(verificationPath)),
    history_sha256: sha256(readFileSync(historyPath)),
    heads_sha256: sha256(readFileSync(headsPath)),
    proven_findings: provenFindings,
    projection: {
      run_id: run.run_id,
      stage,
      round,
      reviewed_head: head,
      passes: redactNarrative ? redactPassesNarrative(projectedPasses) : projectedPasses,
      adjudication: redactNarrative ? redactAdjudicationNarrative(adjudication) : adjudication,
      ...(includeExit ? { exit: rawVerdict } : {}),
      findingAttributions,
      legacy_origin_proofs: provenFindings,
      ...(redactNarrative ? { narrative_redaction: NARRATIVE_REDACTION_MODE } : {}),
    },
  }
}

export async function validatePublicationProvenance({ runDir, runPath, laneRoot, stage, round, head, receiptedPasses, adjudication, projection }) {
  if (!CONFIDENCE_STAGES.has(stage)) {
    if (projection.legacy_origin_proofs !== undefined) fail('legacy_origin_proofs is only permitted for challenge or review')
    if (projection.narrative_redaction !== undefined) fail('narrative_redaction is only permitted with legacy_origin_proofs')
    return
  }
  if (projection.findingAttributions !== undefined && projection.findingAttributions !== null) {
    if (!Array.isArray(projection.findingAttributions)) fail('projection findingAttributions must be an array or null')
    if (projection.findingAttributions.some((a) => a?.provenance_status === 'unverified' || a?.fingerprint_status === 'unverified')) {
      fail('projection carries unverified attribution; unproven claims remain blocked')
    }
  }
  const { canonicalJson, readJson } = await loadRunRecordHelpers(laneRoot, runPath)
  const retainedFindings = receiptedPasses.flatMap((name) => readJson(join(runDir, 'passes', name), `pass ${name}`).payload?.findings ?? [])
  if (retainedFindings.length === 0) {
    if (projection.legacy_origin_proofs !== undefined) fail('legacy_origin_proofs is not permitted for a round with no findings')
    if (projection.narrative_redaction !== undefined) fail('narrative_redaction is only permitted with legacy_origin_proofs')
    return
  }

  const verdictPath = join(runDir, 'verdict.json')
  const verificationPath = join(runDir, `verification.${stage}.json`)
  const hasVerdict = existsSync(verdictPath) && readJson(verdictPath, 'verdict.json').stage === stage
  const hasVerification = existsSync(verificationPath) && readJson(verificationPath, `verification.${stage}.json`).stage === stage
  if (!hasVerdict && !hasVerification) {
    if (projection.legacy_origin_proofs !== undefined) fail('legacy_origin_proofs requires governing verdict.json and verification.<stage>.json')
    if (projection.narrative_redaction !== undefined) fail('narrative_redaction is only permitted with legacy_origin_proofs')
    if (Array.isArray(projection.exit?.verified_findings)) {
      const byId = indexVerified(projection.exit.verified_findings, 'projection.exit')
      for (const f of retainedFindings) {
        const v = byId.get(f.id)
        if (!v || v.provenance_status === 'unverified' || v.fingerprint_status === 'unverified') fail(`unverified finding ${f.id}; unproven claims cannot be published`)
      }
    }
    return
  }

  const primary = hasVerdict ? readJson(verdictPath, 'verdict.json') : readJson(verificationPath, `verification.${stage}.json`)
  const byId = indexVerified(primary.verified_findings, hasVerdict ? 'verdict.json' : `verification.${stage}.json`)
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
    if (projection.legacy_origin_proofs !== undefined) fail('legacy_origin_proofs supplied when governing verification has no unverified provenance')
    if (projection.narrative_redaction !== undefined) fail('narrative_redaction is only permitted with legacy_origin_proofs')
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

  if (!Array.isArray(projection.legacy_origin_proofs) || projection.legacy_origin_proofs.length === 0) {
    if (unverifiedFpIds.length > 0) {
      fail(`unverified fingerprint for ${unverifiedFpIds[0]}; unproven claims cannot be published`)
    }
    fail(`unverified provenance for ${unverifiedProvIds[0]}; prove retained origin before publication`)
  }
  const redactNarrative = projection.narrative_redaction !== undefined
  if (redactNarrative && projection.narrative_redaction !== NARRATIVE_REDACTION_MODE) {
    fail(`unsupported narrative_redaction mode ${JSON.stringify(projection.narrative_redaction)}`)
  }
  const useTrustedEngine = projection.legacy_origin_proofs.some((p) => p?.kind === 'legacy-trusted-exit-engine-proof')
  const recomputed = await proveRetainedOrigin({ repoRoot: laneRoot, runPath, stage, round, head, redactNarrative, useTrustedEngine })
  if (canonicalJson(projection.legacy_origin_proofs) !== canonicalJson(recomputed.proven_findings)) {
    fail('projection legacy_origin_proofs does not match freshly recomputed Git proof')
  }
  if (canonicalJson(projection.findingAttributions) !== canonicalJson(recomputed.projection.findingAttributions)) {
    fail('projection findingAttributions does not match freshly recomputed proven attributions')
  }
  if (recomputed.projection.exit === undefined) {
    if (projection.exit !== undefined) {
      fail('recovery projection must not carry an exit decision')
    }
  } else if (!projection.exit || canonicalJson(projection.exit) !== canonicalJson(recomputed.projection.exit)) {
    fail('projection exit must preserve the governing raw verdict.json intact')
  }
  if (canonicalJson(projection.passes) !== canonicalJson(recomputed.projection.passes)) {
    fail(redactNarrative
      ? 'projection passes do not match freshly recomputed deterministic narrative-redacted passes'
      : 'projection passes do not match freshly recomputed verification-bound passes')
  }
  const expectedAdjudication = recomputed.projection.adjudication
  if (canonicalJson(projection.adjudication) !== canonicalJson(expectedAdjudication) && canonicalJson(projection.adjudication) !== canonicalJson(expectedAdjudication.adjudications)) {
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
  const usage = 'usage: prove-retained-origin.mjs --repo-root DIR --run FILE --stage challenge|review --round N --head SHA [--finding ID] [--trusted-engine] [--redact-narrative]'
  try {
    const opts = {}
    let redactNarrative = false
    let useTrustedEngine = false
    const argv = process.argv.slice(2)
    for (let i = 0; i < argv.length; i += 1) {
      if (argv[i] === '--redact-narrative') {
        if (redactNarrative) fail(usage)
        redactNarrative = true
        continue
      }
      if (argv[i] === '--trusted-engine') {
        if (useTrustedEngine) fail(usage)
        useTrustedEngine = true
        continue
      }
      const name = argv[i]?.startsWith('--') ? argv[i].slice(2) : ''
      if (!['repo-root', 'run', 'stage', 'round', 'head', 'finding'].includes(name) || !argv[i + 1] || opts[name]) fail(usage)
      opts[name] = argv[++i]
    }
    if (['repo-root', 'run', 'stage', 'round', 'head'].some((k) => !opts[k]) || !/^[1-9][0-9]*$/.test(opts.round)) fail(usage)
    const proof = await proveRetainedOrigin({
      repoRoot: opts['repo-root'],
      runPath: opts.run,
      stage: opts.stage,
      round: Number(opts.round),
      head: opts.head,
      findingId: opts.finding ?? null,
      redactNarrative,
      useTrustedEngine,
    })
    process.stdout.write(`${JSON.stringify(proof, null, 2)}\n`)
  } catch (error) {
    process.stderr.write(`prove-retained-origin: ${error.message}\n`)
    process.exitCode = 2
  }
}
