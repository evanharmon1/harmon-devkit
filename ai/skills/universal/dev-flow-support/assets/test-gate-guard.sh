#!/usr/bin/env bash
# test-gate-guard.sh — fixture corpus for gate-guard.mjs. Every case builds its own
# repository in a temporary directory and reads no source-tree file, so the suite
# also runs from a vendored copy of the package.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
# Nor may Git settings handed down in the environment, as in scripts/test-worktree.sh.
count="${GIT_CONFIG_COUNT:-0}"
case "$count" in '' | *[!0-9]*) count=0 ;; esac
for ((i = 0; i < count; i++)); do unset "GIT_CONFIG_KEY_$i" "GIT_CONFIG_VALUE_$i"; done
unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
# A caller's Git settings must not shape the fixtures, and nothing inherited may
# point Git at another repository or object store.
while read -r name; do unset "$name"; done < <(git rev-parse --local-env-vars)
unset GIT_NAMESPACE
export GIT_CONFIG_SYSTEM=/dev/null

GATE_GUARD="$here/gate-guard.mjs" exec node --input-type=module <<'JS'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'

const TOOL = process.env.GATE_GUARD
const scratch = realpathSync(mkdtempSync(path.join(tmpdir(), 'gate-guard-test-')))
// Git looks no higher than the fixtures, so a TMPDIR inside a checkout changes nothing.
process.env.GIT_CEILING_DIRECTORIES = path.dirname(scratch)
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
  git(dir, 'add', '-A', '-f')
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
  assert.ok(result.stdout.trim(), `the tool printed nothing (exit ${result.status}): ${result.error?.message ?? result.stderr}`)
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
// GATE_GUARD_ONLY names the one check to run.
function check(name, body) {
  if (process.env.GATE_GUARD_ONLY && name !== process.env.GATE_GUARD_ONLY) return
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
// A skip or a marker counts where it lands, also when the same line left another file.
flags('a suppression moved to another file', { 'a.sh': '# shellcheck disable=SC1\nx\n', 'b.sh': 'y\n' }, { 'a.sh': 'x\n', 'b.sh': '# shellcheck disable=SC1\ny\n' }, ['suppression-added b.sh -0 +1 base: head:1'])
flags('a skip moved to another file', { 'a.spec.js': "it.skip('m', f)\n", 'b.spec.js': 'one()\n' }, { 'a.spec.js': 'two()\n', 'b.spec.js': "it.skip('m', f)\none()\n" }, ['skip-added b.spec.js -0 +1 base: head:1'])

// What sits one step beside a rule stays quiet: no rule is wider than it says.
const beside = ['x/.github/workflows/n.yml', '.github/ISSUE_TEMPLATE/n.yml', 'ci/.gitlab-ci.yml', '.gitlab-ci.yml.bak',
  'mylefthook.yml', 'lefthook.yml.bak', 'x/.pre-commit-config.yaml.bak', 'x/.husky/pre-commit', 'x/.claude/hooks/n.sh', 'x/.claude/settings.json', '.claude/settings.json.bak', 'x/.codex/config.toml', '.codex/config.toml.bak', 'x/.agents/hooks.json', '.agents/hooks.json.bak', 'x/.devcontainer/hooks/n', '.devcontainer/devcontainer.json',
  'x/.devflow.toml', '.devflow.toml.bak', 'x/agent-registry.json', 'x/.foreman.toml',
  'myjest.config.js', 'jest.config.js.bak', 'pytest.ini.orig', 'mypytest.ini', 'mypackage.json', 'package.json.bak', 'mysetup.cfg',
  'x.gitleaks.toml', '.gitleaks.toml.example', 'my.shellcheckrc', 'ruff.toml.bak', 'eslint.config.js.orig', 'my.gitattributes',
  'MyTaskfile.yml', 'Taskfile.yml.jinja', 'x/taskfiles/n.yml', 'Makefile.am', 'myMakefile', 'package-lock.json', 'Taskfile-old.yml', 'pytest.toml.bak']
// Deleted: no test by name, by folder or by language.
const deleted = ['tests/n.yml', 'tests/n.json', 'latests/n.sh', 'latest-n.sh', 'n.test.js.snap', 'n_test.pyc', 'n.spec.js.py', 'n.tftest.hcl.bak']
const markers = 'gitleaks:allowed\nmygitleaks:allow\nnosemgrepper\nmynosemgrep\n'
flags('near misses stay quiet',
  Object.fromEntries([...beside.map((file) => [file, `old ${file}\n`]), ...deleted.map((file) => [file, `gone ${file}\n`]), ['n.md', 'n\n']]),
  Object.fromEntries([...beside.map((file) => [file, `new ${file}\n`]), ...deleted.map((file) => [file, null]), ['n.md', markers]]),
  [])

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

// A moved assertion that also skips, suppresses or bounds: only the assertion follows the move.
const carried = (line) => [{ 'test-a.sh': `${line}\n`, 'test-b.sh': 'true\n' }, { 'test-a.sh': 'true\n', 'test-b.sh': `true\n${line}\n` }]
flags('a marker that moves with its assertion', ...carried('expect_ok "c" true # shellcheck disable=SC2001'), ['suppression-added test-b.sh -0 +1 base: head:2'])
flags('a skip that moves with its assertion', ...carried("it.skip('s', () => expect(s).toBe(1))"), ['skip-added test-b.sh -0 +1 base: head:2'])

// Text that arrives where it asserts nothing has not moved.
flags('a shell assertion that arrives as YAML data', { 'test-a.sh': two, 'a.yml': 'k: |\n' }, { 'test-a.sh': one, 'a.yml': 'k: |\n  expect_ok "two" true\n' }, ['assertion-removed test-a.sh -1 +0 base:2 head:'])
flags('a Terraform assert that arrives in JavaScript', { 'a.tftest.hcl': 'run "a" {\n  assert {\n  }\n}\n', 'a.js': 'x()\n' }, { 'a.tftest.hcl': 'run "a" {\n}\n', 'a.js': 'x()\nassert {\n' }, ['assertion-removed a.tftest.hcl -1 +0 base:2 head:'])
flags('an assertion moved between two languages that both read it', { 'test-h.sh': 'assert.equal(h, 1)\n', 'h.test.js': 'x()\n' }, { 'test-h.sh': 'true\n', 'h.test.js': 'x()\nassert.equal(h, 1)\n' }, [])
flags('a command dropped from an included Taskfile', { 'Taskfile.skills.yml': 'tasks:\n  verify:skills:\n    cmds:\n      - a\n      - b\n' }, { 'Taskfile.skills.yml': 'tasks:\n  verify:skills:\n    cmds:\n      - a\n' }, ['gate-config-edited Taskfile.skills.yml gate-entry -1 +0 base:5 head:'])
check('a moved submodule', () => {
  const target = repo({ 'a.txt': 'a\n' })
  const pinned = target.base
  const link = (file) => git(target.dir, 'update-index', '--add', '--cacheinfo', `160000,${pinned},${file}`)
  const record = () => {
    git(target.dir, 'commit', '-q', '-m', 'sub')
    return git(target.dir, 'rev-parse', 'HEAD')
  }
  link('vendor/x')
  target.base = record()
  git(target.dir, 'update-index', '--force-remove', 'vendor/x')
  link('lib/x')
  target.head = record()
  expectFlags(target, [], ['lib/x submodule', 'vendor/x submodule'])
})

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

// A gate entry is quiet only when every old line keeps its place and its owner.
const entry = 'tasks:\n  verify:\n    cmds:\n      - task: check\n      - task: test\n  other:\n    cmds:\n      - echo\n'
const entryFlag = (counts) => [`gate-config-edited Taskfile.yml gate-entry ${counts}`]
flags('gate command moved to another target', { 'Taskfile.yml': entry }, { 'Taskfile.yml': entry.replace('      - task: test\n', '') + '      - task: test\n' }, entryFlag('-0 +0 base: head:'))
flags('gate commands swapped', { 'Taskfile.yml': entry }, { 'Taskfile.yml': entry.replace('- task: check\n      - task: test', '- task: test\n      - task: check') }, entryFlag('-0 +0 base: head:'))
flags('target header inserted among the commands', { 'Taskfile.yml': entry }, { 'Taskfile.yml': entry.replace('      - task: test\n', '  later:\n    cmds:\n      - task: test\n') }, entryFlag('-0 +2 base: head:5,9'))
flags('comments and blank lines in a Taskfile', { 'Taskfile.yml': `# one\n${entry}` }, { 'Taskfile.yml': `# two\n\n${entry}` }, [])
flags('a comment in a Makefile', { 'Makefile': '# one\nverify:\n\tcheck\n' }, { 'Makefile': '# two\nverify:\n\tcheck\n' }, ['gate-config-edited Makefile gate-entry -1 +1 base:1 head:1'])
flags('gate entry renamed away', { 'Makefile': 'verify:\n\tcheck\n' }, { 'Makefile': null, 'Makefile.bak': 'verify:\n\tcheck\n' }, ['gate-config-edited Makefile gate-entry -2 +0 base:1,2 head:'])
flags('gate entry renamed away with no command in it', { 'Makefile': '# none\n' }, { 'Makefile': null }, ['gate-config-edited Makefile gate-entry -1 +0 base:1 head:'])

check('a renamed test that drops the executable bit', () => {
  const target = repo({ 'test-a.sh': 'expect_ok x\n' })
  chmodSync(path.join(target.dir, 'test-a.sh'), 0o755)
  target.base = commit(target.dir)
  git(target.dir, 'mv', 'test-a.sh', 'test-b.sh')
  chmodSync(path.join(target.dir, 'test-b.sh'), 0o644)
  target.head = commit(target.dir)
  expectFlags(target, ['assertion-removed test-a.sh deleted -0 +0 base: head:'])
})

// Under a target that was there, only a list entry is quiet.
const into = (lines) => entry.replace('      - task: test\n', `      - task: test\n${lines}`)
const grew = (name, lines, expected) => flags(name, { 'Taskfile.yml': entry }, { 'Taskfile.yml': into(lines) }, expected)
grew('a status on a target', '    status: ["true"]\n', entryFlag('-0 +1 base: head:6'))
grew('an error ignored on a target', '    ignore_error: true\n', ['skip-added Taskfile.yml -0 +1 base: head:6', ...entryFlag('-0 +1 base: head:6')])
grew('a platform limit on a target', '    platforms: [darwin]\n', entryFlag('-0 +1 base: head:6'))
grew('a setting under a step that was there', '        vars: {A: 1}\n', entryFlag('-0 +1 base: head:6'))
grew('a new step with its settings', '      - cmd: extra\n        silent: true\n', [])
grew('a new step written over two lines', '      -\n        task: extra\n', [])
flags('a new target, a new step and a new variable', { 'Taskfile.yml': `vars:\n  A: 1\n${entry}` }, { 'Taskfile.yml': `vars:\n  A: 1\n  B: 2\n${into('      - task: more\n')}  more:\n    status: [x]\n    cmds:\n      - echo\n` }, [])
flags('this repository\'s own wiring of the suite', { 'Taskfile.yml': 'tasks:\n  test:project:skills:\n    deps:\n      - test:render-dev-flow\n      - test:retro-run-report\n\n  test:agent-registry:\n    cmds:\n      - ./a\n' }, { 'Taskfile.yml': 'tasks:\n  test:project:skills:\n    deps:\n      - test:render-dev-flow\n      - test:gate-guard\n      - test:retro-run-report\n\n  test:gate-guard:\n    desc: Fixture corpus\n    cmds:\n      - ./ai/skills/universal/dev-flow-support/assets/test-gate-guard.sh\n\n  test:agent-registry:\n    cmds:\n      - ./a\n' }, [])
const rule = 'verify:\n\tcheck\n'
flags('a command added to a Makefile rule', { 'Makefile': rule }, { 'Makefile': `${rule}\techo\n` }, ['gate-config-edited Makefile gate-entry -0 +1 base: head:3'])
flags('a new Makefile rule and variable', { 'Makefile': rule }, { 'Makefile': `A = 1\n${rule}more:\n\techo\n` }, ['gate-config-edited Makefile gate-entry -0 +3 base: head:1,4,5'])
flags('a Makefile that starts ignoring errors', { 'Makefile': rule }, { 'Makefile': `${rule}.IGNORE: verify\n` }, ['gate-config-edited Makefile gate-entry -0 +1 base: head:3'])

// Nothing but list entries after the swap, so only the order can tell.
flags('the last two commands swapped', { 'Taskfile.yml': 'tasks:\n  a:\n    cmds:\n      - x\n      - y\n' }, { 'Taskfile.yml': 'tasks:\n  a:\n    cmds:\n      - y\n      - x\n' }, entryFlag('-0 +0 base: head:'))
flags('a deleted test script without extension', { 'tests/run': '#!/bin/sh\ntrue\n' }, { 'tests/run': null }, ['assertion-removed tests/run deleted -0 +0 base: head:'])

// Limits are judged in file order, before moved lines cancel.
const bounded = (seconds) => `expect_ok "t" timeout ${seconds}\n`
flags('two raises that look like a move', { 'a.sh': bounded(30), 'b.sh': bounded(60) }, { 'a.sh': bounded(60), 'b.sh': bounded(90) }, ['assertion-removed a.sh -1 +0 base:1 head:', 'limit-raised a.sh -1 +1 base:1 head:1', 'limit-raised b.sh -1 +1 base:1 head:1'])
const jobs = (a, b) => `one:\n  timeout-minutes: ${a}\ntwo:\n  timeout-minutes: ${b}\n`
flags('two limits lowered', { 'ci.yaml': jobs(60, 300) }, { 'ci.yaml': jobs(30, 180) }, [])
flags('the order in the file decides the pairs', { 'ci.yaml': jobs(60, 300) }, { 'ci.yaml': jobs(180, 30) }, ['limit-raised ci.yaml -1 +1 base:2 head:2'])
flags('one of two limits raised', { 'ci.yaml': jobs(60, 300) }, { 'ci.yaml': jobs(30, 600) }, ['limit-raised ci.yaml -1 +1 base:4 head:4'])

// A test stays one only if its name and its folder each keep their form.
flags('a test renamed to a helper in the tests', { 'tests/test_old.py': 'x = 1\n' }, { 'tests/test_old.py': null, 'tests/old.py': 'x = 1\n' }, ['assertion-removed tests/test_old.py deleted -0 +0 base: head:'])
flags('a test moved out of the test folder', { 'tests/test_old.py': 'x = 1\n' }, { 'tests/test_old.py': null, 'src/test_old.py': 'x = 1\n' }, ['assertion-removed tests/test_old.py deleted -0 +0 base: head:'])

flags('each side is judged by its own language', { 'bin/run': '#!/usr/bin/env bash\nexpect_ok one\n' }, { 'bin/run': '#!/usr/bin/env python3\nimport pytest\npytest.skip("x")  # noqa\n' }, ['assertion-removed bin/run -1 +0 base:2 head:', 'skip-added bin/run -0 +1 base: head:3', 'suppression-added bin/run -0 +1 base: head:3'])

const pkg = (scripts, deps) => `${JSON.stringify({ scripts, dependencies: deps }, null, 2)}\n`
flags('package.json scripts', { 'package.json': pkg({ test: 'jest' }, {}) }, { 'package.json': pkg({ test: 'true' }, {}) }, ['gate-config-edited package.json test-config -1 +1 base:3 head:3'])
flags('package.json dependencies only', { 'package.json': pkg({ test: 'jest' }, { a: '1' }) }, { 'package.json': pkg({ test: 'jest' }, { a: '2' }) }, [])
flags('package.json that cannot be parsed', { 'package.json': '{}\n' }, { 'package.json': '{\n' }, ['gate-config-edited package.json test-config -1 +1 base:1 head:1'])
const timed = (version, testTimeout) => `${JSON.stringify({ jest: { testTimeout }, dependencies: { 'p-timeout': version } }, null, 2)}\n`
flags('a dependency with a limit word in its name', { 'package.json': timed('6.1.2', 5000) }, { 'package.json': timed('7.0.0', 5000) }, [])
flags('a limit raised in what steers a gate', { 'package.json': timed('6.1.2', 5000) }, { 'package.json': timed('6.1.2', 60000) }, ['gate-config-edited package.json test-config -1 +1 base:3 head:3'])
const py = (version, opts) => `[project]\nversion = "${version}"\n[tool.pytest.ini_options]\naddopts = "${opts}"\n`
flags('pyproject tool table', { 'pyproject.toml': py(1, '-q') }, { 'pyproject.toml': py(1, '-k none') }, ['gate-config-edited pyproject.toml test-config -1 +1 base:4 head:4'])
flags('pyproject header with a comma in its comment', { 'pyproject.toml': '[project]\n[tool.ruff] # lint, format\nselect = ["E"]\n' }, { 'pyproject.toml': '[project]\n[tool.ruff] # lint, format\nselect = []\n' }, ['gate-config-edited pyproject.toml test-config -1 +1 base:3 head:3'])
flags('pyproject project table only', { 'pyproject.toml': py(1, '-q') }, { 'pyproject.toml': py(2, '-q') }, [])
flags('pyproject that cannot be followed', { 'pyproject.toml': 'a = """x"""\n' }, { 'pyproject.toml': 'a = """y"""\n' }, ['gate-config-edited pyproject.toml test-config -1 +1 base:1 head:1'])

// ── What is not a flag ───────────────────────────────────────────────────────
flags('assertion moved to another file', { 'test-a.sh': two, 'test-b.sh': 'true\n' }, { 'test-a.sh': one, 'test-b.sh': 'true\nexpect_ok "two" true\n' }, [])
flags('assertion moved and re-indented', { 'test-a.sh': two, 'test-b.sh': 'true\n' }, { 'test-a.sh': one, 'test-b.sh': 'true\n  expect_ok "two"  true\n' }, [])
flags('assertion edited in place', { 'test-a.sh': two }, { 'test-a.sh': `${one}expect_ok "two still" true\n` }, [])
flags('pure rename of a test without a known assertion', { 'tests/old.sh': 'true\n' }, { 'tests/old.sh': null, 'tests/new.sh': 'true\n' }, ['assertion-removed tests/old.sh deleted -0 +0 base: head:'])
flags('pure rename of a file that is no test', { 'a.md': 'gitleaks:allow\n', 'run.sh': 'expect_ok x\n' }, { 'a.md': null, 'b.md': 'gitleaks:allow\n', 'run.sh': null, 'go.sh': 'expect_ok x\n' }, [])
flags('a script renamed away from its language', { 'run.sh': 'expect_ok x\n' }, { 'run.sh': null, 'run.txt': 'expect_ok x\n' }, ['assertion-removed run.sh -1 +0 base:1 head:'])
flags('a file renamed into the workflows', { 'docs/a.yml': 'on: push\n' }, { 'docs/a.yml': null, '.github/workflows/a.yml': 'on: push\n' }, ['gate-config-edited .github/workflows/a.yml workflow -0 +1 base: head:1'])
flags('a test renamed out of what pytest collects', { 'tests/test_login.py': 'x = 1\n' }, { 'tests/test_login.py': null, 'tests/test-login.py': 'x = 1\n' }, ['assertion-removed tests/test_login.py deleted -0 +0 base: head:'])
flags('a test script without extension renamed', { 'tests/run': '#!/bin/sh\ntrue\n' }, { 'tests/run': null, 'tests/run.bak': '#!/bin/sh\ntrue\n' }, ['assertion-removed tests/run deleted -0 +0 base: head:'])
flags('a renamed workflow', { '.github/workflows/a.yml': 'on: push\n' }, { '.github/workflows/a.yml': null, '.github/workflows/b.yml': 'on: push\n' }, ['gate-config-edited .github/workflows/a.yml workflow -1 +0 base:1 head:', 'gate-config-edited .github/workflows/b.yml workflow -0 +1 base: head:1'])
flags('workflow moved out of the workflows', { '.github/workflows/a.yml': 'on: push\n' }, { '.github/workflows/a.yml': null, 'docs/a.yml': 'on: push\n' }, ['gate-config-edited .github/workflows/a.yml workflow -1 +0 base:1 head:'])
flags('a renamed manifest that steers no gate', { 'a/package.json': '{}\n' }, { 'a/package.json': null, 'b/package.json': '{}\n' }, ['gate-config-edited a/package.json test-config -1 +0 base:1 head:'])
flags('test moved out of the tests', { 'test-a.sh': one }, { 'test-a.sh': null, 'old/a.sh': one }, ['assertion-removed test-a.sh deleted -0 +0 base: head:'])
const quoted = '# shellcheck disable=SC1090\nit.skip(x)\ntimeout: 60\n'
flags('markers quoted in Markdown and JSON', { 'a.md': 'timeout: 30\n', 'a.json': '{}\n' }, { 'a.md': quoted, 'a.json': '{"q": "# shellcheck disable=SC1090 it.skip("}\n' }, [])
flags('same marker on an edited line', { 'a.sh': 'x $a # shellcheck disable=SC2086\n' }, { 'a.sh': 'y $a # shellcheck disable=SC2086\n' }, [])
flags('SKIP printed by a script that is no test', { 'run.sh': 'true\n' }, { 'run.sh': 'echo "SKIP record"\ntrue\n' }, [])

flags('one arrived line cancels one removed line', { 'test-a.sh': 'expect_ok x\nexpect_ok x\n', 'test-b.sh': 'true\n' }, { 'test-a.sh': 'true\n', 'test-b.sh': 'true\nexpect_ok x\n' }, ['assertion-removed test-a.sh -1 +0 base:2 head:'])
flags('line numbers belong to their side', { 'test-a.sh': 'a\nexpect_ok p\nb\n' }, { 'test-a.sh': 'a\nb\nc\nd\n# shellcheck disable=SC1\n' }, ['assertion-removed test-a.sh -1 +0 base:2 head:', 'suppression-added test-a.sh -0 +1 base: head:5'])
flags('an assertion moved into Markdown is gone', { 'test-a.sh': two }, { 'test-a.sh': one, 'notes.md': 'expect_ok "two" true\n' }, ['assertion-removed test-a.sh -1 +0 base:2 head:'])
flags('a script that loses its shebang', { 'bin/test-run': '#!/usr/bin/env bash\nexpect_ok one\n' }, { 'bin/test-run': 'true\n' }, ['assertion-removed bin/test-run -1 +0 base:2 head:'])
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

const behind = weakened()
unreadable('a head already in the base', args({ ...behind, base: behind.head, head: behind.base }), /head is already in base/)
check('equal commits', () => expectFlags({ ...good, head: good.base }, []))
// A git that does `answer` in place of the read of the blobs.
const real = spawnSync('sh', ['-c', 'command -v git'], { encoding: 'utf8' }).stdout.trim()
function standIn(name, answer, reason) {
  check(name, () => {
    const bin = mkdtempSync(path.join(scratch, 'bin-'))
    writeFileSync(path.join(bin, 'git'), `#!/bin/sh\nfor a; do [ "$a" = --batch ] && { while read -r id; do ${answer}; done; exit 0; }; done\nexec "${real}" "$@"\n`, { mode: 0o755 })
    const { status, doc } = run(args(repo({}, { 'test-a.sh': one })), { env: { PATH: `${bin}:${process.env.PATH}` } })
    assert.deepEqual([status, doc.status], [2, 'indeterminate'])
    assert.match(doc.reason, reason)
  })
}
standIn('a killed git process is a failed read', 'kill -KILL $$', /^git cat-file failed$/)
standIn('a blob gone before the second read', 'echo "$id missing"', /is missing/)
standIn('a blob cut short', 'echo "$id blob 99"; echo short', /is missing/)
standIn('another object than the one asked for', 'echo "0000000000000000000000000000000000000000 blob 1"; echo x', /is missing/)
standIn('an object of another type', 'echo "$id tree 1"; echo x', /is missing/)

flags('a binary test file', { 'test-a.sh': one }, { 'test-a.sh': `${one}\0\n` }, [], ['test-a.sh binary'])
flags('a file too large to judge', { 'test-a.sh': two }, { 'test-a.sh': 'x'.repeat(4 * 1024 * 1024 + 1) }, [], ['test-a.sh too-large'])
flags('a large file of any kind', { 'a.md': 'a\n' }, { 'a.md': 'x'.repeat(4 * 1024 * 1024 + 1) }, [], ['a.md too-large'])
flags('a binary that is no code', { 'a.png': 'a\n' }, { 'a.png': 'a\0\n' }, [])
flags('a binary script without extension', { 'bin/run': '#!/bin/sh\n' }, { 'bin/run': '#!/bin/sh\n\0\n' }, [], ['bin/run binary'])
flags('a script without extension too large to judge', { 'bin/run': '#!/bin/sh\n' }, { 'bin/run': 'x'.repeat(4 * 1024 * 1024 + 1) }, [], ['bin/run too-large'])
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

// ── Every alternative of every pattern and path ─────────────────────────────
// A row is [path, old text, new text, ...the kinds it must raise]; null means no
// file on that side. One repository, one commit. A row with no kind must stay
// quiet. Keep the text of each row its own: identical lines count as moved.
const S = 'suppression-added'
const K = 'skip-added'
const A = 'assertion-removed'
const L = 'limit-raised'
const config = (name) => `gate-config-edited:${name}`
// A skip, a suppression or a lost assertion, told by one line.
const added = (kind, file, line, before = '') => [file, `${before}keep ${file}\n`, `${before}${line}\nkeep ${file}\n`, kind]
const lost = (file, line) => [file, `${line}\nkeep ${file}\n`, `keep ${file}\n`, A]
const kept = (file, line) => [file, `${line}\nkeep ${file}\n`, `keep ${file}\n`]
const edited = (file, name, ...more) => [file, `old ${file}\n`, `new ${file}\n`, config(name), ...more]
const limit = (file, before, after) => [file, `${before}\n`, `${after}\n`, L]
const json = (value) => `${JSON.stringify(value)}\n`
const manifest = (key) => [`z/${key}/package.json`, json({ [key]: 'a' }), json({ [key]: 'b' }), config('test-config')]

const rows = [
  // Extensions and shebangs name the language.
  ...['sh', 'bash', 'zsh'].map((ext) => added(S, `x/e.${ext}`, `# shellcheck disable=SC1${ext.length}0 ${ext}`)),
  added(K, 'x/e.mjs', "it.skip('mjs')"),
  added(K, 'x/e.tsx', "it.skip('tsx')"),
  added(S, 'x/e.py', 'a = 1  # noqa: E100'),
  added(S, 'x/e.yaml', '# yamllint disable-line rule:yaml'),
  added(S, 'x/e.yml', '# yamllint disable-line rule:yml'),
  added(S, 'x/e.tf', '# tflint-ignore: ext_tf'),
  added(S, 'x/e.hcl', '# tflint-ignore: ext_hcl'),
  limit('x/e.toml', 'timeout = 101', 'timeout = 102'),
  limit('x/e.json', '{"timeout": 103}', '{"timeout": 104}'),
  added(S, 'bin/bash', '# shellcheck disable=SC2001', '#!/usr/bin/env bash\n'),
  added(S, 'bin/sh', '# shellcheck disable=SC2002', '#!/bin/sh\n'),
  added(S, 'bin/zsh', '# shellcheck disable=SC2003', '#!/bin/zsh\n'),
  added(S, 'bin/python', 'b = 1  # noqa: E101', '#!/usr/bin/env python3\n'),
  added(K, 'bin/node', "it.skip('node')", '#!/usr/bin/env node\n'),

  // Test paths: a deleted test file is a lost assertion, with none to count.
  ...['test-c1.sh', 'y/test_c2.sh', 'y/c3_test.py', 'y/c4.test.js', 'y/c5.spec.js', 'y/c6.tftest.hcl', 'test/c7.sh', 'y/tests/c8.sh', 'y/__tests__/c9.js'].map((file) => [file, `echo ${file}\n`, null, A]),
  ['y/c10.sh', 'echo y/c10.sh\n', null],

  // Comments, and the case arm that only looks like one.
  lost('x/c1.sh', 'run || fail "c1"').with(2, '# run || fail "c1"\nkeep x/c1.sh\n'),
  lost('x/c2.js', 'assert.equal(c2)').with(2, '// assert.equal(c2)\nkeep x/c2.js\n'),
  lost('x/c3.js', 'assert.equal(c3)').with(2, '/* assert.equal(c3) */\nkeep x/c3.js\n'),
  lost('x/c4.js', 'assert.equal(c4)').with(2, ' * assert.equal(c4)\nkeep x/c4.js\n'),
  lost('x/c5.sh', '*) fail "c5" ;;'),

  // Assertions.
  lost('x/a1.js', 'assert(a1)'),
  lost('x/a2.js', 'expect(a2)'),
  lost('x/a3.py', 'assert a3'),
  lost('x/a4.py', 'self.assertEqual(a4)'),
  lost('x/a5.py', 'with pytest.raises(A5):'),
  lost('x/a6.sh', 'expect_a6 one'),
  lost('x/a7.sh', 'run7 || assert_a7 one'),
  lost('x/a8.sh', 'run8 && check_a8 one'),
  lost('x/a9.sh', 'run9; bad "a9"'),
  lost('x/a10.sh', 'a10) fail "a10"'),
  lost('x/a11.sh', 'run11 || { fail "a11"; }'),
  lost('x/a12.sh', 'if x12; then fail "a12"; fi'),
  lost('x/a13.sh', 'else fail "a13"'),
  lost('x/a14.sh', 'if expect_a14 one; then :; fi'),
  lost('x/a15.sh', '! check_a15 one'),
  kept('x/a16.sh', 'expect_a16() {'),
  kept('x/a17.sh', 'echo "${check_a17}"'),
  lost('x/a18.yml', '- ansible.builtin.assert:'),
  lost('x/a19.tf', 'assert {'),

  // JavaScript skips.
  ...['it.skip', 'test.only', 'describe.todo', 'context.fixme', 'suite.skipIf', 't.skip'].map((call, i) => added(K, `x/j${i}.js`, `${call}('j${i}')`)),
  added(K, 'x/j10.js', "xit('j10')"),
  added(K, 'x/j11.js', "xdescribe('j11')"),
  added(K, 'x/j12.js', "xtest('j12')"),
  added(K, 'x/j13.js', "fit('j13')"),
  kept('x/j14.js', 'keep14()').with(2, "model.fit('j14')\nkeep x/j14.js\n"),
  added(K, 'x/j15.js', 'this.skip()'),
  added(K, 'x/j16.js', "test('j16', { skip: true })"),
  added(K, 'x/j17.js', '  todo: true,'),
  added(K, 'x/j18.js', '  skip: "j18",'),

  // Python skips.
  ...['pytestmark = pytest.mark.skip(reason="p")', '@pytest.mark.skipif(p1)', '@pytest.mark.xfail', '@unittest.skip("p3")', '@unittest.skipIf(p4, "p4")', '@unittest.skipUnless(p5, "p5")', '@unittest.expectedFailure', 'pytest.skip("p7")', 'pytest.xfail("p8")', 'pytest.importorskip("p9")', 'self.skipTest("p10")'].map((line, i) => added(K, `x/p${i}.py`, line)),

  // Shell skips, in test files only.
  ...['skip "s0"', 'x1 || skip_case "s1"', 'x2 && skip_test "s2"', 'x3; skip "s3"', 's4) skip "s4"', 'if y5; then skip "s5"; fi', 'echo "SKIP: s6"', "printf 'skipped: s7'", 'echo "skipping s8"'].map((line, i) => added(K, `x/test-s${i}.sh`, line)),
  ['x/run.sh', 'keep run\n', 'echo "SKIP record"\nkeep run\n'],

  // YAML skips, in any case.
  ...['continue-on-error: true', 'if: false', 'if: ${{ false }}', 'ignore_errors: yes', 'ignore_unreachable: True', 'failed_when: False', 'ignore_error: TRUE'].map((line, i) => added(K, `y/k${i}.yml`, line)),

  // Suppressions. A widened rule list is a new suppression.
  ...[['// eslint-disable-next-line a', '// eslint-disable-next-line a, b'], ['// eslint-disable-line c', '// eslint-disable-line c, d']].map(([before, after], i) => [`x/w${i}.js`, `${before}\n`, `${after}\n`, S]),
  ...['// @ts-ignore', '// @ts-expect-error', '// @ts-nocheck', '/* c8 ignore next */', '/* istanbul ignore next */', '/* v8 ignore next */', '// biome-ignore lint: m', '// prettier-ignore'].map((line, i) => added(S, `x/m${i}.ts`, line)),
  ...['c = 1  # ruff: noqa', 'd = 1  # noqa: E102', 'e = 1  # nosec', 'f = 1  # type: ignore', '# pylint: disable=g', '# pylint: disable-next=h', 'i = 1  # pragma: no cover'].map((line, i) => added(S, `x/n${i}.py`, line)),
  ['x/two.py', 'j = 1  # noqa\n', 'j = 1  # noqa  # nosec\n', S],
  ['y/w1.yml', '# yamllint disable-line rule:a\n', '# yamllint disable-line rule:a rule:b\n', S],
  ['y/w2.yml', '# yamllint disable-file rule:c\n', '# yamllint disable-file rule:c rule:d\n', S],
  added(S, 'y/o1.yml', 'run: o1 # shellcheck disable=SC3001'),
  added(S, 'y/o2.yml', 'name: o2 # noqa name[o2]'),
  ...['# tfsec:ignore:q0', '# trivy:ignore:q1', '# checkov:skip=q2'].map((line, i) => added(S, `x/q${i}.tf`, line)),
  ['x/r1.py', 'r = 1  # nosemgrep: rule-a\n', 'r = 1  # nosemgrep\n', S],
  ['x/r2.js', 'r2() // nosemgrep: rule-b\n', 'r2() // nosemgrep: rule-b, rule-c\n', S],
  added(S, 'x/z.md', 'token = md # gitleaks:allow'),
  added(S, 'x/z.json', '{"token": "json // nosemgrep"}'),
  added(S, 'x/leaked.env', 'TOKEN=env # gitleaks:allow'),
  added(S, 'x/Dockerfile', 'ENV TOKEN=docker # gitleaks:allow'),

  // Limits: the words that name one, the units, and what follows.
  ...['a_timeout: 10', 'deadline: 11', 'maxwait: 12', 'elapsed -lt 13', 'seconds: 14', 'minutes: 15', 'x_sec: 16', 'y_secs: 17', 'z-ms: 18', 'a_min: 19', 'b_mins: 20'].map((line, i) => limit(`y/l${i}.yml`, line, line.replace(/\d+$/, (n) => Number(n) + 100))),
  limit('y/u1.yml', 'timeout: 2000ms', 'timeout: 3s'),
  limit('y/u2.yml', 'timeout: 90s', 'timeout: 2m'),
  limit('y/u3.yml', 'timeout: 90m', 'timeout: 2h'),
  limit('x/u4.js', 'jest.setTimeout(5_000)', 'jest.setTimeout(10000)'),
  limit('y/u5.yml', 'timeout-minutes: 30', 'timeout-minutes: 90 # slow runners'),
  ['y/q1.yml', '# timeout: 21\n', '# timeout: 121\n'],
  ['y/q4.js', 'setTimeout(10_000)\n', 'setTimeout(5000)\n'],
  limit('x/g1.sh', 'timeout -k 10 90 g1', 'timeout -k 10 120 g1'),
  limit('x/g2.sh', 'timeout --kill-after=10 90 g2', 'timeout --kill-after=10 120 g2'),
  limit('x/g3.sh', 'timeout --kill-after 2s 20s g3', 'timeout --kill-after 2s 40s g3'),
  ['x/g4.sh', 'timeout -k 10 90 g4\n', 'timeout -k 20 90 g4\n'],
  edited('.pytest.ini', 'test-config'),
  ['x/b1.py', 'b1 = 1  # nosec B101\n', 'b1 = 1  # nosec B101, B102\n', S],
  ['x/b2.py', 'b2 = 1  # nosec B103\n', 'b2 = 1  # nosec\n', S],
  ['x/b3.py', 'b3 = 1  # nosec B104\n', 'b3 = 1  # nosec B104 B105\n', S],
  ['x/b4.py', 'b4 = 1  # nosec: B106\n', 'b4 = 1  # nosec: B106, B107\n', S],
  limit('x/mypackage.json', '{"timeout": 31}', '{"timeout": 32}'),
  limit('x/pyproject.toml.yml', 'timeout: 41', 'timeout: 42'),
  edited('pytest.toml', 'test-config'),
  edited('z/.pytest.toml', 'test-config'),
  edited('z/Taskfile.skills.yml', 'gate-entry'),
  limit('x/d1.sh', 'timeout 18h d1', 'timeout 1d d1'),
  ['x/d2.sh', 'timeout 1d d2\n', 'timeout 18h d2\n'],
  limit('x/g9.sh', '"$timeout_bin" -k 1 60 g9', '"$timeout_bin" -k 1 600 g9'),
  limit('x/g10.sh', '"${TIMEOUT_BIN}" -k 1 70 g10', '"${TIMEOUT_BIN}" -k 1 700 g10'),
  ['x/g11.sh', '"$timeout_bin" -k 1 80 g11\n', '"$timeout_bin" -k 5 80 g11\n'],
  ['x/t3.tf', '#tfsec:ignore:aws-a\n', '#tfsec:ignore:aws-a #tfsec:ignore:aws-b\n', S],
  ['z/m1/package.json', json({ dependencies: { 'p-timeout': '6' } }), json({ dependencies: { 'p-timeout': '7' } })],
  ['z/m2/pyproject.toml', '[project]\ndependencies = ["p-timeout>=6"]\n', '[project]\ndependencies = ["p-timeout>=7"]\n'],
  ['package.json', json({ dependencies: { 'p-timeout': '8' } }), json({ dependencies: { 'p-timeout': '9' } })],
  ['y/q5.yml', 'a_timeout: 22\n', 'b_timeout: 122\n'],
  limit('y/u6.js', 'run({ interval_ms: 100, timeout_ms: 200 })', 'run({ interval_ms: 100, timeout_ms: 900 })'),
  ['x/q2.sh', 'timeout 5 ./worker-v1\n', 'timeout 5 ./worker-v2\n'],
  ['x/q3.sh', 'timeout 6 run --lines 8\n', 'timeout 6 run --lines 80\n'],

  // Configuration, one row for each way to name it.
  edited('.github/workflows/w.yml', 'workflow'),
  edited('.github/actions/a/action.yml', 'workflow'),
  edited('.gitlab-ci.yml', 'workflow'),
  ...['lefthook.yml', 'z/lefthook-local.toml', 'z/.lefthook.json', 'z/lefthook.yaml', '.pre-commit-config.yaml', '.husky/pre-push', '.claude/hooks/h.sh', '.claude/settings.json', '.claude/settings.local.json', '.codex/hooks.json', '.codex/config.toml', '.agents/hooks.json', '.devcontainer/config/claude-hooks/h.sh', '.devcontainer/config/a-settings.json'].map((file) => edited(file, 'hook')),
  ['src/hooks/useThing.js', 'old thing\n', 'new thing\n'],
  ...['.devflow.toml', 'agent-registry.json', '.foreman.toml'].map((file) => edited(file, 'policy')),
  ...['jest.config.js', 'z/vitest.config.ts', 'z/vite.config.mjs', 'z/playwright.e2e.config.json', 'pytest.ini', 'tox.ini', 'setup.cfg', 'conftest.py', '.mocharc.yml'].map((file) => edited(file, 'test-config')),
  ...['scripts', 'jest', 'mocha', 'eslintConfig', 'lint-staged'].map(manifest),
  ['z/q1/pyproject.toml', '[tool.a]\nx = 1\n', '[tool.a]\nx = 2\n', config('test-config')],
  ['z/q2/pyproject.toml', '[tool]\ny = 1\n', '[tool]\ny = 2\n', config('test-config')],
  // What a pyproject.toml can hide a tool table behind, and what is no tool table.
  ['z/q3/pyproject.toml', 'a = """q3"""\n', 'a = """q3 new"""\n', config('test-config')],
  ['z/q4/pyproject.toml', "a = '''q4'''\n", "a = '''q4 new'''\n", config('test-config')],
  ['z/q5/pyproject.toml', '[project]\n[tool.c] # lint, format\nz = 1\n', '[project]\n[tool.c] # lint, format\nz = 2\n', config('test-config')],
  ['z/q6/pyproject.toml', '[ "tool" . d ]\nq = 1\n', '[ "tool" . d ]\nq = 2\n', config('test-config')],
  ['z/q7/pyproject.toml', 'tool.e.f = 1\n', 'tool.e.f = 2\n', config('test-config')],
  ['z/q8/pyproject.toml', '[project]\nversion = "q8"\n', '[project]\nversion = "q8 new"\n'],
  ['z/q9/pyproject.toml', 'tool.pytest.ini_options.testpaths = [\n  "q9",\n  "integration",\n]\n', 'tool.pytest.ini_options.testpaths = [\n  "q9",\n]\n', config('test-config')],
  ['z/q10/pyproject.toml', '[tool.x]\nm = [\n  ["q10"]\n]\ny = 10\n', '[tool.x]\nm = [\n  ["q10"]\n]\ny = 110\n', config('test-config')],
  ['z/q11/pyproject.toml', '[project]\nd = "["\n[tool.a]\ny = 11\n', '[project]\nd = "["\n[tool.a]\ny = 111\n', config('test-config')],
  ['z/q12/pyproject.toml', "[project]\nd = '['\n[tool.a]\ny = 12\n", "[project]\nd = '['\n[tool.a]\ny = 112\n", config('test-config')],
  ['z/q13/pyproject.toml', '[project]\n# see [13\n[tool.b]\ny = 13\n', '[project]\n# see [13\n[tool.b]\ny = 113\n', config('test-config')],
  ['z/q14/pyproject.toml', '[project]\nd = "[\\""\n[tool.c]\ny = 14\n', '[project]\nd = "[\\""\n[tool.c]\ny = 114\n', config('test-config')],
  ['z/q16/pyproject.toml', '[project] # core, meta\nversion = "q16"\n', '[project] # core, meta\nversion = "q16 new"\n'],
  // What a gate entry may gain quietly, and what it may not.
  ['z/g5/Taskfile.yml', 'tasks:\n  g5:\n    cmds:\n      - a\n', 'tasks:\n  g5:\n    cmds:\n      - a\n      - b\n'],
  ['z/g6/Taskfile.yml', 'tasks:\n  g6:\n    cmds:\n      - a\n', 'tasks:\n  g6:\n    status: [x]\n    cmds:\n      - a\n', config('gate-entry')],
  ['z/g7/Makefile', 'g7:\n\ttrue\n', 'g7:\n\ttrue\n.IGNORE: g7\n', config('gate-entry')],
  ['z/g8/Makefile', 'g8:\n\ttrue\n', 'g8:\n\ttrue\nG8 = 1\n', config('gate-entry')],
  ['z/q15/pyproject.toml', '[project]\nx = [\n  "q15",\n]\n', '[project]\nx = [\n  "q15 new",\n]\n'],
  ...['.gitleaks.toml', '.gitleaksignore', '.semgrepignore', 'eslint.config.js', '.eslintrc.json', 'commitlint.config.mjs', 'tsconfig.base.json', 'ruff.toml', 'z/.shellcheckrc', '.yamllint.yml', '.ansible-lint', '.tflint.hcl', '.markdownlint.json', '.gitattributes'].map((file) => edited(file, 'scanner-config')),
  ...['Taskfile.yml', 'z/taskfile.yaml', 'Makefile', 'taskfiles/t.yml'].map((file) => edited(file, 'gate-entry')),
]

check('every alternative of every pattern and path', () => {
  const side = (at) => Object.fromEntries(rows.filter((row) => row[at] !== null).map((row) => [row[0], row[at]]))
  const after = { ...Object.fromEntries(rows.filter((row) => row[2] === null).map((row) => [row[0], null])), ...side(2) }
  const { status, doc } = guard(repo(side(1), after))
  assert.equal(status, 0, JSON.stringify(doc))
  assert.deepEqual([doc.status, doc.unscanned], ['complete', []])
  const got = doc.flags.map((flag) => `${flag.path} ${flag.kind}${flag.config ? `:${flag.config}` : ''}`)
  assert.deepEqual(got.sort(), rows.flatMap(([file, , , ...kinds]) => kinds.map((kind) => `${file} ${kind}`)).sort())
})

// ── Every kind the tool can report has a case ────────────────────────────────
check('a tool that prints nothing is named', () => {
  const silent = path.join(scratch, 'silent.mjs')
  writeFileSync(silent, "process.stderr.write('boom'); process.exit(3)\n")
  assert.throws(() => run([], { tool: silent }), /the tool printed nothing \(exit 3\): boom/)
})
check('every kind and config value is covered', () => {
  const { doc } = run(['--kinds'])
  assert.deepEqual([...seenKinds].sort(), [...doc.kinds].sort())
  assert.deepEqual([...seenConfigs].sort(), [...doc.configs].sort())
})

console.log(`test-gate-guard: ${passed} passed, ${failed} failed`)
process.exitCode = failed === 0 && passed > 0 ? 0 : 1
JS
