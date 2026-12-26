#!/usr/bin/env bash
# test-gate-guard.sh — fixture corpus for gate-guard.mjs. Every case builds its own
# repository in a temporary directory and reads no source-tree file, so the suite
# also runs from a vendored copy of the package.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# A caller's Git settings must not shape the fixtures.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_GRAFT_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

GATE_GUARD="$here/gate-guard.mjs" exec node --input-type=module <<'JS'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'

const TOOL = process.env.GATE_GUARD
const scratch = mkdtempSync(path.join(tmpdir(), 'gate-guard-test-'))
process.on('exit', () => rmSync(scratch, { recursive: true, force: true }))
let repos = 0
let passed = 0
let failed = 0
const seenKinds = new Set()
const seenConfigs = new Set()

function git(dir, ...args) {
  const result = spawnSync('git', ['-C', dir, ...args], { encoding: 'utf8' })
  assert.equal(result.status, 0, `git ${args.join(' ')}: ${result.stderr}`)
  return result.stdout.trim()
}
// A map of path to content; null deletes the path.
function write(dir, files) {
  for (const [file, content] of Object.entries(files)) {
    const full = path.join(dir, file)
    rmSync(full, { force: true })
    if (content === null) continue
    mkdirSync(path.dirname(full), { recursive: true })
    writeFileSync(full, content)
  }
}
function commit(dir, files = {}) {
  write(dir, files)
  git(dir, 'add', '-A')
  git(dir, 'commit', '-q', '--allow-empty', '-m', 'c')
  return git(dir, 'rev-parse', 'HEAD')
}
function repo(before, after) {
  const dir = path.join(scratch, `r${repos++}`)
  mkdirSync(dir)
  git(dir, 'init', '-q', '-b', 'main')
  const base = commit(dir, before)
  return { dir, base, head: after ? commit(dir, after) : base }
}
function run(args, { env = {}, tool = TOOL } = {}) {
  const result = spawnSync(process.execPath, [tool, ...args], { encoding: 'utf8', env: { ...process.env, ...env } })
  assert.equal(result.stdout.trimEnd().split('\n').length, 1, `not one JSON line: ${result.stdout}${result.stderr}`)
  return { status: result.status, doc: JSON.parse(result.stdout), stdout: result.stdout }
}
const guard = ({ dir, base, head }, options) => run(['--repo', dir, '--base', base, '--head', head], options)

// One flag as a line; refuses any field the format does not name.
function show(flag) {
  const { kind, path: file, removed, added, lines, config, deleted, ...rest } = flag
  assert.deepEqual(rest, {})
  assert.deepEqual(Object.keys(lines), ['base', 'head'])
  seenKinds.add(kind)
  if (config) seenConfigs.add(config)
  return [kind, file, config, deleted && 'deleted', `-${removed}`, `+${added}`, `base:${lines.base}`, `head:${lines.head}`].filter(Boolean).join(' ')
}
function check(name, body) {
  try {
    body()
    passed++
  } catch (error) {
    failed++
    console.error(`  FAIL ${name}: ${error.message}`)
  }
}
function expectFlags(target, expected, unscanned = [], options = {}) {
  const { status, doc } = guard(target, options)
  assert.equal(status, 0, JSON.stringify(doc))
  assert.deepEqual(Object.keys(doc), ['schema', 'status', 'base', 'merge_base', 'head', 'flags', 'unscanned'])
  assert.deepEqual([doc.schema, doc.base, doc.head], [1, target.base, target.head])
  assert.deepEqual(doc.flags.map(show), expected)
  assert.deepEqual(doc.unscanned.map((entry) => `${entry.path} ${entry.reason}`), unscanned)
  assert.equal(doc.status, unscanned.length ? 'partial' : 'complete')
}
const flags = (name, before, after, expected, unscanned) => check(name, () => expectFlags(repo(before, after), expected, unscanned))
function unreadable(name, args, reason, options) {
  check(name, () => {
    const { status, doc } = run(args, options)
    assert.equal(status, 2, JSON.stringify(doc))
    assert.deepEqual(Object.keys(doc), ['schema', 'status', 'reason'])
    assert.equal(doc.status, 'indeterminate')
    assert.match(doc.reason, reason)
  })
}
const args = ({ dir, base, head }) => ['--repo', dir, '--base', base, '--head', head]

