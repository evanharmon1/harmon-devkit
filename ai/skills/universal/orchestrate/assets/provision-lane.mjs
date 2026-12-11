#!/usr/bin/env node
// Compose existing writers; never acquire a new slate lock or revise a plan.
// Usage: provision-lane.mjs --slate ID --session ID --owner-token TOKEN
//                         --lane ID --facts FILE --policy FILE --nonce NONCE [--model ID] [--at UTC]
import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  originRepository, repository, itemRepository, assertDispatchCapacity, checkSlateLock,
  Refusal, UsageError, assertRunOwner, currentPlan, itemKey, laneInit, lanePolicyProjection,
  parseFlags, readJson, requireId, resolveAt, runCli, stateRoot, validateFile, withMutex,
} from '../../dev-flow-support/assets/run-record.mjs'
import { effectiveFence, pathMatches } from '../../dev-flow-support/assets/plan-revise.mjs'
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
    throw new Refusal(`monitor refused: ${String(error.stderr || '').trim() || `exit ${error.status}`}; inspect durable state before retrying`)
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
// the base is an ancestor of HEAD and the worktree is clean. `requiredHead`
// (a reactivated lane's bound PR head) must be HEAD or its ancestor;
// `expectedHead` refuses a HEAD that moved since an earlier verification.
// Returns the verified entry HEAD.
export function laneEntryHead(worktree, base, { allowAhead = false, requiredHead, expectedHead } = {}) {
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
  if (requiredHead !== undefined) {
    const required = requiredHead()
    let contained
    try { contained = contains(worktree, required, head) } catch { contained = false }
    if (!contained) throw new Refusal(`lane HEAD ${head} does not contain the bound delivery PR head ${required}`)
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
export function isReactivatedLane(document, plan, lane, root, slate) {
  const issueKeyOf = itemKey(plan, lane, 'issue')
  const boundPr = (snapshot) => snapshot.issues.find((entry) => itemKey(snapshot, entry) === issueKeyOf)?.pr
  const pr = boundPr(plan)
  if (!Number.isInteger(pr) || pr < 1) return false
  const plans = document.revisions.map((revision) => revision.plan)
  const at = plans.findIndex((snapshot) => snapshot.lanes.some((entry) => entry.lane === lane.lane && entry.run_id === lane.run_id))
  if (at < 1) return false
  const previous = plans[at - 1]
  const before = previous.lanes.find((entry) => entry.lane === lane.lane)
  if (!before || before.run_id === lane.run_id || before.branch !== lane.branch ||
      itemKey(previous, before, 'issue') !== issueKeyOf || itemRepository(previous, before) !== itemRepository(plan, lane) ||
      boundPr(previous) !== pr || boundPr(plans[at]) !== pr) return false
  const runDir = join(root, 'runs', requireId('run-id', before.run_id))
  const ownerFile = join(runDir, 'owner-slate')
  const runFile = join(runDir, 'run.json')
  if (!existsSync(ownerFile) || readFileSync(ownerFile, 'utf8').trim() !== slate || !existsSync(runFile)) return false
  validateFile('run', runFile, 'reactivated lane predecessor run')
  const run = readJson(runFile, 'reactivated lane predecessor run')
  return run.run_id === before.run_id && run.outcome !== null
}

// Live read of a reactivated lane's bound delivery PR: it must be open, and
// its head is what the lane checkout has to contain.
function boundPrHead(plan, lane) {
  const issue = plan.issues.find((entry) => itemKey(plan, entry) === itemKey(plan, lane, 'issue'))
  const url = issue.url.replace(/\/issues\/[^/]+$/, `/pull/${issue.pr}`)
  let pr
  try {
    pr = JSON.parse(execFileSync('gh', ['pr', 'view', url, '--json', 'state,headRefOid'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }))
  } catch {
    throw new Refusal(`bound delivery PR ${url} state is indeterminate`)
  }
  if (pr?.state !== 'OPEN') throw new Refusal(`reactivated lane's bound delivery PR ${url} is not open`)
  if (!/^[0-9a-f]{40}$/.test(pr.headRefOid ?? '')) throw new Refusal(`bound delivery PR ${url} head is indeterminate`)
  return { url, head: pr.headRefOid }
}

// The fence scan reads the recorded base. A lane at the base is scanned in its
// own checkout, as before. A lane ahead of it (a reactivated lane) is scanned
// from a scratch repository (objects borrowed through alternates) holding the
// base tree plus exactly one kind of lane change: a path the lane added since
// the base that its effective fence names (`reactivate` folds the earlier
// run's expansions into the fence, so they must resolve). Every other lane
// change, including a deleted or modified source or validator and any
// unfenced addition, is not scanned and cannot change the verdict. Either way
// the scanner runs from an empty scratch directory with the source named by
// GIT_DIR/GIT_WORK_TREE, and with Python's isolated-mode environment (no
// PYTHON* variables, no user site, no cwd on sys.path), so no module in any
// checkout is importable.
function scanRecordedBase(prepared, entryHead, scanPlan, lane) {
  const scratch = mkdtempSync(join(tmpdir(), 'provision-base-'))
  try {
    let source = prepared.worktree
    if (entryHead !== prepared.base) {
      source = join(scratch, 'base')
      mkdirSync(source)
      const objects = git(['rev-parse', '--path-format=absolute', '--git-path', 'objects'], prepared.clone)
      git(['init', '-q'], source)
      writeFileSync(join(source, '.git', 'objects', 'info', 'alternates'), `${objects}\n`)
      git(['read-tree', prepared.base], source)
      const fence = effectiveFence(lane).map((entry) => entry.path)
      const added = git(['diff', '--no-renames', '--no-ext-diff', '--no-textconv', '--name-only', '-z', '--diff-filter=A',
        prepared.base, entryHead], source).split('\0').filter((path) => path && fence.some((pattern) => pathMatches(path, pattern)))
      const entries = new Map(git(['ls-tree', '-r', '-z', entryHead], source).split('\0').filter(Boolean).map((line) => {
        const tab = line.indexOf('\t')
        return [line.slice(tab + 1), line.slice(0, tab).split(' ')]
      }))
      for (const path of added) {
        const [mode, type, object] = entries.get(path) ?? []
        if (type === 'blob') git(['update-index', '--add', '--cacheinfo', `${mode},${object},${path}`], source)
      }
      git(['checkout-index', '-a', '-f'], source)
    }
    const empty = join(scratch, 'cwd')
    mkdirSync(empty)
    const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('PYTHON')))
    Object.assign(env, { PYTHONSAFEPATH: '1', PYTHONNOUSERSITE: '1',
      GIT_DIR: git(['rev-parse', '--absolute-git-dir'], source), GIT_WORK_TREE: source })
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
  const base = foreign ? plan.repository_bases?.find((entry) => repository(entry.repo) === targetRepo)?.base_sha : plan.base_sha
  if (!base) throw new Refusal(`foreign lane ${targetRepo} needs a recorded base_sha`)
  const worktree = createWorktree ? worktreePath : realpathSync(worktreePath)
  if (createWorktree) return { worktree, clone, createWorktree, base, entryHead: base }
  if (git(['rev-parse', '--show-toplevel'], worktree) !== worktree ||
      git(['rev-parse', '--path-format=absolute', '--git-common-dir'], worktree) !== targetCommon ||
      git(['branch', '--show-current'], worktree) !== lane.branch) {
    throw new Refusal('facts.worktree_path must be the prepared lane branch at the validated plan base in this clone')
  }
  return { worktree, clone, createWorktree, base, entryHead: laneEntryHead(worktree, base, entryRule) }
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

function provision(args) {
  monitor(['check-assets'])
  const slate = requireId('slate', args.slate)
  requireId('session', args.session)
  requireId('lane', args.lane)
  requireId('nonce', args.nonce)
  if (!args.facts) throw new UsageError('--facts is required')
  if (args.model !== undefined && !args.model.trim()) throw new UsageError('--model must be nonempty')
  const at = resolveAt(args.at)
  const { common, root } = stateRoot()
  const planFile = join(root, 'slates', slate, 'plan.json')
  if (!existsSync(planFile)) throw new Refusal(`no plan for slate ${slate}`)
  const facts = readJson(args.facts, 'lane facts')
  validateFacts(facts)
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
  let scanDigest, preparation, scannedHead, bound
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
    const reactivated = isReactivatedLane(document, revision.plan, lane, root, slate)
    const prepared = preparedWorktree(facts, lane, revision.plan, common, args, reactivated
      ? { allowAhead: true, requiredHead: () => { bound = boundPrHead(revision.plan, lane); return bound.head } }
      : {})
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
      scannedHead = preparedWorktree(facts, lane, revision.plan, common, args).entryHead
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
    if (existsSync(join(runDir, 'run.json'))) throw new Refusal(`${runDir}/run.json already exists`)
    if (existsSync(runDir) && readdirSync(runDir).length) throw new Refusal(`${runDir} already contains state; inspect before provisioning`)
    assertRunOwner(root, slate, lane.run_id)
    assertDisjointFences(plan, lane)
    lanePolicyProjection(plan, lane, args.policy)
    // The plan digest is unchanged since the scan, so this is the same
    // reactivation verdict; HEAD must still be the one verified there.
    const reactivated = isReactivatedLane(document, plan, lane, root, slate)
    if (reactivated !== (bound !== undefined)) throw new Refusal('reactivation verdict changed during the fence scan; retry')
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
    if (!activationPredecessor || activationPredecessor.run_id !== null || activationPredecessor.generation !== 0 ||
        existsSync(active)) {
      throw new Refusal(`branch ${lane.branch} already has an active pointer; inspect terminal pointers with run-record.mjs prune --dry-run before provisioning`)
    }
    const directory = monitor(['orchestrator-dir', '--slate-id', slate, '--run-id', lane.run_id, '--nonce', args.nonce])
    if (existsSync(directory)) throw new Refusal('orchestrator attempt directory already exists')
    const generation = 1
    const foreign = itemRepository(plan, lane) !== undefined && itemRepository(plan, lane) !== plan.repo
    const setup = foreign ? preparation ?? (taskPreparation(prepared, lane)
      ? { task: true, notice: PREPARED_NOTICE } : worktreeSetup(clone, true)) : undefined
    if (setup) facts.verified_facts_and_rulings += `\n\n${setup.notice}`
    if (reactivated) {
      facts.verified_facts_and_rulings += `\n\nReactivated lane: this run resumes bound delivery PR ${bound.url}, verified open with head ` +
        `${bound.head} contained in entry HEAD ${entryHead}. Follow § Procedure "Reactivated lane": a fix round on that PR, never a second PR.`
    }
    // entry_head_sha marks a reactivated lane; a fresh lane enters at base_sha.
    const { values, envelope } = buildBriefValues({ plan, lane, facts, nonce: args.nonce, at, generation, active, runDir, defaultBranch,
      entryHead: reactivated ? entryHead : undefined })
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
    if (!existsSync(join(root, 'locks', `${slate}.json`))) throw new Refusal('slate must already be reserved with lock acquire')
    checkSlateLock({ root, slate, session: args.session, ownerToken: args['owner-token'] })
    assertDispatchCapacity(root, plan, lane, slate)
    if (createWorktree) throw new Refusal('prepared worktree disappeared during the scan; retry')
    clearDefaultBranchUpstream(worktree, lane.branch, defaultBranch)
    laneInit({ slate, session: args.session, 'owner-token': args['owner-token'], lane: lane.lane, policy: args.policy, at })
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
    monitor(['reserve-agent-run', '--state', state, '--event', `dispatch-${lane.lane}-${args.nonce}`,
      '--max-agent-runs', String(envelope.breadth.max_agent_runs), '--writer', 'feature-owner',
      '--active-state', active, '--run-id', lane.run_id, '--branch', lane.branch, '--generation', String(generation),
      ...tupleFlags])
    // orchestrator-dir is deliberately the sole resolver of this layout.
    // mkdir is performed only after the complete brief passed validation.
    mkdirSync(directory, { recursive: true })
    const briefPath = join(directory, 'lane-brief.md')
    writeFileSync(briefPath, brief, { flag: 'wx' })
    validateFile('brief', briefPath, 'published lane brief')
    return JSON.stringify({ run_id: lane.run_id, branch: lane.branch, generation,
      active_state_path: active, record_directory: runDir, brief_path: briefPath, report_path: envelope.report_path })
  })
}

function main(argv) {
  const flags = new Set(['slate', 'session', 'owner-token', 'lane', 'facts', 'policy', 'nonce', 'model', 'at', 'repo-root'])
  return provision(parseFlags(argv, flags, new Set(), new Set(['repo-root'])))
}

if (realpathSync(process.argv[1] ?? '') === realpathSync(fileURLToPath(import.meta.url))) runCli(main)
