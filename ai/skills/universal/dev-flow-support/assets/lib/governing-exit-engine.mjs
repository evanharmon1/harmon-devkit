// governing-exit-engine.mjs — which exit engine may judge a reviewed change
// (harmon-devkit#793, AGENTS.md § Rigor and Strategy). A change to the policy,
// the registry, or the package the engine loads from is judged by the merge
// base's copy of that package. record-pass.sh and advance-to-integration.mjs
// call it before their first write.
// Limit: this module is part of the tool that was started. It catches a start
// from a branch's checkout by accident, not a branch that deletes the check and
// not uncommitted edits. Only starting the tool from a trusted copy covers that.
import { execFileSync, spawnSync } from 'node:child_process'
import { cpSync, existsSync, mkdirSync, readFileSync, realpathSync } from 'node:fs'
import { basename, dirname, join, resolve } from 'node:path'
import { originRepository } from '../run-record.mjs'

const ENGINE = 'dev-flow-exit.mjs'
const PACKAGE = 'dev-flow-support/assets/'
const POLICY = ['.devflow.toml', 'agent-registry.json']
const MARKER = 'dev-flow-capability: merge-base-absent-v1'
const REPOSITORY_ENV = /^GIT_(DIR|WORK_TREE|COMMON_DIR|INDEX_FILE|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX|GRAFT_FILE)$/

const refuse = (message) => { throw new Error(`governing exit engine: ${message}`) }

// Every answer is about `cwd`'s own repository and its real objects, whatever
// repository the caller's environment names and whatever refs/replace holds.
const isolated = () => ({ ...Object.fromEntries(Object.entries(process.env).filter(([name]) => !REPOSITORY_ENV.test(name))), LC_ALL: 'C', GIT_NO_REPLACE_OBJECTS: '1' })
const git = (cwd, args, encoding = 'utf8') => spawnSync('git', args, { cwd, env: isolated(), encoding, maxBuffer: 64 * 1024 * 1024 })
const why = (r) => r.error?.message ?? r.stderr?.toString().trim() ?? ''

function answer(cwd, what, ...args) {
  const r = git(cwd, args)
  if (r.status !== 0) refuse(`${what} (git ${args[0]} exit ${r.status}): ${why(r)}`)
  return r.stdout
}

// Two clones are of different repositories only when both GitHub origins are
// known and differ. A second clone, or one that cannot be told, is the same.
function sameRepository(...clones) {
  const [one, other] = clones.map((cwd) => {
    try { return originRepository(cwd, (command, args, options) => execFileSync(command, args, { ...options, env: isolated() })) } catch { return null }
  })
  return one === null || other === null || one === other
}

function defaultTip(laneRoot) {
  const name = git(laneRoot, ['symbolic-ref', '--quiet', 'refs/remotes/origin/HEAD'])
  const tip = name.status === 0 ? git(laneRoot, ['rev-parse', '--verify', '--quiet', `${name.stdout.trim()}^{commit}`]) : name
  if (tip.status !== 0) refuse('the default branch is unknown: refs/remotes/origin/HEAD is not a symbolic reference to a commit (git remote set-head origin --auto)')
  return tip.stdout.trim()
}

export function laneMergeBase(laneRoot, head) {
  const grafts = resolve(laneRoot, answer(laneRoot, 'the grafts file cannot be located', 'rev-parse', '--git-path', 'info/grafts').trim())
  if (existsSync(grafts)) refuse(`${grafts} exists; a grafted history cannot prove the merge base`)
  const base = git(laneRoot, ['merge-base', defaultTip(laneRoot), head])
  if (base.status !== 0) refuse(`the default branch and ${head} have no merge base in this clone`)
  return base.stdout.trim()
}