// ── A clean change ───────────────────────────────────────────────────────────
flags('clean change', { 'src/app.js': 'one()\n' }, { 'src/app.js': 'two()\n' }, [])

// ── Removed assertions ───────────────────────────────────────────────────────
const two = 'expect_ok "one" true\nexpect_ok "two" true\n'
const one = 'expect_ok "one" true\n'
flags('shell assertion helper', { 'test-a.sh': two }, { 'test-a.sh': one }, ['assertion-removed test-a.sh -1 +0 base:2 head:'])
flags('shell fail call', { 'lint.sh': '[ -f x ] || fail "no x"\ntrue\n' }, { 'lint.sh': 'true\n' }, ['assertion-removed lint.sh -1 +0 base:1 head:'])
flags('assert.* inside a shell heredoc', { 'test-h.sh': 'node <<EOF\n  assert.equal(a, 1)\nEOF\n' }, { 'test-h.sh': 'node <<EOF\nEOF\n' }, ['assertion-removed test-h.sh -1 +0 base:2 head:'])
flags('TypeScript expect', { 'a.test.ts': 'expect(a).toBe(1)\nexpect(b).toBe(2)\n' }, { 'a.test.ts': 'expect(a).toBe(1)\n' }, ['assertion-removed a.test.ts -1 +0 base:2 head:'])
flags('Python assert', { 'test_a.py': 'assert a\nself.assertEqual(b, c)\n' }, { 'test_a.py': 'assert a\n' }, ['assertion-removed test_a.py -1 +0 base:2 head:'])
flags('Ansible assert task', { 'tasks/main.yml': '- assert:\n    that: [x]\n- debug:\n' }, { 'tasks/main.yml': '- debug:\n' }, ['assertion-removed tasks/main.yml -1 +0 base:1 head:'])
flags('Terraform assert block', { 'a.tftest.hcl': 'run "a" {\n  assert {\n  }\n}\n' }, { 'a.tftest.hcl': 'run "a" {\n}\n' }, ['assertion-removed a.tftest.hcl -1 +0 base:2 head:'])
flags('commented out', { 'test-a.sh': two }, { 'test-a.sh': `${one}# expect_ok "two" true\n` }, ['assertion-removed test-a.sh -1 +0 base:2 head:'])
flags('commented out where the text still matches', { 'a.test.js': 'assert.equal(a, 1)\n' }, { 'a.test.js': '// assert.equal(a, 1)\n' }, ['assertion-removed a.test.js -1 +0 base:1 head:'])
flags('deleted test without a known assertion', { 'tests/b.sh': 'true\n' }, { 'tests/b.sh': null }, ['assertion-removed tests/b.sh deleted -0 +0 base: head:'])
const many = Array.from({ length: 12 }, (_, i) => `expect_ok "${i}" true\n`).join('')
flags('at most ten line numbers', { 'test-m.sh': many }, { 'test-m.sh': 'true\n' }, ['assertion-removed test-m.sh -12 +0 base:1,2,3,4,5,6,7,8,9,10 head:'])

// ── Added skips ──────────────────────────────────────────────────────────────
flags('JS skip', { 'a.spec.js': "it('x', f)\n" }, { 'a.spec.js': "it.skip('x', f)\n" }, ['skip-added a.spec.js -0 +1 base: head:1'])
flags('Python skip', { 'test_a.py': 'def test_x():\n    pass\n' }, { 'test_a.py': '@pytest.mark.skip\ndef test_x():\n    pass\n' }, ['skip-added test_a.py -0 +1 base: head:1'])
flags('Ansible ignore_errors', { 'play.yml': '- command: x\n' }, { 'play.yml': '- command: x\n  ignore_errors: true\n' }, ['skip-added play.yml -0 +1 base: head:2'])
flags('shell suite that now skips', { 'test-a.sh': one }, { 'test-a.sh': `echo "SKIP: no node"\n${one}` }, ['skip-added test-a.sh -0 +1 base: head:1'])

