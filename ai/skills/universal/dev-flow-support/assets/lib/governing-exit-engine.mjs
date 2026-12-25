// governing-exit-engine.mjs — may the tool that runs judge this change?
// (harmon-devkit#793, AGENTS.md § Rigor and Strategy). When a change touches
// the policy, the registry or a dev-flow-support package, the package that runs
// must be byte-identical to the merge base's copy. Engine, reader, writer and
// validator are then one version, and not one the change chose.
// Limit: this catches an accident. A tool started from the lane's checkout has
// loaded the branch's modules by now, and a branch can delete the check; in
// first adoption an operator can also name a second clone's engine by hand.
// Only starting the tool from a trusted copy covers that.
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, readFileSync, realpathSync } from 'node:fs'
import { join, resolve } from 'node:path'

const ENGINE = 'dev-flow-exit.mjs'
const PACKAGES = ':(top,glob)**/dev-flow-support/assets/**'
const GOVERNING = [':(top).devflow.toml', ':(top)agent-registry.json', PACKAGES]
// Variables that name another repository or change what a pathspec matches.
const AMBIENT = /^GIT_(DIR|WORK_TREE|COMMON_DIR|INDEX_FILE|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX|GRAFT_FILE|[A-Z]+_PATHSPECS)$/

const refuse = (message) => { throw new Error(`governing exit engine: ${message}`) }

function git(cwd, ...args) {
  const env = Object.fromEntries(Object.entries(process.env).filter(([name]) => !AMBIENT.test(name)))
  const r = spawnSync('git', args, { cwd, env: { ...env, LC_ALL: 'C', GIT_NO_REPLACE_OBJECTS: '1' }, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 })
  return { ok: r.status === 0, out: r.stdout?.trim(), why: r.error?.message ?? r.stderr?.trim() }
}

export function laneMergeBase(laneRoot, head) {
  const grafts = git(laneRoot, 'rev-parse', '--git-path', 'info/grafts')
  if (!grafts.ok || existsSync(resolve(laneRoot, grafts.out))) refuse(`a grafts file exists or cannot be ruled out in ${laneRoot}; a grafted history cannot prove the merge base`)
  const name = git(laneRoot, 'symbolic-ref', 'refs/remotes/origin/HEAD')
  if (!name.ok) refuse('the default branch is unknown: refs/remotes/origin/HEAD is not a symbolic reference (git remote set-head origin --auto)')
  const base = git(laneRoot, 'merge-base', name.out, head)
  if (!base.ok) refuse(`${name.out} and ${head} have no merge base in this clone: ${base.why}`)
  return base.out
}

// Throws, before the caller's first write, unless this tool may judge `head`.
// Returns the merge base it used; none for a lane of another repository.
export function requireGoverningTool({ runDir, laneRoot, head, toolDir, supplied }) {
  // A lane of another repository cannot change the tool that runs here.
  if (JSON.parse(readFileSync(join(runDir, 'branch.json'), 'utf8')).repo !== undefined) return
  const base = laneMergeBase(laneRoot, head)
  const changes = (from, to, ...paths) => {
    const r = git(laneRoot, 'diff-tree', '-r', '-z', '--raw', '--no-abbrev', '--no-renames', '--no-ext-diff', '--no-textconv', '--ignore-submodules=none', from, to, '--', ...paths)
    if (!r.ok) refuse(`the governing files of ${from} and ${to} cannot be compared: ${r.why}`)
    return [...r.out.matchAll(/:\d+ \d+ \w+ (\w+) \w\0([^\0]+)/g)].map(([, blob, path]) => ({ blob, path }))
  }
  if (changes(base, head, ...GOVERNING).length === 0) return base

  const touches = 'this change touches the policy, the registry or a dev-flow-support package'
  const held = changes(git(laneRoot, 'hash-object', '-t', 'tree', '/dev/null').out, base, PACKAGES)
  // A directory with the engine but not its reader is a leftover, no package.
  const packages = held.filter(({ path }) => `/${path}`.endsWith(`/dev-flow-support/assets/${ENGINE}`)).map(({ path }) => path.slice(0, -ENGINE.length))
    .filter((dir) => held.some(({ path }) => path === `${dir}devflow-policy.mjs`))
  if (packages.length === 0) {
    const [tool, lane] = [toolDir, laneRoot].map((dir) => git(dir, 'rev-parse', '--path-format=absolute', '--is-inside-work-tree', '--git-common-dir'))
    if (!lane.ok || (!tool.ok && !/not a git repository \(or any/.test(tool.why))) refuse(`the checkout of ${toolDir} cannot be identified: ${tool.why || lane.why}`)
    if (!supplied || realpathSync(supplied) !== realpathSync(join(toolDir, ENGINE)) || tool.out === lane.out) {
      refuse(`${touches}, and the merge base ${base} holds none (first adoption); start the operator's pinned tool from outside every checkout of this repository and name its own engine with --exit-engine`)
    }
    return base
  }
  if (supplied) refuse(`${touches}, so the merge base's own tool judges it; leave out --exit-engine`)
  // Files a change only adds are never loaded: no module lists its directory.
  const same = ({ blob, path }, dir) => {
    try {
      const bytes = readFileSync(join(toolDir, path.slice(dir.length)))
      return createHash(blob.length === 64 ? 'sha256' : 'sha1').update(`blob ${bytes.length}\0`).update(bytes).digest('hex') === blob
    } catch { return false }
  }
  if (!packages.some((dir) => held.filter(({ path }) => path.startsWith(dir)).every((file) => same(file, dir)))) {
    refuse(`${touches}, and the package that runs (${toolDir}) is not the merge base's copy. Nothing was written. Start this tool from a checkout of the merge base (git worktree add --detach <dir> ${base}), or catch the branch up with the default branch when this tool is the newer one. Line-ending or filter settings of its checkout also change the bytes`)
  }
  return base
}
