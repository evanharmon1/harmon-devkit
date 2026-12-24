#!/usr/bin/env node
// prove-retained-origin.mjs — ordinary publication provenance gate and thin
// working-tree launcher for trusted-closure retained-round recovery.
// Recovery resolves origin's advertised default-branch OID, fetches with an
// empty refmap (writing no refs), verifies any operator pin as an ancestor of
// that commit, extracts the tool closure into a private temp dir, hashes it,
// and spawns the closure-only worker (`recover-retained-round.mjs`). Never
// imports repo code or runs recovery logic from a working tree.

import { createHash } from 'node:crypto'
import { spawn, spawnSync } from 'node:child_process'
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
import { setImmediate as loopTurn, setTimeout as delay } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'

export const MAX_FILE_BYTES = 2 * 1024 * 1024
export const NARRATIVE_REDACTION_MODE = 'narrative-placeholders'
export const REDACTED_NARRATIVE_PLACEHOLDER = '[REDACTED]'
export const RECOVERY_KIND = 'trusted-closure-round-recovery'

const MAX_GIT_BUFFER = 16 * 1024 * 1024
export const GIT_NETWORK_TIMEOUT_MS = 30_000
// How long the launcher waits for the recovery worker: 1500 s. The stated worst
// case is 1355 s, the largest counts at their measured cost (2026-12-22):
//   - 120 s: the exit engine's full limit (EXIT_ENGINE_TIMEOUT_MS in the worker);
//   - 35 s: local work outside the engine for 128 commits, 64 rounds with two
//     finders each, and about 1000 changed paths over all rounds together, one
//     diff per path and round (a Git call took 4 to 10 ms, a validator run at
//     most 110 ms);
//   - 1200 s: in a partial clone, one download for each of those 1000 changed
//     paths over all rounds together, at the slowest measured 1.2 s.
// The sum of all per-call limits is not used: over 500 calls make it hours.
export const RECOVERY_WORKER_TIMEOUT_MS = 50 * GIT_NETWORK_TIMEOUT_MS
// How long an ended process group may take to disappear.
const GROUP_EXIT_GRACE_MS = 5000
const INTERRUPTS = ['SIGINT', 'SIGTERM', 'SIGHUP', 'SIGQUIT']
const LEFTOVER = '; some of its processes could not be ended'
// How ssh fails, among other reasons, when it cannot ask for something.
const SSH_NEEDS_TERMINAL = /Permission denied \(|Host key verification failed|\/dev\/tty/
const TERMINAL_HINT = '; if ssh had to ask for a passphrase or about a new host key: recovery has no terminal for that; an ssh agent or an HTTPS login avoids it'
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

export function gitRaw(repoRoot, args, { encoding = 'utf8', allow = [0], isolateDiff = false, timeout = GIT_NETWORK_TIMEOUT_MS } = {}) {
  const absRoot = canonicalDir(repoRoot, 'repoRoot')
  const res = spawnSync('git', ['--no-replace-objects', '-C', absRoot, ...args], {
    cwd: absRoot,
    env: childEnv({ isolateDiff }),
    encoding: encoding === 'buffer' ? 'buffer' : 'utf8',
    maxBuffer: MAX_GIT_BUFFER,
    timeout,
  })
  return checkGitResult(res, args, allow, timeout)
}

function checkGitResult(res, args, allow, timeout, note = '') {
  if (res.error || !allow.includes(res.status)) {
    let cmd = args[0] ?? ''
    for (let i = 0; i < args.length; i += 1) {
      if (args[i] === '-c') { i += 1; continue }
      if (!args[i].startsWith('-')) { cmd = args[i]; break }
    }
    if (res.error?.code === 'ETIMEDOUT') {
      fail(`git ${cmd} timed out after ${timeout}ms${note}`)
    }
    const err = (res.stderr ? res.stderr.toString('utf8') : '').trim() || res.error?.message || ''
    fail(`git ${cmd} failed (exit ${res.status ?? 'unknown'})${err ? `: ${err}` : ''}${note}`)
  }
  return res
}

export const gitText = (repoRoot, args, opts) => gitRaw(repoRoot, args, opts).stdout

// gitRaw for a call that may use the network, with the same results. Git leads
// its own process group, so at the limit its transport process ends with it.
export async function gitInGroup(repoRoot, args, { encoding = 'utf8', allow = [0], timeout = GIT_NETWORK_TIMEOUT_MS, interrupts = {} } = {}) {
  const absRoot = canonicalDir(repoRoot, 'repoRoot')
  const res = await runInGroup('git', ['--no-replace-objects', '-C', absRoot, ...args], {
    cwd: absRoot, env: childEnv(), encoding, maxBuffer: MAX_GIT_BUFFER, timeout, interrupts, leaveFinished: true,
  })
  if (interrupts.name) fail(`git was interrupted by ${interrupts.name}`)
  const code = res.timedOut ? 'ETIMEDOUT' : res.error && (res.error.code ?? res.error.message)
  const error = code && { code, message: `spawnSync git ${code}` }
  const note = res.groupGone ? (SSH_NEEDS_TERMINAL.test(res.stderr) ? TERMINAL_HINT : '') : LEFTOVER
  return checkGitResult({ ...res, error }, args, allow, timeout, note)
}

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
    ], { timeout: GIT_NETWORK_TIMEOUT_MS }).split('\0').filter(Boolean)
    if (topChecks.length === 0) continue
    if (topChecks.some((e) => { const [m, t] = e.slice(0, e.indexOf('\t')).split(' '); return m !== '040000' || t !== 'tree' })) continue

    const raw = gitText(toolRoot, [
      '-c', 'core.quotePath=false', 'ls-tree', '-r', '-z', commit, '--',
      `${prefix}/dev-flow-support/assets`, `${prefix}/review/assets`,
    ], { timeout: GIT_NETWORK_TIMEOUT_MS }).split('\0').filter(Boolean)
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

