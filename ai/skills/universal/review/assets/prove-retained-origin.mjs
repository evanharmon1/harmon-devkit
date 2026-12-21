#!/usr/bin/env node
// dev-flow-recovery-closure: v1
// prove-retained-origin.mjs — recover and verify a retained confidence round
// from an immutable, positively authenticated verifier closure extracted from
// Git (the fetched default branch tip, or an operator-pinned commit or release
// tag proven to be an ancestor of the default branch). Read-only (stdout JSON
// only; never writes or mutates run files, never imports repo code from a
// working tree).

import { createHash } from 'node:crypto'
import { spawnSync } from 'node:child_process'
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
import { dirname, isAbsolute, join, relative, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

export const MAX_COMMITS = 128
export const MAX_ROUNDS = 64
export const MAX_FILE_BYTES = 2 * 1024 * 1024
export const NARRATIVE_REDACTION_MODE = 'narrative-placeholders'
export const REDACTED_NARRATIVE_PLACEHOLDER = '[REDACTED]'
export const RECOVERY_KIND = 'trusted-closure-round-recovery'

const CLOSURE_CAPABILITY_MARKER = '// dev-flow-recovery-closure: v1'
const MAX_GIT_BUFFER = 16 * 1024 * 1024
const CONFIDENCE_STAGES = new Set(['challenge', 'review'])
const FINAL_OUTCOMES = new Set(['continue', 'converged', 'diverging', 'capped'])
const VALID_STATUSES = new Set(['verified', 'corrected', 'unverified'])
const SHA40 = /^[0-9a-f]{40}$/
const SAFE_ID = /^[A-Za-z0-9][A-Za-z0-9._-]*$/
const CLOSURE_PREFIXES = ['ai/skills/universal', '.agents/skills', '.claude/skills']
const REQUIRED_CLOSURE_FILES = [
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

function canonicalJsonLocal(value) {
  if (value === undefined) return undefined
  if (value === null || typeof value !== 'object') return JSON.stringify(value)
  if (Array.isArray(value)) return `[${value.map((v) => (v === undefined ? 'null' : canonicalJsonLocal(v))).join(',')}]`
  const keys = Object.keys(value)
    .filter((k) => value[k] !== undefined)
    .sort()
  return `{${keys.map((k) => `${JSON.stringify(k)}:${canonicalJsonLocal(value[k])}`).join(',')}}`
}

function readJsonLocal(file, label) {
  let text
  try {
    text = readFileSync(file, 'utf8')
  } catch {
    fail(`${label} not found: ${file}`)
  }
  try {
    return JSON.parse(text)
  } catch {
    fail(`${label} is not valid JSON: ${file}`)
  }
}

function canonicalDir(dirPath, label) {
  if (typeof dirPath !== 'string' || !dirPath) fail(`${label} must be a non-empty directory path`)
  const abs = resolve(dirPath)
  if (!existsSync(abs)) fail(`${label} does not exist: ${dirPath}`)
  const real = realpathSync(abs)
  if (!lstatSync(real).isDirectory()) fail(`${label} is not a directory: ${dirPath}`)
  return real
}

function canonicalFile(filePath, label) {
  if (typeof filePath !== 'string' || !filePath) fail(`${label} must be a non-empty file path`)
  const abs = resolve(filePath)
  if (!existsSync(abs)) fail(`${label} does not exist: ${filePath}`)
  const real = realpathSync(abs)
  if (!lstatSync(real).isFile()) fail(`${label} is not a regular file: ${filePath}`)
  return real
}

// Inherit owner Git configuration (including approved safe.directory entries)
// without adding trust or disabling hooks; strip only repo-targeting overrides.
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

function gitRaw(repoRoot, args, { encoding = 'utf8', allow = [0], isolateDiff = false } = {}) {
  const absRoot = canonicalDir(repoRoot, 'repoRoot')
  const res = spawnSync('git', [
    '--no-replace-objects',
    '-C', absRoot,
    ...args,
  ], {
    cwd: absRoot,
    env: gitEnv({ isolateDiff }),
    encoding: encoding === 'buffer' ? 'buffer' : 'utf8',
    maxBuffer: MAX_GIT_BUFFER,
  })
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

// Matches run-record.mjs ledgerEntries ambient Git config (including settings
// like diff.interHunkContext) while preserving --no-ext-diff and --no-textconv.
function computeGitLedger(repoRoot, roundNum, fromSha, toSha) {
  const base = ['-c', 'core.quotePath=false', 'diff', '--no-ext-diff', '--no-color', '--no-textconv', '-M']
  const entries = []
  for (const item of parseNameStatusZ(gitText(repoRoot, [...base, '--name-status', '-z', fromSha, toSha]))) {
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
        ...base,
        '--unified=0',
        '--src-prefix=a/',
        '--dst-prefix=b/',
        fromSha,
        toSha,
        '--',
        ...(renamed ? [`:(literal)${item.source}`] : []),
        `:(literal)${item.path}`,
      ]),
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

function indexVerified(list, label) {
  if (!Array.isArray(list)) fail(`${label}: verified_findings must be an array`)
  const map = new Map()
  for (const item of list) {
    if (
      !item
      || typeof item !== 'object'
      || Array.isArray(item)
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

// Shared governing-artifact selection used identically by both recovery and
// publication verification so an indeterminate verdict.json written by a failed
// later same-stage pass never masks an intact verification.<stage>.json.
export function selectGoverningVerification(runDir, stage) {
  const verdictPath = join(runDir, 'verdict.json')
  const verificationPath = join(runDir, `verification.${stage}.json`)

  let verdict = null
  let verdictUsable = false
  if (existsSync(verdictPath)) {
    verdict = readJsonLocal(verdictPath, 'verdict.json')
    verdictUsable = Boolean(
      verdict
      && typeof verdict === 'object'
      && !Array.isArray(verdict)
      && verdict.stage === stage
      && FINAL_OUTCOMES.has(verdict.outcome)
      && Array.isArray(verdict.verified_findings)
      && !(verdict.diagnostics ?? []).some((d) => d?.level === 'reject'),
    )
  }

  let verification = null
  let verificationUsable = false
  if (existsSync(verificationPath)) {
    verification = readJsonLocal(verificationPath, `verification.${stage}.json`)
    verificationUsable = Boolean(
      verification
      && typeof verification === 'object'
      && !Array.isArray(verification)
      && verification.stage === stage
      && Array.isArray(verification.rounds)
      && Array.isArray(verification.verified_findings)
      && !(verification.diagnostics ?? []).some((d) => d?.level === 'reject'),
    )
  }

  const primary = verificationUsable ? verification : (verdictUsable ? verdict : null)
  const primaryLabel = verificationUsable ? `verification.${stage}.json` : (verdictUsable ? 'verdict.json' : null)
  const primaryPath = verificationUsable ? verificationPath : (verdictUsable ? verdictPath : null)
  return {
    verdictPath,
    verificationPath,
    verdict,
    verdictUsable,
    verification,
    verificationUsable,
    primary,
    primaryLabel,
    primaryPath,
  }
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

// ---------------------------------------------------------------------------
// Trusted verifier closure authentication and extraction
// ---------------------------------------------------------------------------

function listClosureEntriesFromCommit(toolRoot, commit) {
  for (const prefix of CLOSURE_PREFIXES) {
    // Reject symlinked skill directories at this prefix (e.g. .agents/skills/* in source repo).
    const topChecks = gitText(toolRoot, [
      '-c', 'core.quotePath=false',
      'ls-tree', '-z', commit, '--',
      `${prefix}/dev-flow-support`,
      `${prefix}/review`,
    ]).split('\0').filter(Boolean)
    if (topChecks.length === 0) continue
    const anyNonTree = topChecks.some((entry) => {
      const tab = entry.indexOf('\t')
      const [mode, type] = entry.slice(0, tab).split(' ')
      return mode !== '040000' || type !== 'tree'
    })
    if (anyNonTree) continue

    const raw = gitText(toolRoot, [
      '-c', 'core.quotePath=false',
      'ls-tree', '-r', '-z', commit, '--',
      `${prefix}/dev-flow-support/assets`,
      `${prefix}/review/assets`,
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
  fail(`commit ${commit} does not contain a complete review and dev-flow-support tool closure`)
}

function resolveDefaultBranchCommit(toolRoot) {
  const remoteUrl = gitText(toolRoot, ['remote', 'get-url', 'origin']).trim()
  if (!remoteUrl) fail('tool repository has no origin remote')
  const symref = gitText(toolRoot, ['ls-remote', '--symref', 'origin', 'HEAD'])
  const match = /^ref: (refs\/heads\/[^\s]+)\s+HEAD$/m.exec(symref)
  if (!match) fail('origin has no resolvable default branch')
  const defaultBranchRef = match[1]
  const defaultTracking = `refs/remotes/origin/${defaultBranchRef.slice('refs/heads/'.length)}`
  gitRaw(toolRoot, ['fetch', '--no-tags', 'origin', `+${defaultBranchRef}:${defaultTracking}`])
  gitRaw(toolRoot, ['symbolic-ref', 'refs/remotes/origin/HEAD', defaultTracking])
  const defaultCommit = gitText(toolRoot, ['rev-parse', '--verify', `${defaultTracking}^{commit}`]).trim()
  if (!SHA40.test(defaultCommit)) fail(`default branch ${defaultTracking} did not resolve to a commit`)
  return { defaultTracking, defaultCommit }
}

function resolveOperatorPin(toolRoot, verifierRef, defaultTracking, defaultCommit) {
  if (typeof verifierRef !== 'string' || !verifierRef) {
    fail('verifierRef must be a non-empty commit SHA or release tag')
  }
  if (
    /\s/.test(verifierRef)
    || verifierRef.startsWith('-')
    || verifierRef === 'HEAD'
    || verifierRef.startsWith('refs/heads/')
    || verifierRef.startsWith('refs/remotes/')
    || verifierRef.includes('..')
    || verifierRef.includes('@{')
    || verifierRef.includes('~')
    || verifierRef.includes('^')
    || verifierRef.includes(':')
  ) {
    fail(`verifier pin ${JSON.stringify(verifierRef)} is refused; pin a 40-char commit SHA or release tag that is an ancestor of ${defaultTracking}`)
  }

  let pinnedCommit
  if (SHA40.test(verifierRef)) {
    const verify = gitRaw(toolRoot, ['rev-parse', '--verify', `${verifierRef}^{commit}`], { allow: [0, 128] })
    if (verify.status !== 0 || verify.stdout.trim() !== verifierRef) {
      fail(`verifier pin ${verifierRef} is not an available commit in ${toolRoot}`)
    }
    pinnedCommit = verifierRef
  } else {
    const tagName = verifierRef.startsWith('refs/tags/') ? verifierRef.slice('refs/tags/'.length) : verifierRef
    if (
      !tagName
      || tagName.startsWith('refs/')
      || !/^[A-Za-z0-9][A-Za-z0-9._/-]*$/.test(tagName)
      || tagName.includes('//')
      || tagName.endsWith('/')
      || tagName.endsWith('.lock')
    ) {
      fail(`verifier pin ${JSON.stringify(verifierRef)} is not a valid commit SHA or release tag`)
    }
    const lsOut = gitText(toolRoot, ['ls-remote', 'origin', `refs/tags/${tagName}`, `refs/tags/${tagName}^{}`]).trim()
    if (!lsOut) {
      fail(`verifier tag ${JSON.stringify(verifierRef)} does not exist on origin (branch names and local-only refs are refused)`)
    }
    let directSha = null
    let peeledSha = null
    for (const line of lsOut.split('\n').filter(Boolean)) {
      const [oid, ref] = line.split(/\s+/)
      if (ref === `refs/tags/${tagName}^{}` && SHA40.test(oid)) peeledSha = oid
      else if (ref === `refs/tags/${tagName}` && SHA40.test(oid)) directSha = oid
    }
    const candidateSha = peeledSha ?? directSha
    if (!candidateSha) fail(`verifier tag ${JSON.stringify(verifierRef)} did not resolve to a commit on origin`)
    const check = gitRaw(toolRoot, ['cat-file', '-t', candidateSha], { allow: [0, 128] })
    if (check.status !== 0 || check.stdout.trim() !== 'commit') {
      fail(`verifier tag ${JSON.stringify(verifierRef)} (${candidateSha}) is not an ancestor commit of ${defaultTracking} (${defaultCommit})`)
    }
    pinnedCommit = candidateSha
  }

  const anc = gitRaw(toolRoot, ['merge-base', '--is-ancestor', pinnedCommit, defaultCommit], { allow: [0, 1] })
  if (anc.status !== 0) {
    fail(`verifier pin ${JSON.stringify(verifierRef)} (${pinnedCommit}) is not an ancestor of default branch ${defaultTracking} (${defaultCommit}); a verifier from a lane branch or non-ancestor revision is refused`)
  }
  return pinnedCommit
}

function extractTrustedClosure(toolRepoArg, verifierRef = null) {
  const toolRoot = canonicalDir(toolRepoArg, 'toolRepo')
  assertCleanGit(toolRoot)
  const { defaultTracking, defaultCommit } = resolveDefaultBranchCommit(toolRoot)
  const verifierCommit = verifierRef !== null && verifierRef !== undefined
    ? resolveOperatorPin(toolRoot, verifierRef, defaultTracking, defaultCommit)
    : defaultCommit

  const { sourcePrefix, entries } = listClosureEntriesFromCommit(toolRoot, verifierCommit)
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
    const closureSha256 = `sha256:${manifestHash.digest('hex')}`
    return {
      toolRoot,
      closureDir,
      defaultTracking,
      defaultCommit,
      verifierCommit,
      verifierPin: verifierRef ?? null,
      sourcePrefix,
      fileCount: entries.length,
      closureSha256,
    }
  } catch (error) {
    rmSync(closureDir, { recursive: true, force: true })
    throw error
  }
}

function verifySelfExtractedClosure({ toolRepo, verifierCommit, defaultCommit, verifierPin, sourcePrefix, expectedClosureSha256 }) {
  const selfFile = realpathSync(fileURLToPath(import.meta.url))
  const selfClosureDir = realpathSync(join(dirname(selfFile), '../..'))

  // Never execute from inside any Git working tree.
  const insideWorkTree = spawnSync('git', ['--no-replace-objects', '-C', selfClosureDir, 'rev-parse', '--is-inside-work-tree'], {
    cwd: selfClosureDir,
    env: gitEnv(),
    encoding: 'utf8',
    maxBuffer: MAX_GIT_BUFFER,
  })
  if (insideWorkTree.status === 0 && insideWorkTree.stdout.trim() === 'true') {
    fail('recovery verifier must run from an extracted temporary closure, never from a Git working tree')
  }

  const toolRoot = canonicalDir(toolRepo, 'toolRepo')
  assertCleanGit(toolRoot)
  assertCommit(toolRoot, defaultCommit, 'verifier default commit')
  assertCommit(toolRoot, verifierCommit, 'verifier commit')
  const trackedDefault = gitText(toolRoot, ['rev-parse', '--verify', 'refs/remotes/origin/HEAD^{commit}']).trim()
  if (trackedDefault !== defaultCommit) {
    fail(`verifier default commit ${defaultCommit} disagrees with origin/HEAD ${trackedDefault}`)
  }
  if (verifierPin === null && verifierCommit !== defaultCommit) {
    fail(`unpinned recovery verifier commit ${verifierCommit} does not equal default branch tip ${defaultCommit}`)
  }
  if (gitRaw(toolRoot, ['merge-base', '--is-ancestor', verifierCommit, defaultCommit], { allow: [0, 1] }).status !== 0) {
    fail(`verifier commit ${verifierCommit} is not an ancestor of default branch ${defaultCommit}`)
  }

  const { sourcePrefix: actualPrefix, entries } = listClosureEntriesFromCommit(toolRoot, verifierCommit)
  if (actualPrefix !== sourcePrefix) {
    fail(`verifier closure prefix mismatch: expected ${sourcePrefix}, got ${actualPrefix}`)
  }

  // Collect every physical file inside selfClosureDir (refusing symlinks and extras).
  const onDisk = []
  const walk = (dir) => {
    for (const item of readdirSync(dir, { withFileTypes: true })) {
      const full = join(dir, item.name)
      const st = lstatSync(full)
      if (st.isSymbolicLink()) fail(`extracted closure contains symlink: ${full}`)
      if (st.isDirectory()) walk(full)
      else if (st.isFile()) onDisk.push(relative(selfClosureDir, full).split('\\').join('/'))
      else fail(`extracted closure contains non-regular file: ${full}`)
    }
  }
  walk(selfClosureDir)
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
    const diskBytes = readFileSync(join(selfClosureDir, entry.relPath))
    const gitBytes = gitRaw(toolRoot, ['cat-file', 'blob', entry.oid], { encoding: 'buffer' }).stdout
    if (!diskBytes.equals(gitBytes)) {
      fail(`extracted closure bytes differ from commit ${verifierCommit} at ${entry.relPath}`)
    }
    manifestHash.update(`${entry.mode} ${entry.relPath}\0${sha256(diskBytes)}\n`, 'utf8')
  }
  const recomputedDigest = `sha256:${manifestHash.digest('hex')}`
  if (recomputedDigest !== expectedClosureSha256) {
    fail(`extracted closure digest mismatch: expected ${expectedClosureSha256}, computed ${recomputedDigest}`)
  }
  return {
    closureDir: selfClosureDir,
    toolRoot,
    verifierCommit,
    defaultCommit,
    verifierPin,
    sourcePrefix,
    fileCount: entries.length,
    closureSha256: recomputedDigest,
  }
}

// ---------------------------------------------------------------------------
// Core round recovery (runs exclusively with extracted closure assets)
// ---------------------------------------------------------------------------

function extractCommitBlobIfPresent(repoRoot, commit, relPath, destPath) {
  const entries = gitText(repoRoot, [
    '-c', 'core.quotePath=false',
    'ls-tree', '--full-tree', '-z', commit, '--', `:(literal)${relPath}`,
  ]).split('\0').filter(Boolean)
  if (entries.length === 0) return false
  if (entries.length !== 1) fail(`unexpected ls-tree result for ${relPath} at ${commit}`)
  const tab = entries[0].indexOf('\t')
  const [mode, type, oid] = entries[0].slice(0, tab).split(' ')
  if (entries[0].slice(tab + 1) !== relPath || type !== 'blob' || (mode !== '100644' && mode !== '100755') || !SHA40.test(oid)) {
    fail(`${relPath} at ${commit} is not a regular file blob`)
  }
  const size = Number(gitText(repoRoot, ['cat-file', '-s', oid]).trim())
  if (!Number.isSafeInteger(size) || size < 0 || size > MAX_FILE_BYTES) {
    fail(`${relPath} at ${commit} exceeds ${MAX_FILE_BYTES}-byte bound`)
  }
  writeFileSync(destPath, gitRaw(repoRoot, ['cat-file', 'blob', oid], { encoding: 'buffer' }).stdout, { mode: 0o600 })
  return true
}

function buildUnverifiedReason({ finding, te, droppedRounds, priorById }) {
  const parts = []
  if (droppedRounds.length > 0) {
    parts.push(`ancestry filtering dropped earlier round(s) ${droppedRounds.join(', ')}`)
  }
  if (te.provenance_status === 'unverified') {
    if (!Number.isInteger(finding.line) || finding.line < 1) {
      parts.push('provenance unverified (not line-anchored)')
    } else {
      parts.push(`provenance unverified at ${finding.path}:${finding.line} (ambiguous or untraceable anchor history)`)
    }
  }
  if (te.fingerprint_status === 'unverified') {
    const m = /^(repeat-of|supersedes):(.+)$/.exec(finding.fingerprint ?? '')
    if (m) {
      const targetId = m[2]
      const target = priorById.get(targetId)
      if (!target) {
        parts.push(`fingerprint unverified (referenced id ${JSON.stringify(targetId)} is not a known earlier finding)`)
      } else if (!['defer', 'decline', 'file'].includes(target.disposition)) {
        parts.push(`fingerprint unverified (${finding.fingerprint} targets ${target.path}:${target.line} with disposition ${JSON.stringify(target.disposition)} and lacks ledger fix proof at ${finding.path}:${finding.line})`)
      } else {
        parts.push(`fingerprint unverified (${finding.fingerprint} could not be proven against ${target.path}:${target.line})`)
      }
    } else {
      parts.push(`fingerprint unverified (${JSON.stringify(finding.fingerprint)})`)
    }
  }
  return parts.join('; ') || 'unverified under trusted verifier'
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
  const { validateFile, canonicalJson, readJson, branchHead } = await import(
    pathToFileURL(join(supportDir, 'run-record.mjs')).href
  )

  const normalizedRepoRoot = canonicalDir(repoRootArg, 'repoRoot')
  const normalizedConductorRoot = conductorRootArg ? canonicalDir(conductorRootArg, 'conductorRoot') : normalizedRepoRoot
  const runPath = canonicalFile(runPathArg, 'runPath')
  const runDir = dirname(runPath)

  validateFile('run', runPath, 'run record')
  const run = readJson(runPath, 'run.json')
  if (typeof run.run_id !== 'string' || !SAFE_ID.test(run.run_id) || !run.stage_transitions?.some((t) => t.stage === stage)) {
    fail(`run.json does not record stage ${stage}`)
  }

  // Resolve foreign lane clones through conductorRoot while reading Git objects
  // from lane.repoRoot.
  const lane = existsSync(join(runDir, 'branch.json'))
    ? branchHead(runDir, normalizedConductorRoot)
    : { repoRoot: normalizedRepoRoot, head: null }
  const laneRoot = canonicalDir(lane.repoRoot, 'laneRoot')
  assertCleanGit(laneRoot)

  // Validate every receipted pass for stage rounds 1..round and ensure unique finding IDs.
  const expectedRole = stage === 'challenge' ? 'challenger' : 'reviewer'
  const byRound = new Map()
  const seenPass = new Set()
  const seenFindings = new Set()
  const passMetaByName = new Map()
  for (const r of (run.receipts ?? []).filter((e) => e.kind === 'pass')) {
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
      { encoding: 'utf8', maxBuffer: MAX_GIT_BUFFER },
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

  // Validate retained adjudications for rounds 1..round against their own receipted passes.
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
        validatorPath,
        'adjudication',
        adjPath,
        ...roundPasses.flatMap((rp) => ['--pass', rp.path]),
        '--run-id',
        run.run_id,
        '--initiated-by',
        run.initiated_by,
      ],
      { encoding: 'utf8', maxBuffer: MAX_GIT_BUFFER },
    )
    if (av.error || av.status !== 0) fail(`adjudication ${stage}-r${rh.round} failed schema/pass binding validation`)
    adjudicationsByRound.set(rh.round, { path: adjPath, doc: adj })
    if (rh.round < round) {
      const dispMap = new Map((adj.adjudications ?? []).map((a) => [a.finding_id, a.disposition]))
      for (const rp of roundPasses) {
        for (const f of rp.envelope.payload.findings) {
          priorById.set(f.id, { ...f, round: rh.round, disposition: dispMap.get(f.id) ?? null })
        }
      }
    }
  }

  const targetPasses = byRound.get(round)
  const adjudication = adjudicationsByRound.get(round).doc

  // Cross-check governing verification artifacts using shared selection.
  const gov = selectGoverningVerification(runDir, stage)
  if (!gov.primary) {
    fail(`no usable governing verdict.json or verification.${stage}.json for stage ${stage}`)
  }
  const governingSha256 = sha256(readFileSync(gov.primaryPath))
  const governingById = indexVerified(gov.primary.verified_findings, gov.primaryLabel)
  const verdictById = gov.verdictUsable ? indexVerified(gov.verdict.verified_findings, 'verdict.json') : null
  const verificationById = gov.verificationUsable ? indexVerified(gov.verification.verified_findings, `verification.${stage}.json`) : null

  if (gov.verificationUsable) {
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
      // Bind earlier round dispositions to the adjudication captured by verification.<stage>.json.
      if (vr.has_adjudication === true) {
        const retainedAdj = adjudicationsByRound.get(rh.round).doc
        if (!vr.adjudication || typeof vr.adjudication !== 'object' || canonicalJson(vr.adjudication) !== canonicalJson(retainedAdj)) {
          fail(`adjudication ${stage}-r${rh.round} conflicts with governing verification.${stage}.json adjudication`)
        }
      }
    }
  }

  const roundFindings = targetPasses.flatMap((p) => p.envelope.payload.findings)
  const adjudicatedIds = new Set((adjudication.adjudications ?? []).map((a) => a.finding_id))
  if (findingId !== null && !roundFindings.some((f) => f.id === findingId)) {
    fail(`finding ${findingId} is not in ${stage}-r${round}`)
  }

  const vRoundFindings = gov.verificationUsable
    ? new Map((gov.verification.rounds.find((x) => x.round === round)?.findings ?? []).map((f) => [f.id, f]))
    : null
  const unverifiedIds = []
  for (const f of roundFindings) {
    if (!adjudicatedIds.has(f.id)) fail(`finding ${f.id} is missing from adjudication`)
    const ge = governingById.get(f.id)
    if (!ge) fail(`governing verification omits finding ${f.id}`)
    if (verdictById && verificationById) {
      const ve = verdictById.get(f.id)
      const vire = verificationById.get(f.id)
      if (!ve || !vire || canonicalJson(ve) !== canonicalJson(vire)) {
        fail(`verdict.json and verification.${stage}.json disagree on finding ${f.id}`)
      }
    }
    if (verificationById) {
      const vire = verificationById.get(f.id)
      const vrf = vRoundFindings?.get(f.id)
      if (
        !vire
        || !vrf
        || vrf.provenance_status !== vire.provenance_status
        || vrf.verified_provenance !== vire.verified_provenance
        || vrf.fingerprint_status !== vire.fingerprint_status
        || vrf.verified_fingerprint !== vire.verified_fingerprint
      ) {
        fail(`verification.${stage}.json top-level and round entries disagree on finding ${f.id}`)
      }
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

  // Reconstruct immutable Git first-parent history at `head` (handles post-catch-up
  // heads.json rebuilds while still refusing tampered parent pointers).
  if (lane.head !== null) {
    if (gitRaw(laneRoot, ['merge-base', '--is-ancestor', head, lane.head], { allow: [0, 1] }).status !== 0) {
      fail(`target head ${head} is not an ancestor of run branch tip ${lane.head}`)
    }
  }
  let laneDefaultRef
  try {
    laneDefaultRef = gitText(laneRoot, ['symbolic-ref', 'refs/remotes/origin/HEAD']).trim()
  } catch {
    fail('cannot resolve historical merge base: refs/remotes/origin/HEAD is unset in lane repository')
  }
  const historicalMergeBase = gitText(laneRoot, ['merge-base', laneDefaultRef, head]).trim()
  if (!SHA40.test(historicalMergeBase)) {
    fail(`could not resolve merge base between ${laneDefaultRef} and ${head}`)
  }
  const roundHeadsMap = { [historicalMergeBase]: { parent: null } }
  const walkLines = gitText(laneRoot, ['rev-list', '--first-parent', '--parents', `${historicalMergeBase}..${head}`]).trim().split('\n').filter(Boolean)
  if (walkLines.length > MAX_COMMITS) fail(`commit chain exceeds ${MAX_COMMITS}-commit bound`)
  const chainOrder = [head]
  for (const line of walkLines) {
    const [commit, parent] = line.split(/\s+/)
    roundHeadsMap[commit] = { parent: parent ?? null }
    if (commit !== head) chainOrder.push(commit)
  }
  // If a merge-mode catch-up landed before `head`, the first-parent walk can
  // descend to an earlier base commit that is an ancestor of `historicalMergeBase`
  // and therefore omitted from `${historicalMergeBase}..${head}`. Close every
  // dangling terminal parent as an explicit root so `dev-flow-exit.mjs` can walk
  // the complete first-parent chain cleanly.
  for (const entry of Object.values(roundHeadsMap)) {
    if (entry.parent !== null && !Object.hasOwn(roundHeadsMap, entry.parent)) {
      roundHeadsMap[entry.parent] = { parent: null }
      chainOrder.push(entry.parent)
    }
  }
  chainOrder.push(historicalMergeBase)
  const chainIndex = new Map(chainOrder.map((sha, i) => [sha, i]))

  // Cross-check any retained heads.json entries overlapping this chain for parent tampering.
  const headsPath = join(runDir, 'heads.json')
  if (existsSync(headsPath)) {
    const retainedHeads = readJson(headsPath, 'heads.json')
    if (!retainedHeads || typeof retainedHeads !== 'object' || Array.isArray(retainedHeads)) {
      fail('heads.json must be a JSON object')
    }
    for (const commit of Object.keys(roundHeadsMap)) {
      if (!Object.hasOwn(retainedHeads, commit)) continue
      const entry = retainedHeads[commit]
      if (!entry || typeof entry !== 'object' || Array.isArray(entry) || !Object.hasOwn(entry, 'parent')) {
        fail(`heads.json entry for ${commit} is malformed`)
      }
      if (entry.parent !== null) {
        if (typeof entry.parent !== 'string' || !SHA40.test(entry.parent)) {
          fail(`heads.json parent for ${commit} is malformed`)
        }
        const parts = gitText(laneRoot, ['rev-list', '--parents', '-n', '1', commit]).trim().split(/\s+/)
        if ((parts[1] ?? null) !== entry.parent) {
          fail(`heads.json parent mismatch at ${commit}: recorded ${entry.parent}, Git first-parent is ${parts[1] ?? null}`)
        }
      }
    }
  }

  // Classify earlier rounds against `head`'s first-parent ancestry without crashing
  // when ancestry filtering drops an earlier round.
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
    if (idx > prevIdx) {
      fail(`round ${rh.round} head ${rh.head} violates first-parent history order`)
    }
    prevIdx = idx
    retainedRoundHeads.push(rh)
  }

  // Compute immutable Git diffs across consecutive retained rounds 1..round and
  // cross-check retained history.<stage>.json when no earlier round was dropped.
  const roundHistory = []
  for (let i = 0; i < retainedRoundHeads.length - 1; i += 1) {
    roundHistory.push(...computeGitLedger(
      laneRoot,
      retainedRoundHeads[i].round,
      retainedRoundHeads[i].head,
      retainedRoundHeads[i + 1].head,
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

  // Materialize a temporary round-scoped snapshot of runDir through `stage` round `round`
  // so later incomplete/capped rounds or later stages cannot interfere with re-derivation.
  const runPolicy = readJson(join(runDir, 'policy.json'), 'policy.json')
  const rigor = runPolicy?.rigor?.level
  if (typeof rigor !== 'string' || !rigor) {
    fail('policy.json is missing rigor.level for trusted re-derivation')
  }

  const snapDir = mkdtempSync(join(tmpdir(), 'devflow-recovery-snap-'))
  chmodSync(snapDir, 0o700)
  try {
    mkdirSync(join(snapDir, 'passes'), { recursive: true, mode: 0o700 })
    mkdirSync(join(snapDir, 'adjudications'), { recursive: true, mode: 0o700 })

    // Slice run.receipts strictly through the last pass receipt of (stage, round <= round).
    const allReceipts = run.receipts ?? []
    const targetPassNames = new Set(targetPasses.map((rp) => rp.name))
    let lastTargetIdx = -1
    for (let i = 0; i < allReceipts.length; i += 1) {
      if (allReceipts[i].kind === 'pass' && targetPassNames.has(allReceipts[i].file)) {
        lastTargetIdx = i
      }
    }
    if (lastTargetIdx < 0) fail(`run.json receipts omit ${stage} round ${round} passes`)

    const snapReceipts = []
    const includedPasses = []
    let transitionCount = 0
    for (let i = 0; i <= lastTargetIdx; i += 1) {
      const entry = allReceipts[i]
      if (entry.kind === 'transition') {
        transitionCount += 1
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
      writeFileSync(join(snapDir, 'passes', `${ip.name}.json`), readFileSync(ip.path), { mode: 0o600 })
    }
    // Copy retained adjudications for every included confidence stage/round.
    const copiedAdj = new Set()
    for (const ip of includedPasses) {
      const pStage = ip.envelope.payload?.stage
      const pRound = ip.envelope.payload?.round
      if (!CONFIDENCE_STAGES.has(pStage) || !Number.isInteger(pRound)) continue
      const key = `${pStage}-r${pRound}.json`
      if (copiedAdj.has(key)) continue
      const src = join(runDir, 'adjudications', key)
      if (existsSync(src)) {
        writeFileSync(join(snapDir, 'adjudications', key), readFileSync(src), { mode: 0o600 })
        copiedAdj.add(key)
      }
    }

    const snapTransitions = (run.stage_transitions ?? []).slice(0, transitionCount).map((t) => ({ ...t }))
    if (snapTransitions.length > 0) snapTransitions[snapTransitions.length - 1].exit = null
    const snapSlotFailures = (run.slot_failures ?? []).filter(
      (sf) => sf.stage !== stage || sf.round <= round,
    )
    const snapRun = {
      ...JSON.parse(JSON.stringify(run)),
      stage_transitions: snapTransitions,
      receipts: snapReceipts,
      slot_failures: snapSlotFailures,
      outcome: null,
      outcome_transitions: [],
      promotion: null,
      evidence_comments: [],
      evidence_registrations: [],
    }
    writeFileSync(join(snapDir, 'run.json'), `${JSON.stringify(snapRun, null, 2)}\n`, { mode: 0o600 })
    writeFileSync(join(snapDir, 'policy.json'), readFileSync(join(runDir, 'policy.json')), { mode: 0o600 })
    const snapHeadsPath = join(snapDir, 'heads.json')
    const snapHistoryPath = join(snapDir, `history.${stage}.json`)
    writeFileSync(snapHeadsPath, `${JSON.stringify(roundHeadsMap, null, 2)}\n`, { mode: 0o600 })
    writeFileSync(snapHistoryPath, `${JSON.stringify(roundHistory, null, 2)}\n`, { mode: 0o600 })

    // Extract .devflow.toml from historical merge base and reviewed head when present;
    // when absent at either/both, preserve built-in fallback without touching tool repo files.
    const mbPolicyPath = join(snapDir, 'merge-base.devflow.toml')
    const headPolicyPath = join(snapDir, 'head.devflow.toml')
    const hasMbPolicy = extractCommitBlobIfPresent(laneRoot, historicalMergeBase, '.devflow.toml', mbPolicyPath)
    const hasHeadPolicy = extractCommitBlobIfPresent(laneRoot, head, '.devflow.toml', headPolicyPath)
    const policyArgs = [
      '--policy', hasHeadPolicy ? headPolicyPath : join(snapDir, 'absent.devflow.toml'),
      ...(hasMbPolicy ? ['--merge-base-policy', mbPolicyPath] : (hasHeadPolicy ? ['--merge-base-policy-absent'] : [])),
    ]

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
      env: gitEnv(),
      encoding: 'utf8',
      maxBuffer: MAX_GIT_BUFFER,
    })
    if (res.error || res.status !== 0) {
      const detail = (res.stderr || res.stdout || res.error?.message || '').trim()
      fail(`trusted verifier failed (exit ${res.status ?? 'unknown'})${detail ? `: ${detail}` : ''}`)
    }
    let doc
    try {
      doc = JSON.parse(res.stdout)
    } catch {
      fail('trusted verifier returned invalid JSON')
    }
    if (
      doc?.stage !== stage
      || !Array.isArray(doc?.verified_findings)
      || (doc.diagnostics ?? []).some((d) => d?.level === 'reject')
    ) {
      fail(`trusted verifier returned an invalid verification projection for stage ${stage}`)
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
        return {
          ...f,
          provenance: r.provenance,
          fingerprint: r.fingerprint,
        }
      })
      return clone
    })

    const recoveryRecord = {
      schema: 1,
      kind: RECOVERY_KIND,
      verifier_commit: closure.verifierCommit,
      verifier_default_commit: closure.defaultCommit,
      verifier_pin: closure.verifierPin,
      verifier_closure_sha256: closure.closureSha256,
      verifier_source_prefix: closure.sourcePrefix,
      verifier_file_count: closure.fileCount,
      historical_merge_base: historicalMergeBase,
      governing_verification_sha256: governingSha256,
      recovered_findings: recoveredFindings,
    }

    // Publish ONLY round-bound proven facts: receipts, adjudication, verified or
    // corrected attributions, and the recovery provenance record. Never emit a
    // historical exit decision.
    return {
      schema: 1,
      kind: RECOVERY_KIND,
      run_id: run.run_id,
      stage,
      round,
      reviewed_head: head,
      verifier_commit: closure.verifierCommit,
      verifier_default_commit: closure.defaultCommit,
      verifier_pin: closure.verifierPin,
      verifier_closure_sha256: closure.closureSha256,
      verifier_source_prefix: closure.sourcePrefix,
      verifier_file_count: closure.fileCount,
      historical_merge_base: historicalMergeBase,
      governing_verification_sha256: governingSha256,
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
    const extractedProver = join(closure.closureDir, 'review/assets/prove-retained-origin.mjs')
    const canDelegate = existsSync(extractedProver) && readFileSync(extractedProver, 'utf8').includes(CLOSURE_CAPABILITY_MARKER)
    if (canDelegate) {
      const workerArgs = [
        extractedProver,
        '--run-extracted-closure',
        '--tool-repo', closure.toolRoot,
        '--verifier-commit', closure.verifierCommit,
        '--verifier-default-commit', closure.defaultCommit,
        '--verifier-source-prefix', closure.sourcePrefix,
        '--verifier-closure-sha256', closure.closureSha256,
        '--repo-root', normalizedRepoRoot,
        '--conductor-root', normalizedConductorRoot,
        '--run', normalizedRunPath,
        '--stage', stage,
        '--round', String(round),
        '--head', head,
      ]
      if (closure.verifierPin !== null) workerArgs.push('--verifier-pin', closure.verifierPin)
      if (findingId !== null) workerArgs.push('--finding', findingId)
      if (redactNarrative) workerArgs.push('--redact-narrative')
      const res = spawnSync(process.execPath, workerArgs, {
        cwd: closure.closureDir,
        env: gitEnv(),
        encoding: 'utf8',
        maxBuffer: MAX_GIT_BUFFER,
      })
      if (res.error || res.status !== 0) {
        const detail = (res.stderr || res.stdout || res.error?.message || '').trim()
        fail(detail.replace(/^prove-retained-origin:\s*/, '') || `extracted closure worker failed (exit ${res.status ?? 'unknown'})`)
      }
      return JSON.parse(res.stdout)
    }

    // Operator pinned an older ancestor commit/tag whose prove-retained-origin.mjs
    // predates CLOSURE_CAPABILITY_MARKER: still execute dev-flow-exit.mjs,
    // validate-result-schemas.mjs, and run-record.mjs strictly from closure.closureDir.
    return await runRecoveryWithClosure({
      closure,
      repoRoot: normalizedRepoRoot,
      conductorRoot: normalizedConductorRoot,
      runPath: normalizedRunPath,
      stage,
      round,
      head,
      findingId,
      redactNarrative,
    })
  } finally {
    rmSync(closure.closureDir, { recursive: true, force: true })
  }
}

export async function validatePublicationProvenance({
  runDir,
  runPath,
  laneRoot,
  conductorRoot = null,
  toolRepo = null,
  verifierRef = null,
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
  // Ordinary publication from a single checkout (including solo runs and clean
  // rounds with no findings) stays completely unchanged: no remote fetch, no
  // closure extraction, and no recovery trust check.
  const retainedFindings = receiptedPasses.flatMap(
    (name) => readJsonLocal(join(runDir, 'passes', name), `pass ${name}`).payload?.findings ?? [],
  )
  if (retainedFindings.length === 0) {
    if (hasRecoveryPayload) fail('recovery payload is not permitted for a round with no findings')
    if (projection.narrative_redaction !== undefined) fail('narrative_redaction is only permitted with recovery')
    return
  }

  const gov = selectGoverningVerification(runDir, stage)
  if (!gov.primary) {
    if (hasRecoveryPayload) fail(`recovery requires governing verdict.json or verification.${stage}.json`)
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

  const byId = indexVerified(gov.primary.verified_findings, gov.primaryLabel)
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

  // Recovery publication path: require a valid recovery record, forbid historical
  // exit decisions, and independently re-derive through the trusted Git closure.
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

  // Only an explicit operator --verifier-ref CLI flag may pin an ancestor verifier;
  // never let an untrusted body file downgrade the verifier commit.
  const effectiveConductor = conductorRoot ?? laneRoot
  const effectiveToolRepo = toolRepo ?? effectiveConductor
  const recomputed = await proveRetainedOrigin({
    repoRoot: laneRoot,
    conductorRoot: effectiveConductor,
    toolRepo: effectiveToolRepo,
    verifierRef,
    runPath,
    stage,
    round,
    head,
    redactNarrative,
  })

  if (canonicalJsonLocal(projection.recovery) !== canonicalJsonLocal(recomputed.projection.recovery)) {
    fail('projection recovery record does not match freshly re-derived trusted-closure recovery')
  }
  if (canonicalJsonLocal(projection.findingAttributions) !== canonicalJsonLocal(recomputed.projection.findingAttributions)) {
    fail('projection findingAttributions does not match freshly re-derived proven attributions')
  }
  if (canonicalJsonLocal(projection.passes) !== canonicalJsonLocal(recomputed.projection.passes)) {
    fail(redactNarrative
      ? 'projection passes do not match freshly recomputed deterministic narrative-redacted passes'
      : 'projection passes do not match freshly recomputed verification-bound passes')
  }
  const expectedAdjudication = recomputed.projection.adjudication
  if (
    canonicalJsonLocal(projection.adjudication) !== canonicalJsonLocal(expectedAdjudication)
    && canonicalJsonLocal(projection.adjudication) !== canonicalJsonLocal(expectedAdjudication.adjudications)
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
    const workerMode = argv.includes('--run-extracted-closure')
    const opts = {}
    let redactNarrative = false
    const allowedValueFlags = workerMode
      ? new Set([
        'repo-root', 'conductor-root', 'tool-repo', 'verifier-commit',
        'verifier-default-commit', 'verifier-pin', 'verifier-source-prefix',
        'verifier-closure-sha256', 'run', 'stage', 'round', 'head', 'finding',
      ])
      : new Set([
        'repo-root', 'conductor-root', 'tool-repo', 'verifier-ref',
        'run', 'stage', 'round', 'head', 'finding',
      ])

    for (let i = 0; i < argv.length; i += 1) {
      if (argv[i] === '--redact-narrative') {
        if (redactNarrative) fail(usage)
        redactNarrative = true
        continue
      }
      if (argv[i] === '--run-extracted-closure') continue
      const name = argv[i]?.startsWith('--') ? argv[i].slice(2) : ''
      if (FORBIDDEN_LOCATION_FLAGS.has(name)) {
        fail(`location-selected verifier (--${name}) is refused; recovery runs only from a Git-extracted trusted closure`)
      }
      if (!allowedValueFlags.has(name) || !argv[i + 1] || opts[name]) fail(usage)
      opts[name] = argv[++i]
    }

    if (workerMode) {
      const required = [
        'tool-repo', 'verifier-commit', 'verifier-default-commit',
        'verifier-source-prefix', 'verifier-closure-sha256',
        'repo-root', 'run', 'stage', 'round', 'head',
      ]
      if (required.some((k) => !opts[k]) || !/^[1-9][0-9]*$/.test(opts.round)) fail(usage)
      const closure = verifySelfExtractedClosure({
        toolRepo: opts['tool-repo'],
        verifierCommit: opts['verifier-commit'],
        defaultCommit: opts['verifier-default-commit'],
        verifierPin: opts['verifier-pin'] ?? null,
        sourcePrefix: opts['verifier-source-prefix'],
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
    } else {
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
    }
  } catch (error) {
    process.stderr.write(`prove-retained-origin: ${error.message}\n`)
    process.exitCode = 2
  }
}