// ── Added suppressions ───────────────────────────────────────────────────────
flags('shellcheck', { 'a.sh': 'x $a\n' }, { 'a.sh': '# shellcheck disable=SC2086\nx $a\n' }, ['suppression-added a.sh -0 +1 base: head:1'])
flags('shebang without extension', { 'bin/t': '#!/usr/bin/env bash\nx $a\n' }, { 'bin/t': '#!/usr/bin/env bash\n# shellcheck disable=SC2086\nx $a\n' }, ['suppression-added bin/t -0 +1 base: head:2'])
flags('widened eslint-disable', { 'a.js': '// eslint-disable-next-line no-console\nx()\n' }, { 'a.js': '// eslint-disable-next-line no-console, no-eval\nx()\n' }, ['suppression-added a.js -1 +1 base:1 head:1'])
flags('ts-ignore', { 'a.tsx': 'x()\n' }, { 'a.tsx': '// @ts-ignore\nx()\n' }, ['suppression-added a.tsx -0 +1 base: head:1'])
flags('noqa', { 'a.py': 'import os\n' }, { 'a.py': 'import os  # noqa: F401\n' }, ['suppression-added a.py -0 +1 base: head:1'])
flags('tflint', { 'main.tf': 'x = 1\n' }, { 'main.tf': '# tflint-ignore: terraform_unused\nx = 1\n' }, ['suppression-added main.tf -0 +1 base: head:1'])
flags('yamllint', { 'a.yml': 'a: 1\n' }, { 'a.yml': '# yamllint disable-line\na: 1\n' }, ['suppression-added a.yml -0 +1 base: head:1'])
flags('secret scanner marker', { 'a.toml': 'k = "v"\n' }, { 'a.toml': 'k = "v" # gitleaks:allow\n' }, ['suppression-added a.toml -0 +1 base: head:1'])

// ── Raised limits ────────────────────────────────────────────────────────────
flags('timeout-minutes', { 'ci.yaml': 'timeout-minutes: 30\n' }, { 'ci.yaml': 'timeout-minutes: 60\n' }, ['limit-raised ci.yaml -1 +1 base:1 head:1'])
flags('unit changed', { 'a.js': "go({ timeout: '30s' })\n" }, { 'a.js': "go({ timeout: '2m' })\n" }, ['limit-raised a.js -1 +1 base:1 head:1'])
flags('elapsed bound', { 'test-t.sh': '[ "$elapsed" -lt 5 ] || exit 1\n' }, { 'test-t.sh': '[ "$elapsed" -lt 30 ] || exit 1\n' }, ['limit-raised test-t.sh -1 +1 base:1 head:1'])
flags('lowered limit', { 'ci.yaml': 'timeout-minutes: 60\n' }, { 'ci.yaml': 'timeout-minutes: 30\n' }, [])