// May code in `dir` govern a change in the lane's repository? In a checkout of
// it, in any clone, only when the default branch contains the checkout's HEAD.
// Outside every checkout `dir` is an extracted copy, which this cannot judge.
function trustedStart(dir, laneRoot) {
  const at = git(dir, ['rev-parse', '--is-inside-work-tree', 'HEAD'])
  if (at.status !== 0) return /not a git repository \(or any/.test(at.stderr ?? '') || refuse(`the checkout of ${dir} cannot be identified: ${why(at)}`)
  const [inside, commit] = at.stdout.trim().split('\n')
  if (inside !== 'true' || !sameRepository(dir, laneRoot)) return true
  const contained = git(laneRoot, ['merge-base', '--is-ancestor', commit, defaultTip(laneRoot)])
  if (![0, 1].includes(contained.status)) refuse(`whether the default branch contains ${commit}, the checkout of ${dir}, cannot be established in the lane's clone; fetch there first: ${why(contained)}`)
  return contained.status === 0
}

// Returns { engine, base, clears }. `engine` lies in a private copy under
// `scratch`, which the caller removes. `clears` is what a refusal by a merge
// base's engine has to say, before and after the caller's first write; both are
// empty when the merge base does not govern. `base` can be unset for a lane of
// another repository.
export function governingExitEngine({ laneRoot, head, toolDir, supplied, scratch }) {
  const own = supplied ? realpathSync(supplied) : join(toolDir, ENGINE)
  const copied = () => {
    cpSync(dirname(own), join(scratch, 'governing-engine'), { recursive: true, dereference: true })
    return join(scratch, 'governing-engine', basename(own))
  }
  const clears = { before: '', after: '' }
  // A lane of another repository cannot change the engine that runs here.
  const foreign = !sameRepository(toolDir, laneRoot)
  if (foreign && !supplied) return { engine: copied(), clears }

  const base = laneMergeBase(laneRoot, head)
  const files = (commit) => answer(laneRoot, `the files at ${commit} cannot be listed`, 'ls-tree', '-r', '-z', '--full-tree', commit)
    .split('\0').filter(Boolean).map((entry) => ({ entry, path: entry.slice(entry.indexOf('\t') + 1) }))
  const packages = (list) => list.filter(({ path }) => `/${path}`.endsWith(`/${PACKAGE}${ENGINE}`)).map(({ path }) => path.slice(0, -ENGINE.length))
  const [then, now] = [files(base), files(head)]
  const held = packages(then), all = [...held, ...packages(now)]
  const governing = (list) => list.filter(({ path }) => POLICY.includes(path) || all.some((dir) => path.startsWith(dir))).map(({ entry }) => entry).join('\0')
  if (governing(then) === governing(now)) return { engine: copied(), base, clears }

  const touches = 'this change touches the exit engine, the policy or the registry'
  if (supplied && !trustedStart(dirname(own), laneRoot)) refuse(`${touches}, and --exit-engine ${own} lies in the lane's own checkout, or another whose HEAD is not in the default branch; a change cannot supply the engine that judges it`)
  if (foreign) return { engine: copied(), base, clears }
  if (!trustedStart(toolDir, laneRoot)) {
    refuse(`${touches}, and this tool was started from the lane's own checkout, or another whose HEAD is not in the default branch (${toolDir}); start it from ${held.length ? 'a default-branch checkout and name the lane with --repo-root' : "a copy outside the lane's checkout and pass --exit-engine, because the merge base holds no engine"}`)
  }
  if (!held.length && !supplied) refuse(`${touches}, and the merge base ${base} holds no engine; the operator has to supply one from outside the lane's checkout with --exit-engine`)
  if (held.length && supplied) refuse(`${touches}, so the merge base's engine judges it; leave out --exit-engine`)

  let engine = supplied && copied()
  if (!engine) {
    // The package this tool runs from, where the merge base holds it.
    const prefix = git(toolDir, ['rev-parse', '--show-prefix']).stdout?.trim()
    const dir = held.includes(prefix) ? prefix : held[0], copy = join(scratch, 'merge-base-engine')
    mkdirSync(copy, { mode: 0o700 })
    const archive = git(laneRoot, ['archive', '--format=tar', base, '--', dir], 'buffer')
    const unpacked = archive.status === 0 ? spawnSync('tar', ['-x', '-C', copy], { input: archive.stdout }) : archive
    if (unpacked.status !== 0) refuse(`the merge base's ${dir} could not be extracted from ${base}: ${why(unpacked)}`)
    engine = join(copy, dir, ENGINE)
  }
  for (const file of [engine, ...['devflow-policy.mjs', 'lib/merge-base-policy.sh'].map((name) => join(dirname(engine), name))]) {
    if (!existsSync(file) || !readFileSync(file, 'utf8').includes(MARKER)) refuse(`${basename(file)} of ${supplied ? own : `the merge base ${base}`} is missing or does not declare "${MARKER}", so it cannot govern this change; the maintainer has to rule`)
  }
  const judge = `; the engine that governs this change (${supplied ? own : `merge base ${base}`}) refused`
  return { engine, base, clears: {
    before: `${judge}, and nothing was written. If it is older than the code that wrote the record or policy, catch the branch up with the default branch; if this change alters that format itself, the maintainer has to rule`,
    after: `${judge} evidence that is already recorded; the maintainer has to rule`,
  } }
}
