#!/usr/bin/env node
// Compose existing writers; never acquire a new slate lock or revise a plan.
// Usage: provision-lane.mjs --slate ID --session ID --owner-token TOKEN
//                         --lane ID --facts FILE --policy FILE --nonce NONCE [--model ID] [--at UTC]
// dev-flow lane lease protocol v3
// dev-flow leased command group protocol v1
// lease WORKTREE prints a command prefix. run ID -- COMMAND validates it.
// release ADMIN drops reservations only after Git has removed the checkout.
// recover WORKTREE ID replaces a known lost grant after operator confirmation.
// If activate fails, repeat the same provisioning command to resume that kickoff.
import { ChildProcess, execFileSync, spawn, spawnSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import {
  accessSync, closeSync, constants, existsSync, fchmodSync, fstatSync, linkSync, lstatSync, mkdirSync, mkdtempSync,
  openSync, readFileSync, readdirSync, readlinkSync, realpathSync, renameSync, rmSync, statSync, unlinkSync, writeFileSync,
} from 'node:fs'
import { constants as osConstants, tmpdir } from 'node:os'
import { basename, dirname, isAbsolute, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  originRepository, repository, itemRepository, assertDispatchCapacity, checkSlateLock,
  Refusal, UsageError, assertRunOwner, currentPlan, itemKey, laneInit, lanePolicyProjection,
  parseFlags, readJson, requireId, resolveAt, runCli, stateRoot, validateFile, withMutex,
} from '../../dev-flow-support/assets/run-record.mjs'
import { effectiveFence, pathMatches } from '../../dev-flow-support/assets/plan-revise.mjs'
import { namedGateDirectory, userGates } from '../../dev-flow-support/assets/gate-runner.mjs'
import { dispatchPreflight } from './dispatch-preflight.mjs'
import { assertDisjointFences, buildBriefValues, renderBrief, validateFacts } from './lane-brief-values.mjs'

const ASSETS = dirname(realpathSync(fileURLToPath(import.meta.url)))
const MONITOR = join(ASSETS, 'dev-flow-monitor.sh')

function git(args, cwd = process.cwd()) {
  try {
    return execFileSync('git', ['--no-replace-objects', ...args], { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
      env: { ...process.env, GIT_NO_REPLACE_OBJECTS: '1' } }).trim()
  } catch {
    throw new Refusal('could not verify the provisioned worktree or Git history')
  }
}

function monitor(args) {
  try {
    return execFileSync('bash', [MONITOR, ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
  } catch (error) {
    const hint = args[0] === 'activate'
      ? 'inspect durable state, then repeat the same provisioning command to retry activation'
      : 'inspect durable state before retrying'
    throw new Refusal(`monitor refused: ${String(error.stderr || '').trim() || `exit ${error.status}`}; ${hint}`)
  }
}

function contains(worktree, ancestor, descendant) {
  if (ancestor === descendant) return true
  try {
    execFileSync('git', ['--no-replace-objects', 'merge-base', '--is-ancestor', ancestor, descendant], { cwd: worktree, stdio: 'ignore',
      env: { ...process.env, GIT_NO_REPLACE_OBJECTS: '1' } })
    return true
  } catch (error) {
    if (error.status === 1) return false
    throw new Refusal('could not verify the provisioned worktree or Git history')
  }
}

// The one rule for where a lane branch may stand when it is provisioned
// (#2102; #2275 and #2289 reuse it). HEAD is read once. HEAD at the recorded
// base always passes. HEAD ahead of it passes only when the caller allows it,
// the base is an ancestor of HEAD and the worktree is clean. `expectedHead`
// refuses a HEAD that moved since an earlier verification. Returns the
// verified entry HEAD.
export function laneEntryHead(worktree, base, { allowAhead = false, expectedHead } = {}) {
  const head = git(['rev-parse', 'HEAD'], worktree)
  if (expectedHead !== undefined && head !== expectedHead) {
    throw new Refusal(`lane branch HEAD moved from ${expectedHead} to ${head} after the fence scan; retry`)
  }
  if (head !== base) {
    if (!allowAhead) throw new Refusal('facts.worktree_path must be the prepared lane branch at the validated plan base in this clone')
    if (!contains(worktree, base, head)) throw new Refusal(`reactivated lane branch does not contain the validated plan base ${base}`)
    if (git(['status', '--porcelain', '--untracked-files=all'], worktree)) {
      throw new Refusal('reactivated lane worktree must be clean before provisioning')
    }
  }
  return head
}

// A reactivated lane: `plan-revise.mjs reactivate --run-id` gave this lane its
// current run id. The revision that introduced that run id must replace the
// same lane (issue, branch, repository) while the issue stays bound to the same
// delivery PR, and the replaced run must be a terminal run this slate owns.
// `replace-unprovisioned` cannot produce that: it refuses a replaced run whose
// directory this slate owns, so a lane renamed or replaced before it ever ran
// never counts as reactivated.
function reactivationPredecessor(document, plan, lane, root, slate) {
  const issueKeyOf = itemKey(plan, lane, 'issue')
  const boundPr = (snapshot) => snapshot.issues.find((entry) => itemKey(snapshot, entry) === issueKeyOf)?.pr
  const pr = boundPr(plan)
  if (!Number.isInteger(pr) || pr < 1) return
  const plans = document.revisions.map((revision) => revision.plan)
  const at = plans.findIndex((snapshot) => snapshot.lanes.some((entry) => entry.lane === lane.lane && entry.run_id === lane.run_id))
  if (at < 1) return
  const previous = plans[at - 1]
  const before = previous.lanes.find((entry) => entry.lane === lane.lane)
  if (!before || before.run_id === lane.run_id || before.branch !== lane.branch ||
      itemKey(previous, before, 'issue') !== issueKeyOf || itemRepository(previous, before) !== itemRepository(plan, lane) ||
      boundPr(previous) !== pr || boundPr(plans[at]) !== pr) return
  const runDir = join(root, 'runs', requireId('run-id', before.run_id))
  const ownerFile = join(runDir, 'owner-slate')
  const runFile = join(runDir, 'run.json')
  if (!existsSync(ownerFile) || readFileSync(ownerFile, 'utf8').trim() !== slate || !existsSync(runFile)) return
  validateFile('run', runFile, 'reactivated lane predecessor run')
  const run = readJson(runFile, 'reactivated lane predecessor run')
  if (run.run_id === before.run_id && run.outcome !== null) return runDir
}

export function isReactivatedLane(document, plan, lane, root, slate) {
  return Boolean(reactivationPredecessor(document, plan, lane, root, slate))
}

// Pre-handoff runs start at generation one. A legacy run can lack a
// binding, but an existing one must name this delivery and checkout.
function predecessorLease(runDir, branch) {
  if (!runDir) return
  const file = join(runDir, 'lane-lease.json')
  if (!entry(file)) return
  const lease = ownedRecord(file)
  const bound = ownedRecord(join(runDir, 'branch.json'))
  if (!entry(runDir)?.isDirectory() || !entry(join(runDir, 'run.json'))?.isFile() ||
      !entry(join(runDir, 'owner-slate'))?.isFile() || lease?.run_id !== basename(runDir) ||
      lease.generation !== 1 || !uuid(lease.id) || bound?.version !== 1 ||
      bound.run_id !== lease.run_id || bound.branch !== branch) {
    throw new Refusal('invalid predecessor lane lease for reactivation')
  }
  return lease.id
}

// Git's own list of repository-local variables (GIT_DIR, GIT_WORK_TREE,
// GIT_INDEX_FILE, GIT_OBJECT_DIRECTORY, GIT_COMMON_DIR, ...). Every scratch
// command drops all of them and names its repository explicitly, so an
// inherited override (a Git hook exports GIT_INDEX_FILE) never selects another
// repository, object store or index.
let localGitVars
function repositoryVariables() {
  return localGitVars ??= execFileSync('git', ['rev-parse', '--local-env-vars'], { cwd: tmpdir(), encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
    env: Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('GIT_'))) }).split('\n').filter(Boolean)
}

function isolatedGitEnv(selection = {}) {
  const variables = repositoryVariables()
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !variables.includes(key)))
  return { ...env, GIT_NO_REPLACE_OBJECTS: '1', ...selection }
}