async function resolveDefaultBranchCommit(toolRoot, interrupts) {
  if (!gitText(toolRoot, ['remote', 'get-url', 'origin']).trim()) fail('tool repository has no origin remote')
  const symref = (await gitInGroup(toolRoot, ['ls-remote', '--symref', 'origin', 'HEAD'], { interrupts })).stdout
  const refMatch = /^ref: (refs\/heads\/[^\s]+)\s+HEAD$/m.exec(symref)
  const oidMatch = /^([0-9a-f]{40})\s+HEAD$/m.exec(symref)
  if (!refMatch || !oidMatch) fail('origin has no resolvable default branch')
  const defaultBranchRef = refMatch[1]
  const defaultCommit = oidMatch[1]
  await gitInGroup(toolRoot, ['fetch', '--no-tags', '--no-write-fetch-head', '--no-recurse-submodules', '--refmap=', 'origin', defaultBranchRef], { interrupts })
  assertCommit(toolRoot, defaultCommit, `default branch ${defaultBranchRef}`)
  return { defaultBranchRef, defaultCommit }
}

async function resolveOperatorPin(toolRoot, verifierRef, defaultBranchRef, defaultCommit, interrupts) {
  if (typeof verifierRef !== 'string' || !verifierRef) fail('verifierRef must be a non-empty commit SHA or release tag')
  if (/[\s~^:]|\.\.|@\{|^-|^HEAD$|^refs\/(?:heads|remotes)\//.test(verifierRef)) {
    fail(`verifier pin ${JSON.stringify(verifierRef)} is refused; pin a 40-char commit SHA or release tag that is an ancestor of ${defaultBranchRef}`)
  }
  let pinnedCommit
  if (SHA40.test(verifierRef)) {
    const check = await gitInGroup(toolRoot, ['cat-file', '-t', verifierRef], { allow: [0, 128], interrupts })
    if (check.status !== 0 || check.stdout.trim() !== 'commit') {
      fail(`verifier pin ${verifierRef} is not an available commit in ${toolRoot}`)
    }
    pinnedCommit = verifierRef
  } else {
    const tag = verifierRef.startsWith('refs/tags/') ? verifierRef.slice('refs/tags/'.length) : verifierRef
    if (!tag || tag.startsWith('refs/') || !/^[A-Za-z0-9][A-Za-z0-9._/-]*$/.test(tag) || tag.includes('//') || tag.endsWith('/') || tag.endsWith('.lock')) {
      fail(`verifier pin ${JSON.stringify(verifierRef)} is not a valid commit SHA or release tag`)
    }
    const lsOut = (await gitInGroup(toolRoot, ['ls-remote', 'origin', `refs/tags/${tag}`, `refs/tags/${tag}^{}`], { interrupts })).stdout.trim()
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
    const check = await gitInGroup(toolRoot, ['cat-file', '-t', candidate], { allow: [0, 128], interrupts })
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

async function extractTrustedClosure(toolRepoArg, verifierRef, interrupts) {
  const toolRoot = canonicalDir(toolRepoArg, 'toolRepo')
  assertCleanGit(toolRoot)
  const { defaultBranchRef, defaultCommit } = await resolveDefaultBranchCommit(toolRoot, interrupts)
  const verifierCommit = verifierRef !== null && verifierRef !== undefined
    ? await resolveOperatorPin(toolRoot, verifierRef, defaultBranchRef, defaultCommit, interrupts)
    : defaultCommit
  // A clone without trees downloads them here, where the call can be ended. If Git
  // fails, the synchronous listing decides: it may not need the tree that is missing.
  await gitInGroup(toolRoot, ['ls-tree', '-r', '-z', verifierCommit, '--',
    ...CLOSURE_PREFIXES.flatMap((prefix) => [`${prefix}/dev-flow-support/assets`, `${prefix}/review/assets`])], { allow: [0, 1, 128, null], interrupts })
  const { entries } = listClosureEntriesFromCommit(toolRoot, verifierCommit)
  // Holds the closure and, beside it, the worker's own temporary directory, so
  // removing it also removes what a stopped worker left behind.
  const workDir = mkdtempSync(join(tmpdir(), 'devflow-recovery-closure-'))
  chmodSync(workDir, 0o700)
  const closureDir = join(workDir, 'closure')
  const workerTmpDir = join(workDir, 'tmp')
  try {
    mkdirSync(closureDir, { mode: 0o700 })
    mkdirSync(workerTmpDir, { mode: 0o700 })
    const manifestHash = createHash('sha256')
    for (const entry of entries) {
      // In a partial clone each of these reads may download the object.
      const size = Number((await gitInGroup(toolRoot, ['cat-file', '-s', entry.oid], { interrupts })).stdout.trim())
      if (!Number.isSafeInteger(size) || size < 0 || size > MAX_FILE_BYTES) {
        fail(`trusted verifier closure file ${JSON.stringify(entry.fullPath)} exceeds ${MAX_FILE_BYTES}-byte bound`)
      }
      const bytes = (await gitInGroup(toolRoot, ['cat-file', 'blob', entry.oid], { encoding: 'buffer', interrupts })).stdout
      const dest = join(closureDir, entry.relPath)
      mkdirSync(dirname(dest), { recursive: true, mode: 0o700 })
      writeFileSync(dest, bytes, { flag: 'wx', mode: entry.mode === '100755' ? 0o700 : 0o600 })
      manifestHash.update(`${entry.mode} ${entry.relPath}\0${sha256(bytes)}\n`, 'utf8')
    }
    return { toolRoot, workDir, closureDir, workerTmpDir, verifierCommit, closureSha256: `sha256:${manifestHash.digest('hex')}` }
  } catch (error) {
    removeDir(workDir, error)
    throw error
  }
}

// The first error is the one that comes out; an error of the removal is added
// to its text, and comes out itself only when there was none before.
function removeDir(dir, first) {
  try { rmSync(dir, { recursive: true, force: true }) }
  catch (error) {
    if (!first) throw error
    first.message += `; ${error.message}`
  }
}

// True when the group holds no process but ones that have ended and that their
// parent has not collected yet; signals still find those. False when unknown.
function onlyUncollectedLeft(pgid) {
  const res = spawnSync('ps', ['-A', '-o', 'pgid=', '-o', 'stat='], {
    encoding: 'utf8', maxBuffer: MAX_GIT_BUFFER, timeout: GROUP_EXIT_GRACE_MS,
  })
  if (res.error || res.status !== 0) return false
  return !res.stdout.split('\n').some((line) => {
    const [group, state] = line.trim().split(/\s+/)
    return Number(group) === pgid && !state?.startsWith('Z')
  })
}

// Holds back the signals that would end the launcher, so that it can clean up
// first; release() then ends it by that signal. While a process group is
// running, `forward` passes the signal on to it.
function holdInterrupts() {
  const held = { name: null, forward: null }
  const onInterrupt = (name) => {
    if (held.name) return
    held.name = name
    held.forward?.(name)
  }
  for (const name of INTERRUPTS) process.on(name, onInterrupt)
  held.release = async () => {
    // A signal that came during synchronous work is delivered when the event
    // loop polls; the second turn has a whole poll before it.
    await loopTurn()
    await loopTurn()
    for (const name of INTERRUPTS) process.off(name, onInterrupt)
    if (held.name) process.kill(process.pid, held.name)
  }
  return held
}

// Runs a command as the leader of its own process group and settles only once
// that group is gone, because the caller then releases the publication lock.
// Whatever ends the wait (the command's exit, the bound, the output limit or a
// signal), the whole group is ended: a timeout inside the worker reaches only
// its direct child, and that child's own children stay in this group.
// With leaveFinished, a command that ended by itself, its pipes closed, keeps
// its group: Git may leave a helper there on purpose, such as a credential cache.
// A process that starts its own session leaves the group and is not reached.
async function runInGroup(command, args, { timeout, maxBuffer, interrupts, encoding = 'utf8', leaveFinished = false, ...options }) {
  const result = { status: null, stdout: '', stderr: '', error: null, timedOut: false, groupGone: true }
  let child
  let endWait
  const waitOver = new Promise((done) => { endWait = done })
  let endDrain
  const drained = new Promise((done) => { endDrain = done })
  // False once no process is left in the group. From then on the id is never
  // signalled again, because the system may give it to another group.
  let idFree = false
  const signalGroup = (name) => {
    if (idFree || child?.pid === undefined) return false
    try { return process.kill(-child.pid, name) }
    catch (error) {
      idFree = error.code === 'ESRCH'
      return !idFree
    }
  }
  let forceTimer
  const stop = (name) => {
    // Without a group there is nothing to wait for, only pipes that others hold.
    if (!signalGroup(name)) { endWait(); endDrain() }
    forceTimer ??= setTimeout(endWait, GROUP_EXIT_GRACE_MS)
  }
  interrupts.forward = stop
  const endedItself = () => result.status !== null && !result.error && !result.timedOut && !interrupts.name
  let boundTimer
  let drainTimer
  try {
    child = spawn(command, args, { ...options, detached: true, stdio: ['ignore', 'pipe', 'pipe'] })
    child.once('close', () => { endDrain(); endWait() })
    child.once('error', (error) => { result.error ??= error; endWait() })
    child.once('exit', (code) => {
      result.status = code
      signalGroup(0) // Notes whether the id is free, now that the leader is collected.
      if (!leaveFinished || !endedItself()) endWait()
    })
    let size = 0 // Both streams together, as spawnSync counts them.
    const capture = (stream) => {
      const chunks = []
      // Too many open files: the child has no streams, and 'error' follows.
      if (!stream) return () => ''
      stream.on('error', (error) => { result.error ??= error; endWait() })
      stream.on('data', (chunk) => {
        if (size > maxBuffer) return
        size += chunk.length
        chunks.push(chunk)
        if (size > maxBuffer) {
          result.error ??= Object.assign(new Error(`recovery worker output exceeded ${maxBuffer} bytes`), { code: 'ENOBUFS' })
          endWait()
        }
      })
      return () => (encoding === 'buffer' ? Buffer.concat(chunks) : Buffer.concat(chunks).toString('utf8'))
    }
    const stdout = capture(child.stdout)
    const stderr = capture(child.stderr)
    boundTimer = setTimeout(() => {
      result.timedOut = true
      // Git removes its lock files on SIGTERM.
      if (leaveFinished) stop('SIGTERM')
      else endWait()
    }, timeout)

    await waitOver
    clearTimeout(boundTimer)
    if (leaveFinished && endedItself()) return { ...result, stdout: stdout(), stderr: stderr() }
    const graceEnd = performance.now() + GROUP_EXIT_GRACE_MS
    result.groupGone = !signalGroup('SIGKILL')
    while (!result.groupGone && performance.now() < graceEnd) {
      await delay(10)
      result.groupGone = !signalGroup('SIGKILL')
    }
    if (!result.groupGone) result.groupGone = onlyUncollectedLeft(child.pid)
    // Read what the worker wrote. Only a process outside the group can still
    // hold the pipes open, so this wait shares the same grace period.
    drainTimer = setTimeout(endDrain, Math.max(0, graceEnd - performance.now()))
    if (child.pid !== undefined) await drained
    child.stdout?.destroy()
    child.stderr?.destroy()
    child.unref()
    result.stdout = stdout()
    result.stderr = stderr()
    return result
  } finally {
    clearTimeout(boundTimer)
    clearTimeout(forceTimer)
    clearTimeout(drainTimer)
    interrupts.forward = null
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

  const runDir = dirname(normalizedRunPath)
  if (existsSync(join(runDir, 'branch.json'))) {
    const commonDir = gitText(normalizedConductorRoot, ['rev-parse', '--path-format=absolute', '--git-common-dir']).trim()
    if (!commonDir || join(realpathSync(commonDir), 'dev-flow-v2') !== realpathSync(resolve(runDir, '../..'))) {
      fail('run record is not in the conductor repository; pass --conductor-root explicitly')
    }
  }

  const interrupts = holdInterrupts()
  let closure = null
  let failure = null
  try {
    closure = await extractTrustedClosure(normalizedToolRepo, verifierRef, interrupts)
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
    const res = await runInGroup(process.execPath, workerArgs, {
      cwd: closure.closureDir,
      env: { ...childEnv(), TMPDIR: closure.workerTmpDir },
      maxBuffer: MAX_GIT_BUFFER,
      timeout: RECOVERY_WORKER_TIMEOUT_MS,
      interrupts,
    })
    const leftover = res.groupGone ? '' : LEFTOVER
    if (interrupts.name) fail(`recovery for ${stage} round ${round} was interrupted by ${interrupts.name}${leftover}`)
    // Never echo the output of a worker that was stopped (Invariant 11).
    if (res.timedOut) {
      fail(`recovery for ${stage} round ${round} was stopped after ${RECOVERY_WORKER_TIMEOUT_MS}ms${leftover}`)
    }
    if (leftover) fail(`recovery for ${stage} round ${round} ended${leftover}`)
    if (res.error) fail(res.error.message)
    if (res.status !== 0) {
      const detail = res.stderr.trim()
      fail(detail.replace(/^recover-retained-round:\s*/, '') || `recovery worker failed (exit ${res.status ?? 'unknown'})`)
    }
    return JSON.parse(res.stdout)
  } catch (error) {
    failure = error
    throw error
  } finally {
    try { if (closure) removeDir(closure.workDir, failure) }
    finally { await interrupts.release() }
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
  if (reservedReplay) {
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

  if (canonicalJson(projection) !== canonicalJson(recomputed.projection)) {
    fail('recovery projection does not match freshly re-derived trusted-closure projection')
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