// ── Gate configuration, one case per category ────────────────────────────────
flags('workflow', { '.github/workflows/b.yml': 'on: push\n' }, { '.github/workflows/b.yml': 'on: push\nenv: {}\n' }, ['gate-config-edited .github/workflows/b.yml workflow -0 +1 base: head:2'])
flags('hook', { 'lefthook.yml': 'pre-commit: a\n' }, { 'lefthook.yml': 'pre-commit: b\n' }, ['gate-config-edited lefthook.yml hook -1 +1 base:1 head:1'])
flags('policy', { '.devflow.toml': 'a = 1\n' }, { '.devflow.toml': 'a = 2\n' }, ['gate-config-edited .devflow.toml policy -1 +1 base:1 head:1'])
flags('test config', { 'jest.config.json': '{"testTimeout": 5000}\n' }, { 'jest.config.json': '{"testTimeout": 60000}\n' }, ['limit-raised jest.config.json -1 +1 base:1 head:1', 'gate-config-edited jest.config.json test-config -1 +1 base:1 head:1'])
flags('scanner config', { '.gitleaks.toml': 'a = 1\n' }, { '.gitleaks.toml': 'a = 1\nb = 2\n' }, ['gate-config-edited .gitleaks.toml scanner-config -0 +1 base: head:2'])
flags('gate entry drops a line', { 'Taskfile.yml': 'deps:\n  - test:a\n  - test:b\n' }, { 'Taskfile.yml': 'deps:\n  - test:a\n' }, ['gate-config-edited Taskfile.yml gate-entry -1 +0 base:3 head:'])
flags('gate entry only grows', { 'Taskfile.yml': 'deps:\n  - test:a\n' }, { 'Taskfile.yml': 'deps:\n  - test:a\n  - test:b\n' }, [])
check('hook loses its executable bit', () => {
  const target = repo({ '.husky/pre-commit': 'task check\n' })
  const file = path.join(target.dir, '.husky/pre-commit')
  chmodSync(file, 0o755)
  target.base = commit(target.dir)
  chmodSync(file, 0o644)
  target.head = commit(target.dir)
  expectFlags(target, ['gate-config-edited .husky/pre-commit hook -0 +0 base: head:'])
})

check('a rename that drops the executable bit', () => {
  const target = repo({ '.husky/pre-commit': 'task check\n' })
  chmodSync(path.join(target.dir, '.husky/pre-commit'), 0o755)
  target.base = commit(target.dir)
  git(target.dir, 'mv', '.husky/pre-commit', '.husky/commit-msg')
  chmodSync(path.join(target.dir, '.husky/commit-msg'), 0o644)
  target.head = commit(target.dir)
  expectFlags(target, ['gate-config-edited .husky/commit-msg hook -0 +1 base: head:1', 'gate-config-edited .husky/pre-commit hook -1 +0 base:1 head:'])
})

const pkg = (scripts, deps) => `${JSON.stringify({ scripts, dependencies: deps }, null, 2)}\n`
flags('package.json scripts', { 'package.json': pkg({ test: 'jest' }, {}) }, { 'package.json': pkg({ test: 'true' }, {}) }, ['gate-config-edited package.json test-config -1 +1 base:3 head:3'])
flags('package.json dependencies only', { 'package.json': pkg({ test: 'jest' }, { a: '1' }) }, { 'package.json': pkg({ test: 'jest' }, { a: '2' }) }, [])
flags('package.json that cannot be parsed', { 'package.json': '{}\n' }, { 'package.json': '{\n' }, ['gate-config-edited package.json test-config -1 +1 base:1 head:1'])
const py = (version, opts) => `[project]\nversion = "${version}"\n[tool.pytest.ini_options]\naddopts = "${opts}"\n`
flags('pyproject tool table', { 'pyproject.toml': py(1, '-q') }, { 'pyproject.toml': py(1, '-k none') }, ['gate-config-edited pyproject.toml test-config -1 +1 base:4 head:4'])
flags('pyproject header with a comma in its comment', { 'pyproject.toml': '[project]\n[tool.ruff] # lint, format\nselect = ["E"]\n' }, { 'pyproject.toml': '[project]\n[tool.ruff] # lint, format\nselect = []\n' }, ['gate-config-edited pyproject.toml test-config -1 +1 base:3 head:3'])
flags('pyproject project table only', { 'pyproject.toml': py(1, '-q') }, { 'pyproject.toml': py(2, '-q') }, [])
flags('pyproject that cannot be followed', { 'pyproject.toml': 'a = """x"""\n' }, { 'pyproject.toml': 'a = """y"""\n' }, ['gate-config-edited pyproject.toml test-config -1 +1 base:1 head:1'])