function checkGitSelectors(cwd) {
  if (!process.env.GIT_DIR && !process.env.GIT_WORK_TREE && !process.env.GIT_COMMON_DIR) return
  const args = ['rev-parse', '--show-toplevel', '--absolute-git-dir', '--path-format=absolute', '--git-common-dir']
  if (git(args, cwd) !== scratchGit(args, cwd).trim()) throw new Refusal('inherited Git selectors conflict with the lane checkout')
}

// Listings scale with the change, not with the repository, but a large change
// must still refuse clearly rather than as an unexplained Git failure.
const SCRATCH_MAX_BUFFER = 256 * 1024 * 1024
function scratchGit(args, cwd, selection) {
  try {
    return execFileSync('git', ['--no-replace-objects', ...args], { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
      maxBuffer: SCRATCH_MAX_BUFFER, env: isolatedGitEnv(selection) })
  } catch (error) {
    if (error.code === 'ENOBUFS') throw new Refusal(`git ${args[0]} output exceeds ${SCRATCH_MAX_BUFFER} bytes; the lane change is too large to scan`)
    throw new Refusal('could not verify the provisioned worktree or Git history')
  }
}

// An ahead lane's change since the recorded base, from one raw diff: every
// path it touches must lie in its effective fence (fence plus expansions;
// `reactivate` folds the earlier run's expansions into the fence), or the
// unpublished commits would reach the next push unchecked. Returns the fenced
// additions with their mode and object.
function aheadLaneAdditions(source, selection, base, entryHead, lane) {
  const fence = effectiveFence(lane).map((entry) => entry.path)
  const fields = scratchGit(['diff', '--raw', '-z', '--no-abbrev', '--no-renames', '--no-ext-diff', '--no-textconv',
    '--ignore-submodules=none', base, entryHead], source, selection).split('\0')
  const changes = []
  for (let index = 0; index + 1 < fields.length; index += 2) {
    const [, mode, object, status] = /^:\d+ (\d+) [0-9a-f]+ ([0-9a-f]+) (\S+)$/.exec(fields[index]) ?? []
    if (!status) throw new Refusal('could not verify the provisioned worktree or Git history')
    changes.push({ mode, object, status, path: fields[index + 1] })
  }
  const outside = changes.filter(({ path }) => !fence.some((pattern) => pathMatches(path, pattern))).map(({ path }) => path)
  if (outside.length) {
    throw new Refusal(`reactivated lane changes paths outside its effective fence since the plan base: ${outside.slice(0, 10).join(', ')}` +
      `${outside.length > 10 ? `, and ${outside.length - 10} more` : ''}`)
  }
  return changes.filter(({ status, mode }) => status === 'A' && mode !== '160000')
}

