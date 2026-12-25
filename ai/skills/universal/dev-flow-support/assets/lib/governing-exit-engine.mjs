// governing-exit-engine.mjs — which exit engine may judge a reviewed change
// (harmon-devkit#793). A change to the engine, or to anything in the asset
// directory it loads from, is judged by the merge base's copy of that whole
// directory. Shared by record-pass.sh and advance-to-integration.mjs.
//
// Limit: this module is itself part of the tool that was started. It catches a
// tool started from a branch's checkout by accident; a branch could delete the
// check, and uncommitted edits in a default-branch checkout pass it. Only
// starting the tool from a trusted copy covers that.
import { spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, realpathSync } from 'node:fs'
import { join, resolve } from 'node:path'

const LAYOUTS = ['ai/skills/universal', '.claude/skills', '.agents/skills'].map((root) => `${root}/dev-flow-support/assets`)
const ENGINE = 'dev-flow-exit.mjs'
const MARKER = 'dev-flow-capability: merge-base-absent-v1'
const REPOSITORY_ENV = /^GIT_(DIR|WORK_TREE|COMMON_DIR|INDEX_FILE|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX|GRAFT_FILE)$/

const refuse = (message) => { throw new Error(`governing exit engine: ${message}`) }

// Every answer is about `cwd`'s own repository and its real objects, whatever
// repository the caller's environment names and whatever refs/replace holds.
function git(cwd, args, encoding = 'utf8') {
  const env = Object.fromEntries(Object.entries(process.env).filter(([name]) => !REPOSITORY_ENV.test(name)))
  return spawnSync('git', args, { cwd, env: { ...env, LC_ALL: 'C', GIT_NO_REPLACE_OBJECTS: '1' }, encoding, maxBuffer: 64 * 1024 * 1024 })
}

function answer(cwd, what, ...args) {
  const r = git(cwd, args)
  if (r.status !== 0) refuse(`${what} (git ${args[0]} exit ${r.status ?? r.error?.code}): ${r.stderr?.trim() ?? ''}`)
  return r.stdout
}

const repositoryOf = (dir) => git(dir, ['rev-parse', '--path-format=absolute', '--git-common-dir', '--is-inside-work-tree'])

// May code in `dir` govern a change in the repository `lane`? In a checkout of
// that repository only when the default branch contains the checkout's HEAD;
// outside one, `dir` is an extracted copy, which this cannot judge.
function trustedStart(dir, lane) {
  const r = repositoryOf(dir)
  if (r.status !== 0) return /not a git repository/.test(r.stderr ?? '') || refuse(`the repository of ${dir} cannot be identified: ${r.stderr?.trim() ?? r.error?.code}`)
  const [common, inside] = r.stdout.trim().split('\n')
  if (inside !== 'true' || realpathSync(common) !== lane) return true
  const contained = git(dir, ['merge-base', '--is-ancestor', 'HEAD', 'refs/remotes/origin/HEAD'])
  if (![0, 1].includes(contained.status)) refuse(`whether the default branch contains the checkout of ${dir} cannot be established: ${contained.stderr?.trim() ?? ''}`)
  return contained.status === 0
}

export function laneMergeBase(laneRoot, head) {
  const grafts = resolve(laneRoot, answer(laneRoot, 'the grafts file cannot be located', 'rev-parse', '--git-path', 'info/grafts').trim())
  if (existsSync(grafts)) refuse(`${grafts} exists; a grafted history cannot prove the merge base`)
  const tip = git(laneRoot, ['rev-parse', '--verify', '--quiet', 'refs/remotes/origin/HEAD^{commit}'])
  if (tip.status !== 0) refuse('the default branch is unknown: refs/remotes/origin/HEAD names no commit (git remote set-head origin --auto)')
  const base = git(laneRoot, ['merge-base', tip.stdout.trim(), head])
  if (base.status !== 0) refuse(`the default branch and ${head} have no merge base in this clone`)
  return base.stdout.trim()
}

// Returns { engine, base, clears }. `clears` is text for a refusal by a
// merge-base engine, else empty. `base` is unset for another repository's lane.
// `scratch` is the caller's private directory, which the caller removes.
export function governingExitEngine({ laneRoot, head, toolDir, supplied, scratch }) {
  const own = supplied ? realpathSync(supplied) : join(toolDir, ENGINE)
  const lane = realpathSync(answer(laneRoot, "the lane's repository cannot be identified", 'rev-parse', '--path-format=absolute', '--git-common-dir').trim())
  // A lane of another repository cannot change the engine that runs here. A
  // tool outside every repository could be any copy, so the check applies.
  const tool = repositoryOf(toolDir)
  if (tool.status === 0 && realpathSync(tool.stdout.split('\n')[0]) !== lane) return { engine: own, clears: '' }

  const base = laneMergeBase(laneRoot, head)
  const entries = (commit, paths) => answer(laneRoot, `the engine's files at ${commit} cannot be listed`, 'ls-tree', '--full-tree', '-z', commit, '--', ...paths)
  if (entries(base, LAYOUTS) === entries(head, LAYOUTS)) return { engine: own, base, clears: '' }

  if (!trustedStart(toolDir, lane)) {
    refuse(`this change touches the exit engine, and this tool was started from the lane's own checkout, or another whose HEAD is not in the default branch (${toolDir}); start it from a default-branch checkout and name the lane with --repo-root`)
  }
  const qualify = (engine, label) => {
    if (!existsSync(engine) || !readFileSync(engine, 'utf8').includes(MARKER)) refuse(`${label} does not declare "${MARKER}", so it cannot govern this change; the maintainer has to rule`)
    return engine
  }
  const held = entries(base, LAYOUTS.map((layout) => `${layout}/${ENGINE}`))
  const layout = LAYOUTS.find((path) => held.includes(`\t${path}/${ENGINE}\0`))
  if (!layout) {
    if (!supplied) refuse(`this change adds the exit engine and the merge base ${base} holds none; the operator has to supply one from outside the lane's checkout with --exit-engine`)
    if (!trustedStart(resolve(own, '..'), lane)) refuse(`--exit-engine ${own} lies in the lane's own checkout, or another whose HEAD is not in the default branch; a change cannot supply the engine that judges it`)
    return { engine: qualify(own, `--exit-engine ${own}`), base, clears: '' }
  }
  if (supplied) refuse(`this change touches the exit engine, so the merge base's copy judges it; leave out --exit-engine`)

  const copy = join(scratch, 'merge-base-engine')
  mkdirSync(copy, { mode: 0o700 })
  const archive = git(laneRoot, ['archive', '--format=tar', base, '--', layout], 'buffer')
  const unpacked = archive.status === 0 ? spawnSync('tar', ['-x', '-C', copy], { input: archive.stdout }) : archive
  if (unpacked.status !== 0) refuse(`the merge base's ${layout} could not be extracted from ${base}: ${unpacked.stderr?.toString().trim() ?? ''}`)
  return {
    engine: qualify(join(copy, layout, ENGINE), `the merge base's engine (${base})`),
    base,
    clears: `; the merge base's engine (${base}) judged this change. If it is older than the code that wrote the record or policy, catch the branch up with the default branch; if this change alters that format itself, the maintainer has to rule`,
  }
}