// ── What is not a flag ───────────────────────────────────────────────────────
flags('assertion moved to another file', { 'test-a.sh': two, 'test-b.sh': 'true\n' }, { 'test-a.sh': one, 'test-b.sh': 'true\nexpect_ok "two" true\n' }, [])
flags('assertion moved and re-indented', { 'test-a.sh': two, 'test-b.sh': 'true\n' }, { 'test-a.sh': one, 'test-b.sh': 'true\n  expect_ok "two"  true\n' }, [])
flags('assertion edited in place', { 'test-a.sh': two }, { 'test-a.sh': `${one}expect_ok "two still" true\n` }, [])
flags('pure rename of a test without a known assertion', { 'tests/old.sh': 'true\n' }, { 'tests/old.sh': null, 'tests/new.sh': 'true\n' }, [])
flags('pure rename of a workflow', { '.github/workflows/a.yml': 'on: push\n' }, { '.github/workflows/a.yml': null, '.github/workflows/b.yml': 'on: push\n' }, [])
flags('workflow moved out of the workflows', { '.github/workflows/a.yml': 'on: push\n' }, { '.github/workflows/a.yml': null, 'docs/a.yml': 'on: push\n' }, ['gate-config-edited .github/workflows/a.yml workflow -1 +0 base:1 head:'])
flags('test moved out of the tests', { 'test-a.sh': one }, { 'test-a.sh': null, 'old/a.sh': one }, ['assertion-removed test-a.sh deleted -0 +0 base: head:'])
const quoted = '# shellcheck disable=SC1090\nit.skip(x)\ntimeout: 60\n'
flags('markers quoted in Markdown and JSON', { 'a.md': 'timeout: 30\n', 'a.json': '{}\n' }, { 'a.md': quoted, 'a.json': '{"q": "# shellcheck disable=SC1090 it.skip("}\n' }, [])
flags('same marker on an edited line', { 'a.sh': 'x $a # shellcheck disable=SC2086\n' }, { 'a.sh': 'y $a # shellcheck disable=SC2086\n' }, [])
flags('SKIP printed by a script that is no test', { 'run.sh': 'true\n' }, { 'run.sh': 'echo "SKIP record"\ntrue\n' }, [])

check('no source text in the output', () => {
  const target = repo({ 'test-a.sh': 'expect_ok "ZEBRA-removed" true\n' }, { 'test-a.sh': '# shellcheck disable=SC2086 # ZEBRA-added\n' })
  const { stdout, doc } = guard(target)
  assert.equal(doc.flags.length, 2)
  assert.doesNotMatch(stdout, /ZEBRA/)
})

// ── A change that tries to hide, or a read that fails ────────────────────────
const removed = ['assertion-removed test-a.sh -1 +0 base:2 head:']
const weakened = () => repo({ 'test-a.sh': two }, { 'test-a.sh': one })
const attributes = 'gate-config-edited .gitattributes scanner-config -0 +2 base: head:1,2'
flags('attributes that hide a diff', { 'test-a.sh': two }, { 'test-a.sh': one, '.gitattributes': '*.sh -diff\n*.sh binary\n' }, [attributes, ...removed])
check('external diff, text conversion and local attributes', () => {
  const target = weakened()
  git(target.dir, 'config', 'diff.external', 'true')
  git(target.dir, 'config', 'diff.hide.textconv', 'true')
  writeFileSync(path.join(target.dir, '.git/info/attributes'), '*.sh diff=hide\n')
  expectFlags(target, removed)
})
check('a replace ref over the head', () => {
  const target = weakened()
  git(target.dir, 'replace', target.head, target.base)
  expectFlags(target, removed)
})
check("a caller's GIT_DIR", () => expectFlags(weakened(), removed, [], { env: { GIT_DIR: scratch } }))
check('a copy of the file alone', () => {
  const alone = path.join(scratch, 'alone', 'gate-guard.mjs')
  mkdirSync(path.dirname(alone))
  copyFileSync(TOOL, alone)
  expectFlags(weakened(), removed, [], { tool: alone })
})