// The fence scan reads the recorded base. A lane at the base is scanned in its
// own checkout, as before. A lane ahead of it (a reactivated lane) must change
// only fenced paths (aheadLaneAdditions), and is scanned from a scratch
// repository (its own index, objects borrowed through alternates) holding the
// base tree plus the paths the lane added since the base. Its deletions and
// modifications are not scanned and cannot change the verdict. Either way the
// scanner runs from an empty scratch directory with the source named by
// GIT_DIR/GIT_WORK_TREE and every other repository-local Git variable cleared,
// and with Python's isolated-mode environment (no PYTHON* variables, no user
// site, no cwd on sys.path), so no module in any checkout is importable.
function scanRecordedBase(prepared, entryHead, scanPlan, lane) {
  const scratch = mkdtempSync(join(tmpdir(), 'provision-base-'))
  try {
    let source = prepared.worktree
    let selection = { GIT_DIR: scratchGit(['rev-parse', '--absolute-git-dir'], source).trim(), GIT_WORK_TREE: source }
    if (entryHead !== prepared.base) {
      source = join(scratch, 'base')
      mkdirSync(source)
      const objects = scratchGit(['rev-parse', '--path-format=absolute', '--git-path', 'objects'], prepared.clone).trim()
      scratchGit(['init', '-q', source], scratch)
      selection = { GIT_DIR: join(source, '.git'), GIT_WORK_TREE: source, GIT_INDEX_FILE: join(source, '.git', 'index') }
      writeFileSync(join(source, '.git', 'objects', 'info', 'alternates'), `${objects}\n`)
      const added = aheadLaneAdditions(source, selection, prepared.base, entryHead, lane)
      scratchGit(['read-tree', prepared.base], source, selection)
      for (const { mode, object, path } of added) {
        scratchGit(['update-index', '--add', '--cacheinfo', `${mode},${object},${path}`], source, selection)
      }
      scratchGit(['checkout-index', '-a', '-f'], source, selection)
    }
    const empty = join(scratch, 'cwd')
    mkdirSync(empty)
    const env = Object.fromEntries(Object.entries(isolatedGitEnv(selection)).filter(([key]) => !key.startsWith('PYTHON')))
    Object.assign(env, { PYTHONSAFEPATH: '1', PYTHONNOUSERSITE: '1' })
    execFileSync('bash', [join(ASSETS, 'validator-dependency-scan.sh'), '--check-plan', scanPlan, '--lane', lane.lane],
      { cwd: empty, env, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
  } finally {
    rmSync(scratch, { recursive: true, force: true })
  }
}

function preparedWorktree(facts, lane, plan, common, args, entryRule = {}) {
  validateFacts(facts)
  const targetRepo = itemRepository(plan, lane)
  const foreign = targetRepo !== undefined && targetRepo !== plan.repo
  const conductor = dirname(common)
  if (plan.repo !== undefined && originRepository() !== plan.repo) throw new Refusal('plan repo differs from conductor origin')
  const clone = foreign ? targetClone(targetRepo, args['repo-root'], conductor) : process.cwd()
  const worktreePath = resolve(facts.worktree_path)
  const createWorktree = foreign && !existsSync(worktreePath)
  if (createWorktree && worktreePath !== join(realpathSync(clone), '.worktrees', lane.lane)) {
    throw new Refusal(`new worktree for ${targetRepo} must be ${join(realpathSync(clone), '.worktrees', lane.lane)}`)
  }
  const targetCommon = git(['rev-parse', '--path-format=absolute', '--git-common-dir'], clone)
  const directory = statSync(targetCommon, { bigint: true })
  const cloneId = `${directory.dev}:${directory.ino}`
  const base = foreign ? plan.repository_bases?.find((entry) => repository(entry.repo) === targetRepo)?.base_sha : plan.base_sha
  if (!base) throw new Refusal(`foreign lane ${targetRepo} needs a recorded base_sha`)
  const worktree = createWorktree ? worktreePath : realpathSync(worktreePath)
  if (createWorktree) return { worktree, clone, cloneId, createWorktree, base, entryHead: base }
  entryRule.pin?.(git(['rev-parse', '--absolute-git-dir'], worktree))
  if (git(['rev-parse', '--show-toplevel'], worktree) !== worktree ||
      git(['rev-parse', '--path-format=absolute', '--git-common-dir'], worktree) !== targetCommon ||
      git(['branch', '--show-current'], worktree) !== lane.branch) {
    throw new Refusal('facts.worktree_path must be the prepared lane branch at the validated plan base in this clone')
  }
  return { worktree, clone, cloneId, createWorktree, base, entryHead: laneEntryHead(worktree, base, entryRule) }
}

// Resolve by verified origin identity, never by a directory's spelling. An
// explicit mapping is authoritative: a wrong/missing mapped clone is refused.
function targetClone(repo, mappings, conductor) {
  const mapped = new Map()
  for (const value of mappings ?? []) {
    const split = value.indexOf('=')
    if (split < 1 || !value.slice(split + 1)) throw new UsageError('--repo-root requires owner/repo=/path')
    const key = repository(value.slice(0, split))
    if (mapped.has(key)) throw new UsageError(`duplicate --repo-root for ${key}`)
    mapped.set(key, resolve(value.slice(split + 1)))
  }
  const matches = (path) => {
    try { return git(['rev-parse', '--show-toplevel'], path) === realpathSync(path) && originRepository(path) === repo }
    catch { return false }
  }
  if (mapped.has(repo)) {
    const path = mapped.get(repo)
    if (!matches(path)) throw new Refusal(`no matching clone for ${repo}: --repo-root origin does not match`)
    return realpathSync(path)
  }
  const parent = dirname(conductor)
  const candidates = [conductor, ...readdirSync(parent, { withFileTypes: true }).filter((entry) => entry.isDirectory()).map((entry) => join(parent, entry.name))]
  const found = [...new Set(candidates.filter(matches).map((path) => realpathSync(path)))]
  if (found.length !== 1) throw new Refusal(`expected one clone for ${repo}, found ${found.length}; supply --repo-root ${repo}=/path`)
  return found[0]
}

// `task worktree:new --base origin/main` can leave the lane branch tracking the
// default branch, which makes a bare `git push` look like a push to it. A lane
// branch never keeps the default branch as its upstream; an upstream on any
// other ref (its own branch) is left alone.
function clearDefaultBranchUpstream(worktree, branch, defaultBranch) {
  const merge = () => {
    try {
      return execFileSync('git', ['config', '--get', `branch.${branch}.merge`], { cwd: worktree, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
    } catch (error) {
      if (error.status === 1) return ''
      throw new Refusal('could not read the lane branch upstream')
    }
  }
  if (merge() !== `refs/heads/${defaultBranch}`) return
  git(['branch', '--unset-upstream', branch], worktree)
  if (merge() === `refs/heads/${defaultBranch}`) throw new Refusal(`lane branch ${branch} still tracks the default branch ${defaultBranch}`)
}

const PREPARED_NOTICE = 'Foreign worktree preparation: task worktree:new prepared dependencies and verified hooks at the recorded base.'
const UNPREPARED_NOTICE = 'Foreign worktree preparation: dependencies and hooks were NOT prepared (no preparation task ran in this attempt). Before implementation, run the repository-documented dependency install and hook verification commands. In a Taskfile/lefthook repository these are `task install`, `lefthook install`, and `lefthook run pre-commit` from the lane worktree; if those tools are absent, read `AGENTS.md`, `CONTRIBUTING.md` and `README.md` for the native commands and report a blocker rather than assuming preparation.'

function worktreeSetup(clone, existing = false) {
  if (existing) return { task: false, notice: UNPREPARED_NOTICE }
  const hasTaskfile = readdirSync(clone).some((name) => /^(?:Taskfile|taskfile)(?:\.dist)?\.ya?ml$/.test(name))
  let task = false
  if (hasTaskfile) {
    try {
      const listing = execFileSync('task', ['--list-all', '--json'], { cwd: clone, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
      task = JSON.parse(listing).tasks.some((entry) => entry.name === 'worktree:new')
    } catch {
      throw new Refusal('could not list target repository tasks; cannot determine worktree preparation')
    }
  }
  return { task, notice: task ? PREPARED_NOTICE : UNPREPARED_NOTICE }
}

// Git's per-worktree metadata survives a scan/digest refusal without adding
// untracked content. A marker attests only this exact worktree/branch/base.
function taskPreparation(prepared, lane, record = false) {
  const file = git(['rev-parse', '--path-format=absolute', '--git-path', 'dev-flow-preparation.json'], prepared.worktree)
  const expected = { task: 'worktree:new', worktree: realpathSync(prepared.worktree), branch: lane.branch, base_sha: prepared.base }
  if (record) {
    writeFileSync(file, `${JSON.stringify(expected)}\n`, { flag: 'wx' })
    return true
  }
  if (!existsSync(file)) return false
  const marker = readJson(file, 'worktree preparation marker')
  return Object.entries(expected).every(([key, value]) => marker?.[key] === value)
}

// One pair per checkout, independent of branch, run and hostname. The gate
// root is already shared (often sticky 1777). Lock that directory itself and
// publish directly in it so the first writer never owns a shared subdirectory.
// Only create the private default. Never chmod an operator-supplied path.
const LANE_SLOTS = 120
function laneEnvironment(slot) {
  const start = 20000 + slot * 100
  return { DEVFLOW_PORT_START: String(start), DEVFLOW_PORT_END: String(start + 99), DEVFLOW_SANDBOX: `devflow-${start}` }
}

// The same flock(2) contract as worktree:rm. Stock macOS has the syscall
// through Perl but no flock(1). The supervised command inherits both readers.
// Slot locks are always taken under the pool lock and must never wait.
function acquireLock(path, shared, slot = false) {
  const flags = slot ? constants.O_NOFOLLOW | constants.O_NONBLOCK : constants.O_DIRECTORY
  const fd = openSync(path, constants.O_RDONLY | flags)
  try {
    const wait = slot ? ['-n'] : ['-w', '15']
    let lock = spawnSync('flock', [shared ? '-s' : '-x', ...wait, '3'], { stdio: ['ignore', 'ignore', 'ignore', fd] })
    if (lock.error?.code === 'ENOENT') {
      lock = spawnSync('perl', ['-MFcntl=:flock', '-e',
        'alarm 15; flock(STDIN, ($ARGV[0] ? LOCK_SH : LOCK_EX) | ($ARGV[1] ? LOCK_NB : 0)) or exit 1',
        shared ? '1' : '0', slot ? '1' : '0'],
        { stdio: [fd, 'ignore', 'ignore'] })
    }
    if (slot && !shared && lock.status === 1) {
      closeSync(fd)
      return
    }
    if (lock.status !== 0) throw new Refusal(`cannot lock lane ${slot ? 'slot' : 'directory'} ${path}: ${lock.error?.message ?? 'busy or unsupported flock'}`)
    const held = fstatSync(fd, { bigint: true })
    const current = lstatSync(path, { bigint: true })
    if ((slot && !held.isFile()) || held.dev !== current.dev || held.ino !== current.ino) {
      throw new Refusal('lane lock target changed during lock acquisition')
    }
    return { fd, held }
  } catch (error) {
    closeSync(fd)
    throw error
  }
}

function withLock({ fd, held }, action) {
  const release = () => closeSync(fd)
  let result
  try { result = action(held) } catch (error) {
    release()
    throw error
  }
  if (result instanceof Promise) return result.finally(release)
  if (result instanceof ChildProcess) result.once('close', release)
  else release()
  return result
}

// Renaming or unlinking a slot would detach its readers from the pool.
// Require exclusive ownership of the existing inode for either change.
function changeSlot(record, change) {
  const lock = acquireLock(record, false, true)
  if (!lock) return false
  return withLock(lock, () => { change(); return true })
}

function withPool(action) {
  let named
  try { named = namedGateDirectory() } catch (error) { throw new Refusal(error.message) }
  const gates = named ?? userGates()
  if (!isAbsolute(gates)) throw new Refusal('DEVFLOW_GATE_DIR must be absolute for lane leases')
  if (named === undefined) mkdirSync(gates, { recursive: true, mode: 0o700 })
  if (!statSync(gates, { throwIfNoEntry: false })?.isDirectory()) throw new Refusal('lane gate directory is unavailable')
  accessSync(gates, constants.R_OK | constants.W_OK | constants.X_OK)
  const pool = realpathSync(gates)
  return withLock(acquireLock(pool, false), () => action(pool))
}

function publishJson(file, data, mode, replace = false) {
  const temporary = `${file}.${randomUUID()}`
  const fd = openSync(temporary, 'wx', 0o600)
  try {
    writeFileSync(fd, JSON.stringify(data) + '\n')
    fchmodSync(fd, mode) // the creator's umask must not make a slot unreadable
    if (replace) renameSync(temporary, file)
    else linkSync(temporary, file)
  } finally {
    closeSync(fd)
    rmSync(temporary, { force: true })
  }
}

// A path's absence proves nothing outside its original mount namespace.
// If that proof is unavailable only an explicit teardown can retire a lease.
function mountView() {
  try {
    if (process.platform === 'darwin') {
      return execFileSync('/usr/sbin/sysctl', ['-n', 'kern.bootsessionuuid'], { encoding: 'utf8' }).trim()
    }
    return readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim() + ':' + readlinkSync('/proc/self/ns/mnt')
  } catch { return null }
}

const entry = path => lstatSync(path, { throwIfNoEntry: false })
function linkedRoot(admin) {
  const backlink = join(admin, 'gitdir')
  if (!entry(backlink)?.isFile()) return
  const link = resolve(admin, readFileSync(backlink, 'utf8').replace(/\r?\n$/, ''))
  if (basename(link) === '.git') return dirname(link)
}

function gone(owner, identity) {
  if (!identity.namespace || owner.namespace !== identity.namespace) return false
  const main = owner.admin === owner.common
  if (!main && owner.admin !== join(owner.common, 'worktrees', basename(owner.admin))) return false
  if (!entry(owner.admin)) return !entry(owner.worktree)
  if (entry(join(owner.admin, 'locked'))) return false
  const file = leaseFile(owner.common, owner.admin)
  if (superseded(file, owner.admin, ownedRecord(file), owner)) return true
  if (main) return false
  const root = linkedRoot(owner.admin)
  return root !== undefined && !entry(root)
}

// Keep private evidence OUTSIDE worktrees/<id> so stale admin records
// remain cleanable. The main checkout contains its own private UUID. For
// linked trees, pin Git's commondir file with a hard link. Reusing an admin
// name creates a different file, even if metadata or inode numbers repeat.
// Reattachment compares the two files in the current mount.
function leaseFile(common, admin) {
  const key = admin === common ? 'main' : 'linked-' + basename(admin)
  return join(common, `dev-flow-lease-${key}.json`)
}

// Direct acquisition and a scan of the original pool need the same positive
// proof of replacement. A different pool or missing slot proves nothing.
function superseded(file, admin, saved, slot) {
  const owner = slot ?? saved
  const common = lstatSync(dirname(file), { bigint: true })
  if (!common.isDirectory() || owner.marker !== basename(file) || !/^\d+$/.test(owner.commonInode)) return false
  const replaced = String(common.ino) !== owner.commonInode || (common.birthtimeNs > 0n &&
    /^[1-9]\d*$/.test(owner.commonBirth) && owner.commonBirth !== String(common.birthtimeNs))
  if (!saved) return replaced && !entry(file)
  if (saved.commonInode !== String(common.ino) || saved.marker !== basename(file) ||
      !uuid(saved.id) || !uuid(saved.assignment) || !uuid(saved.pool)) return false
  const different = saved.id !== owner.id
  if (different && replaced) return true
  if (dirname(file) === admin) return false
  const anchor = lstatSync(file + '.anchor', { bigint: true, throwIfNoEntry: false })
  const current = lstatSync(join(admin, 'commondir'), { bigint: true, throwIfNoEntry: false })
  if (!anchor?.isFile() || !current?.isFile() || anchor.dev !== current.dev ||
      (anchor.ino !== current.ino && anchor.nlink !== 1n)) {
    if (!slot) throw new Refusal('cannot verify linked lane lease')
    return false
  }
  // The old marker still pins the previous file until the replacement
  // takes a lease. Afterwards only a same-namespace scan can compare the
  // original file number with the replacement's newly pinned commondir.
  if (different) return anchor.ino === current.ino && /^\d+$/.test(owner.linkInode) &&
    owner.linkInode !== String(current.ino)
  return saved.assignment === owner.assignment && anchor.ino !== current.ino &&
    (!slot?.linkInode || slot.linkInode === String(anchor.ino))
}

const uuid = value => typeof value === 'string' && /^[a-f0-9-]{36}$/.test(value)
const slotPath = (pool, slot) => join(pool, `lane-${slot}.json`)
const shellPath = path => `'${path.replace(/'/g, "'\\''")}'`
function ownedRecord(path) {
  const stat = entry(path)
  // A different uid's slot occupies the number. Never inspect its private
  // paths or try to unlink its record in the sticky directory.
  if (!stat?.isFile() || stat.uid !== process.getuid()) return undefined
  return readJson(path, 'lane lease')
}

// A slot can be gone before the private half is visited again. A persistent
// pool ID lets that checkout reconcile its own evidence without following
// any shared record's paths for deletion. Each UID owns its token even in
// a sticky multi-user pool. Only allocation creates one, under the pool lock.
function poolId(pool, create = false) {
  const file = join(pool, `.lane-pool-${process.getuid()}.json`)
  if (create && !entry(file)) publishJson(file, { id: randomUUID() }, 0o600)
  return ownedRecord(file)?.id
}

// The brief and run bind to a checkout ID. Only a matching pair of private
// and public assignment IDs authorizes the current slot in the current pool.
function binding(pool, file, saved) {
  if (!saved) return
  const common = dirname(file)
  const current = statSync(common, { bigint: true })
  if (!uuid(saved.id) || !uuid(saved.assignment) || !uuid(saved.pool) || !Number.isInteger(saved.slot) ||
      saved.slot < 0 || saved.slot >= LANE_SLOTS || saved.marker !== basename(file) ||
      saved.commonInode !== String(current.ino)) throw new Refusal('invalid private lane lease for this checkout')
  if (saved.pool !== poolId(pool)) return
  const record = slotPath(pool, saved.slot)
  const owner = ownedRecord(record)
  if (owner?.id !== saved.id || owner.assignment !== saved.assignment) return
  // A copied UUID (even with the linked anchor preserved) cannot attest a
  // second clone. Compare the persistent common directory, including after
  // linked checkout removal. A remount can change the device number.
  if (owner.marker !== saved.marker || owner.commonInode !== saved.commonInode) {
    throw new Refusal('lane lease belongs to another checkout')
  }
  if (common !== owner.common && entry(owner.common)) {
    const original = statSync(owner.common, { bigint: true })
    if (original.dev !== current.dev || original.ino !== current.ino) throw new Refusal('lane lease still belongs to another checkout')
  }
  return { record, owner, slot: saved.slot }
}

function claimSlot(pool, file, identity, { expected, lookup, recover }) {
  const saved = ownedRecord(file)
  if (!saved && entry(file)) throw new Refusal('unavailable private lane lease')
  const held = binding(pool, file, saved)
  const same = saved && !superseded(file, identity.admin, saved)
  if (recover && (held || !same || saved.id !== recover)) throw new Refusal('expected a lost lane lease with the supplied ID')
  if (held && same) {
    if (expected && held.owner.id !== expected) throw new Refusal('lane lease has changed; provision again')
    // Defer refreshing the mount view while another command holds the slot.
    if (['namespace', 'admin', 'worktree', 'common'].some(key => held.owner[key] !== identity[key])) {
      changeSlot(held.record, () => publishJson(held.record, { ...identity, id: saved.id, assignment: saved.assignment }, 0o644, true))
    }
    return { id: held.owner.id, slot: held.slot }
  }
  if (expected) throw new Refusal('lane lease missing or reassigned; provision again')
  if (lookup) return
  if (same && !recover) {
    throw new Refusal(`lane lease lost or pool mismatch; restore the original grant or, only after confirming its loss, recover WORKTREE ${saved.id}`)
  }
  if (held) releaseSlot(pool, file, saved.id) // a replacement under the same admin name
  const occupied = new Set()
  for (const name of readdirSync(pool)) {
    const match = /^lane-(\d+)\.json$/.exec(name)
    if (!match) continue
    const record = join(pool, name)
    const owner = ownedRecord(record)
    if (owner && gone(owner, identity) && changeSlot(record, () => unlinkSync(record))) continue
    occupied.add(Number(match[1]))
  }
  let slot = 0
  while (occupied.has(slot)) slot++
  if (slot >= LANE_SLOTS) throw new Refusal('no free lane port ranges')
  const id = recover ?? randomUUID()
  const assignment = randomUUID()
  const poolKey = poolId(pool, true)
  if (!uuid(poolKey)) throw new Refusal('cannot establish lane pool identity')
  const record = slotPath(pool, slot)
  // Publish the private half first. A crash before the slot exists cannot
  // authorize a command and leaves no stranded reservation.
  if (!recover && dirname(file) !== identity.admin) {
    // A proven replacement may still have its predecessor's private ID
    // when the old pool was lost. Retire it before touching its anchor.
    // An interruption now leaves either the old pair or no usable ID.
    if (saved && !held) unlinkSync(file)
    rmSync(file + '.anchor', { force: true })
    linkSync(join(identity.admin, 'commondir'), file + '.anchor')
  }
  publishJson(file, { id, assignment, marker: identity.marker, commonInode: identity.commonInode,
    pool: poolKey, slot, environment: laneEnvironment(slot) }, 0o600, true)
  try {
    publishJson(record, { ...identity, id, assignment }, 0o644)
  } catch (error) {
    if (recover) publishJson(file, saved, 0o600, true)
    else {
      unlinkSync(file)
      rmSync(file + '.anchor', { force: true })
    }
    throw error
  }
  return { id, slot, fresh: true }
}

function releaseSlot(pool, file, id) {
  const saved = ownedRecord(file)
  if (!saved || saved.id !== id) return
  if (!saved.pool || saved.pool !== poolId(pool)) throw new Refusal('lane lease pool mismatch; retry release in the original gate directory')
  const held = binding(pool, file, saved)
  if (held && !changeSlot(held.record, () => unlinkSync(held.record))) throw new Refusal('lane slot is still in use')
  unlinkSync(file)
  rmSync(file + '.anchor', { force: true })
}

function releaseRemoved(path) {
  const common = realpathSync(scratchGit(['rev-parse', '--path-format=absolute', '--git-common-dir'], process.cwd()).trim())
  const admin = join(common, 'worktrees', basename(path))
  if (realpathSync(dirname(dirname(resolve(path)))) !== common || basename(dirname(path)) !== 'worktrees' || entry(admin)) {
    throw new Refusal('cannot release a live or unrelated checkout')
  }
  const file = leaseFile(common, admin)
  const saved = ownedRecord(file)
  if (saved) withPool(pool => {
    if (!entry(admin)) releaseSlot(pool, file, saved.id)
  })
}

function withLaneLease(worktree, action, options = {}) {
  const revParse = (...args) => scratchGit(['rev-parse', ...args], worktree).trim()
  const admin = realpathSync(revParse('--absolute-git-dir'))
  const checkout = acquireLock(admin, options.lookup || options.command)
  return withLock(checkout, locked => {
    if (revParse('--show-toplevel') !== worktree ||
        realpathSync(revParse('--absolute-git-dir')) !== admin) throw new Refusal('expected lane worktree root')
    const common = realpathSync(revParse('--path-format=absolute', '--git-common-dir'))
    if (admin !== common) {
      const root = linkedRoot(admin)
      if (admin !== join(common, 'worktrees', basename(admin)) || !root ||
          realpathSync(root) !== worktree || !entry(join(worktree, '.git'))?.isFile()) {
        throw new Refusal('linked lane checkout disagrees with its Git registration')
      }
    }
    const file = leaseFile(common, admin)
    const directory = statSync(common, { bigint: true })
    options.verify?.(`${directory.dev}:${directory.ino}`, locked)
    const identity = { admin, worktree, common, marker: basename(file),
      linkInode: admin === common ? undefined : String(lstatSync(join(admin, 'commondir'), { bigint: true }).ino),
      commonInode: String(directory.ino), commonBirth: String(directory.birthtimeNs), namespace: mountView() }
    const grant = withPool(pool => {
      const claimed = claimSlot(pool, file, identity, options)
      if (options.command) claimed.reader = acquireLock(slotPath(pool, claimed.slot), true, true)
      return claimed
    })
    if (!grant) return
    const { id, slot, fresh } = grant
    try {
      const launcher = `node ${shellPath(join(ASSETS, 'provision-lane.mjs'))} run ${id} --`
      const lease = { lease_file: file, launcher, environment: laneEnvironment(slot) }
      if (!grant.reader) return action(lease, id)
      // Duplicate these open descriptions into the supervised child at
      // spawn. Either process can then outlive the other without a lock gap.
      return withLock(grant.reader, () => action({ ...lease, lockFds: [checkout.fd, grant.reader.fd] }, id))
    } catch (error) {
      // The durable run requires this checkout even if activation failed.
      if (fresh && (!options.binding || !entry(options.binding))) withPool(pool => releaseSlot(pool, file, id))
      throw error
    }
  })
}

// Keep the checkout pinned against teardown and the allocation pinned
// against reclamation even if the checkout disappears from its old path.
export function withVerifiedLaneLease(cwd, id, action) {
  if (!uuid(id)) throw new Refusal('invalid lane lease ID')
  const worktree = realpathSync(scratchGit(['rev-parse', '--show-toplevel'], cwd).trim())
  checkGitSelectors(cwd)
  return withLaneLease(worktree, action, { expected: id, command: true })
}

function provision(args) {
  // Keep the selected directory open through the scan. Even a replacement
  // with identical paths, branch and HEAD cannot reuse the pinned inode.
  let fd
  const pin = admin => { fd = openSync(admin, constants.O_RDONLY | constants.O_DIRECTORY) }
  const verifyAdmin = locked => {
    const selected = fstatSync(fd, { bigint: true })
    if (selected.dev !== locked.dev || selected.ino !== locked.ino) {
      throw new Refusal('prepared checkout changed during the fence scan; retry')
    }
  }
  try {
    return provisionLane(args, pin, verifyAdmin)
  } finally {
    if (fd !== undefined) closeSync(fd)
  }
}

function provisionLane(args, pin, verifyAdmin) {
  const slate = requireId('slate', args.slate)
  requireId('session', args.session)
  requireId('lane', args.lane)
  requireId('nonce', args.nonce)
  if (!args.facts) throw new UsageError('--facts is required')
  if (args.model !== undefined && !args.model.trim()) throw new UsageError('--model must be nonempty')
  const at = resolveAt(args.at)
  const facts = readJson(args.facts, 'lane facts')
  validateFacts(facts)
  checkGitSelectors(process.cwd())
  if (existsSync(facts.worktree_path)) checkGitSelectors(facts.worktree_path)
  // Provisioning is a CLI entrypoint. Its Git calls, writers and preparation
  // subprocesses must all discover the same repositories as the lock does.
  for (const key of repositoryVariables()) delete process.env[key]
  monitor(['check-assets'])
  const { common, root } = stateRoot()
  const planFile = join(root, 'slates', slate, 'plan.json')
  if (!existsSync(planFile)) throw new Refusal(`no plan for slate ${slate}`)
  const factsModel = facts.codex_model_id !== 'n/a' ? facts.codex_model_id : undefined
  if (factsModel && args.model && factsModel !== args.model) {
    throw new Refusal(`facts.codex_model_id (${factsModel}) disagrees with --model (${args.model})`)
  }
  const provisionedModel = factsModel ?? args.model
  let conductorRef
  try { conductorRef = git(['symbolic-ref', 'refs/remotes/origin/HEAD']) }
  catch { throw new Refusal('dispatch-preflight: registry-snapshot-unavailable') }
  const refusal = dispatchPreflight({ repo: process.cwd(), defaultRef: conductorRef, harness: facts.harness, role: 'implementer', effort: facts.effort })
  if (refusal) throw new Refusal(`dispatch-preflight: ${refusal}`)
  // Scan one validated immutable copy before taking the plan mutex.
  const scanDir = mkdtempSync(join(tmpdir(), 'provision-scan-'))
  let scanDigest, preparation, scannedHead, scannedPredecessor, scannedLease, scannedClone
  try {
    const scanPlan = join(scanDir, 'plan.json')
    writeFileSync(scanPlan, readFileSync(planFile))
    validateFile('plan', scanPlan, 'fence scan plan snapshot')
    const document = readJson(scanPlan, 'fence scan plan snapshot')
    if (document.slate_id !== slate) throw new Refusal('fence scan plan snapshot names another slate')
    const revision = document.revisions.at(-1)
    scanDigest = revision.digest
    const lane = revision.plan.lanes.find((entry) => entry.lane === args.lane)
    if (!lane) throw new Refusal(`unknown lane ${args.lane} in the last validated plan revision`)
    if (revision.plan.repo !== undefined) revision.plan.repo = repository(revision.plan.repo)
    scannedPredecessor = reactivationPredecessor(document, revision.plan, lane, root, slate)
    scannedLease = predecessorLease(scannedPredecessor, lane.branch)
    const reactivated = Boolean(scannedPredecessor)
    const prepared = preparedWorktree(facts, lane, revision.plan, common, args, { allowAhead: reactivated, pin })
    scannedClone = prepared.cloneId
    scannedHead = prepared.entryHead
    if (reactivated && prepared.createWorktree) throw new Refusal('reactivated lane must resume in its existing worktree')
    if (prepared.createWorktree) {
      // Validate foreign creation authority before preparing its recorded base.
      const grafts = git(['rev-parse', '--path-format=absolute', '--git-path', 'info/grafts'], prepared.clone)
      if (existsSync(grafts)) throw new Refusal('grafted history cannot prove the plan base')
      const defaultRef = git(['symbolic-ref', 'refs/remotes/origin/HEAD'], prepared.clone)
      if (!defaultRef.startsWith('refs/remotes/origin/') ||
          lane.branch === defaultRef.slice('refs/remotes/origin/'.length) ||
          git(['rev-parse', `${defaultRef}^{commit}`], prepared.clone) !== prepared.base) {
        throw new Refusal('target tracking head differs from the plan base, or lane names the default branch; recompute the plan first')
      }
      checkSlateLock({ root, slate, session: args.session, ownerToken: args['owner-token'] })
      assertDispatchCapacity(root, revision.plan, lane, slate)
      preparation = worktreeSetup(prepared.clone)
      const parent = dirname(prepared.worktree)
      mkdirSync(parent, { recursive: true })
      if (realpathSync(parent) !== parent) throw new Refusal('target worktree parent must not be a symlink')
      if (preparation.task) {
        try {
          execFileSync('task', ['worktree:new', '--', lane.lane, '--branch', lane.branch, '--base', prepared.base],
            { cwd: prepared.clone, stdio: ['ignore', 'pipe', 'pipe'] })
        } catch {
          throw new Refusal('target task worktree:new failed; inspect its worktree before retrying')
        }
      } else git(['worktree', 'add', '-b', lane.branch, prepared.worktree, prepared.base], prepared.clone)
      scannedHead = preparedWorktree(facts, lane, revision.plan, common, args, { pin }).entryHead
      if (preparation.task) taskPreparation(prepared, lane, true)
    }
    // Scan the recorded base (scanRecordedBase). A refused scan retains the
    // lane worktree for inspection/retry without publishing any run state.
    try {
      scanRecordedBase(prepared, scannedHead, scanPlan, lane)
    } catch (error) {
      if (error instanceof Refusal) throw error
      throw new Refusal(`fence completeness scan refused: ${[error.stdout, error.stderr].filter(Boolean).join('\n').trim() || String(error.message)}; prepared worktree retained, inspect before retrying`)
    }
  } finally {
    rmSync(scanDir, { recursive: true, force: true })
  }
  // Also serializes a concurrent plan-revise; no candidate is dispatched from
  // a plan snapshot superseded while its brief was being built.
  return withMutex(planFile, () => {
    const plan = currentPlan(root, slate)
    if (plan.repo !== undefined) plan.repo = repository(plan.repo)
    const document = readJson(planFile, 'plan')
    if (document.revisions.at(-1).digest !== scanDigest) {
      throw new Refusal('plan revised during the fence scan; retry')
    }
    const lane = plan.lanes.find((entry) => entry.lane === args.lane)
    if (!lane) throw new Refusal(`unknown lane ${args.lane} in the last validated plan revision`)
    requireId('run-id', lane.run_id)
    const runDir = join(root, 'runs', lane.run_id)
    const runFile = join(runDir, 'run.json')
    const binding = join(runDir, 'lane-lease.json')
    const generation = 1
    const owner = assertRunOwner(root, slate, lane.run_id)
    // Only an interrupted activation can resume. Never allocate a checkout
    // for it, repeat a dispatch, or adopt another run's existing files.
    let retry
    if (entry(runFile)) {
      retry = ownedRecord(binding)
      if (owner !== slate || retry?.run_id !== lane.run_id || retry.generation !== generation ||
          !uuid(retry.id) || !retry.activation || entry(join(runDir, 'monitor.json'))) {
        throw new Refusal(`${runFile} already exists`)
      }
    } else if (existsSync(runDir) && readdirSync(runDir).length) {
      throw new Refusal(`${runDir} already contains state; inspect before provisioning`)
    }
    assertDisjointFences(plan, lane)
    const policy = lanePolicyProjection(plan, lane, args.policy)
    // The plan digest is unchanged since the scan, so this is the same
    // reactivation verdict; HEAD must still be the one verified there.
    const predecessor = reactivationPredecessor(document, plan, lane, root, slate)
    if (predecessor !== scannedPredecessor) throw new Refusal('reactivation verdict changed during the fence scan; retry')
    const reactivated = Boolean(predecessor)
    if (retry && scannedLease && retry.id !== scannedLease) {
      throw new Refusal('activation retry differs from the predecessor lane lease')
    }
    const prepared = preparedWorktree(facts, lane, plan, common, args, { allowAhead: reactivated, expectedHead: scannedHead })
    const { worktree, clone, createWorktree, base, entryHead } = prepared
    facts.worktree_path = worktree
    const grafts = git(['rev-parse', '--path-format=absolute', '--git-path', 'info/grafts'], clone)
    if (existsSync(grafts)) throw new Refusal('grafted history cannot prove the plan base')
    const defaultRef = git(['symbolic-ref', 'refs/remotes/origin/HEAD'], clone)
    const defaultBranch = defaultRef.replace(/^refs\/remotes\/origin\//, '')
    if (!defaultRef.startsWith('refs/remotes/origin/') || lane.branch === defaultBranch ||
        git(['rev-parse', `${defaultRef}^{commit}`], clone) !== base) {
      throw new Refusal('target tracking head differs from the plan base, or lane names the default branch; recompute the plan first')
    }
    const revision = git(['log', '-1', '--format=%H', plan.base_sha, '--', ':(top)agent-registry.json'])
    if (!/^[0-9a-f]{40}$/.test(revision)) throw new Refusal('plan base has no governing registry revision')
    const active = monitor(['active-path', '--branch', lane.branch])
    const activationOutput = monitor(['check-activation', '--branch', lane.branch, '--run-id', lane.run_id])
    let activationPredecessor
    try {
      activationPredecessor = JSON.parse(activationOutput)
    } catch {
      throw new Refusal('activation preflight returned an invalid predecessor snapshot')
    }
    const absent = activationPredecessor?.run_id === null && activationPredecessor.generation === 0 && !entry(active)
    const committed = retry && activationPredecessor?.run_id === lane.run_id && activationPredecessor.generation === generation
    if (!absent && !committed) {
      throw new Refusal(`branch ${lane.branch} already has an active pointer; inspect terminal pointers with run-record.mjs prune --dry-run before provisioning`)
    }
    const directory = monitor(['orchestrator-dir', '--slate-id', slate, '--run-id', lane.run_id, '--nonce', args.nonce])
    if (existsSync(directory)) throw new Refusal('orchestrator attempt directory already exists')
    const foreign = itemRepository(plan, lane) !== undefined && itemRepository(plan, lane) !== plan.repo
    const setup = foreign ? preparation ?? (taskPreparation(prepared, lane)
      ? { task: true, notice: PREPARED_NOTICE } : worktreeSetup(clone, true)) : undefined
    if (setup) facts.verified_facts_and_rulings += `\n\n${setup.notice}`
    // entry_head_sha marks a reactivated lane; a fresh lane enters at base_sha.
    const started = retry ? readJson(runFile, 'lane run').started_at : at
    if (retry && args.at && at !== started) throw new Refusal('activation retry differs from the original start')
    const { values, envelope } = buildBriefValues({ plan, lane, facts, nonce: args.nonce, at: started, generation, active, runDir, defaultBranch,
      entryHead: reactivated ? entryHead : undefined })
    function requireTime() {
      if (!(Date.now() < Date.parse(envelope.deadline))) throw new Refusal('lane deadline reached or unavailable')
    }
    if (!existsSync(join(root, 'locks', `${slate}.json`))) throw new Refusal('slate must already be reserved with lock acquire')
    checkSlateLock({ root, slate, session: args.session, ownerToken: args['owner-token'] })
    if (createWorktree) throw new Refusal('prepared worktree disappeared during the scan; retry')
    // The path can be removed and reused between the scan and flock.
    // Validate the checkout we actually locked before touching the pool.
    function verify(lockedClone, locked) {
      verifyAdmin(locked)
      if (predecessorLease(predecessor, lane.branch) !== scannedLease) {
        throw new Refusal('predecessor lane lease changed during the fence scan; retry')
      }
      const current = preparedWorktree(facts, lane, plan, common, args, { allowAhead: reactivated, expectedHead: scannedHead })
      if (current.createWorktree || current.worktree !== worktree || current.cloneId !== scannedClone || lockedClone !== scannedClone) {
        throw new Refusal('prepared checkout changed during the fence scan; retry')
      }
      if (foreign && taskPreparation(current, lane) !== setup.task) {
        throw new Refusal('foreign worktree preparation changed during the fence scan; retry')
      }
    }
    return withLaneLease(worktree, (lease, id) => {
      // A saved brief is a launcher, never a permanent grant of a slot.
      values['verified-facts-and-rulings'] += [
        '', '', 'From the lane worktree, prefix each targeted test and gate with this launcher.',
        'The run owner invokes push-fix-round.sh directly. It verifies the lease at startup.',
        'The printed full gate already includes the prefix. If the launcher refuses, stop and report the stale lease.',
        '', '```sh', lease.launcher + ' COMMAND [ARGS...]', '```',
      ].join('\n')
      if (values['full-gate-command'].startsWith('node ')) {
        values['full-gate-command'] = lease.launcher + ' ' + values['full-gate-command']
      }
      const brief = renderBrief(join(ASSETS, 'lane-brief.md'), resolve(ASSETS, '..', 'SKILL.md'), values)
      // Validate the brief before publishing any run state.
      const temporary = mkdtempSync(join(tmpdir(), 'provision-lane-'))
      try {
        const candidate = join(temporary, 'brief.md')
        writeFileSync(candidate, brief)
        validateFile('brief', candidate, 'rendered lane brief')
      } finally {
        rmSync(temporary, { recursive: true, force: true })
      }
      assertDispatchCapacity(root, plan, lane, slate)
      if (!retry) {
        requireTime()
        clearDefaultBranchUpstream(worktree, lane.branch, defaultBranch)
        laneInit({ slate, session: args.session, 'owner-token': args['owner-token'], lane: lane.lane, policy: args.policy, at })
      }
      // The kickoff and dispatch are immutable across a slate lock transfer.
      // Authorize the current holder independently of those inputs.
      const activation = createHash('sha256').update(JSON.stringify([scanDigest, brief, provisionedModel,
        policy, readJson(join(runDir, 'policy.json'), 'run policy'), readJson(runFile, 'lane run')])).digest('hex')
      if (retry) {
        if (retry.activation !== activation) throw new Refusal('activation retry differs from the original dispatch')
        checkSlateLock({ root, slate, session: args.session, ownerToken: args['owner-token'] })
        requireTime()
        clearDefaultBranchUpstream(worktree, lane.branch, defaultBranch)
      } else publishJson(binding, { run_id: lane.run_id, generation, id, activation }, 0o600)
      requireTime()
      const activated = monitor(['activate', '--active-state', active, '--run-id', lane.run_id, '--branch', lane.branch,
        '--expected-predecessor', 'absent', '--expected-generation', '0',
        '--registry-revision', revision, '--writer', 'feature-owner'])
      if (activated !== String(generation)) throw new Refusal('activation generation differs from the validated brief')
      if (foreign) {
        const bindingPath = join(runDir, 'branch.json')
        const binding = readJson(bindingPath, 'run branch binding')
        const candidate = `${bindingPath}.candidate`
        writeFileSync(candidate, `${JSON.stringify({ ...binding, repo: itemRepository(plan, lane), repo_root: realpathSync(clone) }, null, 2)}\n`, { flag: 'wx' })
        renameSync(candidate, bindingPath)
      }
      const state = monitor(['state-path', '--run-id', lane.run_id])
      const tupleFlags = provisionedModel !== undefined
        ? ['--harness', facts.harness, '--model', provisionedModel, '--effort', facts.effort, '--role', 'implementer', '--stage', 'implement']
        : []
      requireTime()
      monitor(['reserve-agent-run', '--state', state, '--event', `dispatch-${lane.lane}-${args.nonce}`,
        '--deadline', envelope.deadline,
        '--max-agent-runs', String(envelope.breadth.max_agent_runs), '--writer', 'feature-owner',
        '--active-state', active, '--run-id', lane.run_id, '--branch', lane.branch, '--generation', String(generation),
        ...tupleFlags])
      requireTime()
      // orchestrator-dir is deliberately the sole resolver of this layout.
      // mkdir is performed only after the complete brief passed validation.
      mkdirSync(directory, { recursive: true })
      const briefPath = join(directory, 'lane-brief.md')
      writeFileSync(briefPath, brief, { flag: 'wx' })
      validateFile('brief', briefPath, 'published lane brief')
      return JSON.stringify({ run_id: lane.run_id, branch: lane.branch, generation,
        active_state_path: active, record_directory: runDir, brief_path: briefPath, report_path: envelope.report_path, ...lease })
    }, { binding, verify, expected: scannedLease ?? retry?.id })
  })
}

// Standalone commands explicitly mark the runner, which may have any
// session alias. Briefs name gate-runner.mjs directly. Leave other Node
// tools with a "run" subcommand untouched, including their path spelling.
function checkedRunner(path, explicit) {
  let runner
  try { runner = realpathSync(path) } catch { /* Node diagnoses missing non-gate scripts */ }
  if (!explicit && basename(path) !== 'gate-runner.mjs' && basename(runner ?? '') !== 'gate-runner.mjs') return path
  if (!isAbsolute(path)) throw new Refusal('use the absolute path of the trusted session gate-runner.mjs')
  try {
    if (runner && statSync(runner).isFile() &&
        readFileSync(runner, 'utf8').split(/\r?\n/).includes('// dev-flow leased command group protocol v1')) return runner
  } catch { /* missing or unreadable runner */ }
  throw new Refusal('the trusted session gate-runner.mjs must support leased command group protocol v1')
}

// As in gate-runner, forward cancellation once to the command's process
// group and wait for its actual status. Fds 3 and 4 pin the checkout and slot.
function runCommand(argv, { environment, lockFds }) {
  const explicitGate = argv[0] === '--gate'
  if (explicitGate) argv.shift()
  if (argv[0] === 'node' && argv[2] === 'run' && argv[3] && !argv[1].startsWith('-')) {
    argv[1] = checkedRunner(argv[1], explicitGate)
  } else if (explicitGate) {
    throw new UsageError('run ID -- --gate node RUNNER run GATE [ARGS...]')
  }
  let child, interrupted
  const signals = ['SIGINT', 'SIGHUP', 'SIGTERM', 'SIGQUIT']
  const disarm = () => {
    for (const signal of signals) process.off(signal, forward)
  }
  function forward(signal) {
    interrupted ??= signal
    if (!child?.pid) return
    try { process.kill(-child.pid, signal) } catch { /* already exited */ }
  }
  for (const signal of signals) process.on(signal, forward)
  const env = { ...process.env, ...environment, DEVFLOW_LEASED_COMMAND: '1' }
  // Even selectors verified against this checkout would redirect a child's git -C.
  for (const key of ['GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_PREFIX', 'GIT_IMPLICIT_WORK_TREE',
    'GIT_INDEX_FILE', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES']) delete env[key]
  child = spawn(argv[0], argv.slice(1), { env, stdio: [0, 1, 2, ...lockFds], detached: true })
  if (interrupted) forward(interrupted)
  child.once('error', error => {
    disarm()
    console.error(error.message)
    process.exitCode = error.code === 'ENOENT' ? 127 : 126
  })
  child.once('exit', (code, signal) => {
    disarm()
    if (code === 0 && interrupted) signal = interrupted
    // A killed runner cannot stop its task. Clean up this command's group
    // synchronously before either lock is released, including on self-signal.
    try { process.kill(-child.pid, 'SIGKILL') } catch (error) {
      if (error.code !== 'ESRCH') {
        console.error(`cannot stop leased command group: ${error.message}`)
        if (code === 0) code = 1
      }
    }
    if (!signal) { process.exitCode = code; return }
    process.removeAllListeners(signal)
    process.kill(process.pid, signal)
    process.exitCode = 128 + osConstants.signals[signal]
  })
  return child
}

function main(argv) {
  if (argv.length === 1 && argv[0] === 'check-pool') return withPool(() => {})
  if ((argv.length === 2 && argv[0] === 'lease') || (argv.length === 3 && argv[0] === 'recover' && argv[2])) {
    const tree = realpathSync(scratchGit(['rev-parse', '--show-toplevel'], argv[1]).trim())
    const display = lease => lease.launcher
    if (argv[0] === 'recover') return withLaneLease(tree, display, { recover: argv[2] })
    return withLaneLease(tree, display, { lookup: true }) ?? withLaneLease(tree, display)
  }
  if (argv.length === 2 && argv[0] === 'release') return releaseRemoved(argv[1])
  if (argv[0] === 'run') {
    if (!argv[1] || argv[2] !== '--' || !argv[3]) throw new UsageError('run ID -- COMMAND [ARGS...]')
    withVerifiedLaneLease(process.cwd(), argv[1], grant => runCommand(argv.slice(3), grant))
    return
  }
  const flags = new Set(['slate', 'session', 'owner-token', 'lane', 'facts', 'policy', 'nonce', 'model', 'at', 'repo-root'])
  return provision(parseFlags(argv, flags, new Set(), new Set(['repo-root'])))
}

if (realpathSync(process.argv[1] ?? '') === realpathSync(fileURLToPath(import.meta.url))) runCli(main)