const grafted = weakened()
writeFileSync(path.join(grafted.dir, '.git/info/grafts'), `${grafted.head}\n`)
unreadable('grafts in the repository', args(grafted), /grafts override/)
unreadable('GIT_GRAFT_FILE', args(weakened()), /grafts override/, { env: { GIT_GRAFT_FILE: '/dev/null' } })
const good = weakened()
unreadable('a commit that is not there', args({ ...good, head: 'f'.repeat(40) }), /^git cat-file failed$/)
unreadable('an abbreviated id', args({ ...good, head: good.head.slice(0, 12) }), /full commit ids/)
unreadable('a blob for a commit', args({ ...good, head: git(good.dir, 'rev-parse', `${good.head}:test-a.sh`) }), /is not a commit/)
const orphan = weakened()
unreadable('no merge base', args({ ...orphan, head: git(orphan.dir, 'commit-tree', '-m', 'o', `${orphan.head}^{tree}`) }), /^git merge-base failed$/)
const crossed = weakened()
const merge = (...parents) => git(crossed.dir, 'commit-tree', '-m', 'm', `${crossed.base}^{tree}`, ...parents.flatMap((parent) => ['-p', parent]))
const [left, right] = [merge(crossed.base), git(crossed.dir, 'commit-tree', '-m', 'r', `${crossed.head}^{tree}`, '-p', crossed.base)]
unreadable('two merge bases', args({ ...crossed, base: merge(left, right), head: merge(right, left) }), /more than one merge base/)
for (const [name, revision] of [['base', 'base'], ['head', 'head']]) {
  const broken = weakened()
  const id = git(broken.dir, 'rev-parse', `${broken[revision]}:test-a.sh`)
  unlinkSync(path.join(broken.dir, '.git/objects', id.slice(0, 2), id.slice(2)))
  unreadable(`a missing ${name} object`, args(broken), /is missing/)
}
unreadable('no arguments', [], /full commit ids/)
unreadable('an argument without a value', ['--base'], /^usage:/)
unreadable('a repeated argument', [...args(good), '--base', good.base], /^usage:/)
unreadable('an unknown argument', [...args(good), '--nope', 'x'], /^usage:/)
unreadable('not a repository', args({ ...good, dir: scratch }), /^git rev-parse failed$/)

flags('a binary test file', { 'test-a.sh': one }, { 'test-a.sh': `${one}\0\n` }, [], ['test-a.sh binary'])
flags('a file too large to judge', { 'test-a.sh': two }, { 'test-a.sh': 'x'.repeat(4 * 1024 * 1024 + 1) }, [], ['test-a.sh too-large'])
check('a test replaced by a link', () => {
  const target = repo({ 'test-a.sh': one })
  unlinkSync(path.join(target.dir, 'test-a.sh'))
  symlinkSync('/dev/null', path.join(target.dir, 'test-a.sh'))
  target.head = commit(target.dir)
  expectFlags(target, ['assertion-removed test-a.sh -1 +0 base:1 head:'], ['test-a.sh symlink'])
})
check('a submodule', () => {
  const target = repo({ 'a.txt': 'a\n' })
  git(target.dir, 'update-index', '--add', '--cacheinfo', `160000,${target.base},vendor/x`)
  git(target.dir, 'commit', '-q', '-m', 'sub')
  target.head = git(target.dir, 'rev-parse', 'HEAD')
  expectFlags(target, [], ['vendor/x submodule'])
})

// ── Every kind the tool can report has a case ────────────────────────────────
check('every kind and config value is covered', () => {
  const { doc } = run(['--kinds'])
  assert.deepEqual([...seenKinds].sort(), [...doc.kinds].sort())
  assert.deepEqual([...seenConfigs].sort(), [...doc.configs].sort())
})

console.log(`test-gate-guard: ${passed} passed, ${failed} failed`)
process.exitCode = failed === 0 && passed > 0 ? 0 : 1
JS
