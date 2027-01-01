#!/usr/bin/env bash
# Exercise the composed lane provisioning command in disposable repositories.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/provision-lane-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
# Git reports every root symlink-resolved (macOS /var is /private/var), and the expected paths
# below are built from this one, so spell the fixture root the same way.
tmp="$(cd "$tmp" && pwd -P)"

source_root="$(git -C "$asset_dir" rev-parse --show-toplevel)"
# Execute tools from a current, isolated Git root, independent of the outer branch.
tool_root="${tmp}/tool-root"
mkdir -p "$tool_root"
cp -R "${source_root}/ai" "$tool_root/ai"
cp "${source_root}/.devflow.toml" "${source_root}/agent-registry.json" "${source_root}/.gitleaks.toml" "$tool_root/"
# The round broker's closure needs the secret scanner (#2102 catch-up push).
mkdir -p "$tool_root/scripts"
cp "${source_root}/scripts/gitleaks-scan.sh" "${source_root}/scripts/summarize-gitleaks.mjs" "$tool_root/scripts/"
cp "$source_root/scripts/worktree-rm.sh" "$source_root/scripts/worktree-lock.sh" "$tmp/"
git init -q -b main "$tool_root"
git -C "$tool_root" add ai scripts .devflow.toml .gitleaks.toml agent-registry.json
git -C "$tool_root" -c user.name=test -c user.email=test@example.test commit -qm 'controlled executing tools'
git -C "$tool_root" update-ref refs/remotes/origin/main HEAD
git -C "$tool_root" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
asset_dir="$tool_root/ai/skills/universal/orchestrate/assets"

node --input-type=module - "$asset_dir" "$tmp" <<'NODE'
import assert from 'node:assert/strict'
import { execFileSync, spawn, spawnSync } from 'node:child_process'
import { appendFileSync, cpSync, chmodSync, existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { createHash } from 'node:crypto'

const [assets, temporary] = process.argv.slice(2)
delete process.env.PROVISION_REMOVAL
process.env.DEVFLOW_GATE_DIR = join(temporary, 'gate directory')
mkdirSync(process.env.DEVFLOW_GATE_DIR)
chmodSync(process.env.DEVFLOW_GATE_DIR, 0o1777)
const pool = process.env.DEVFLOW_GATE_DIR
const slots = () => readdirSync(pool).filter(file => /^lane-\d+\.json$/.test(file))
// Imported CLI guards expect argv[1] to name a real path, unlike stdin's '-'.
process.argv[1] = temporary
const support = resolve(assets, '../../dev-flow-support/assets')
const writer = join(support, 'run-record.mjs')
const validator = join(support, 'validate-result-schemas.mjs')
const command = join(assets, 'provision-lane.mjs')
const { chainDigest, planPolicy } = await import(writer)
const { buildBriefValues, renderBrief, assertDisjointFences } = await import(join(assets, 'lane-brief-values.mjs'))
const { resolvePolicy, validateResolvedPolicy } = await import(join(support, 'devflow-policy.mjs'))
const { parseToml } = await import(join(support, 'lib/toml-lite.mjs'))
const policySource = readFileSync(resolve(assets, '../../../../../.devflow.toml'), 'utf8')
const resolvedPolicy = resolvePolicy(parseToml(policySource), { rigor: 'thorough', rigorSource: 'operator', tierOverrides: { implementer: 'frontier' } })
for (const ceiling of [{ max_tokens: 100 }, { max_usd: 1 }]) {
  const configured = parseToml(policySource)
  configured.rigor.thorough.spend = 'fixture'
  configured.spend = { fixture: ceiling }
  assert.doesNotThrow(() => validateResolvedPolicy(resolvePolicy(configured, { rigor: 'thorough' })))
}
// Live GitHub state is a controlled external boundary in these disposable repos.
const bin = join(temporary, 'bin')
mkdirSync(bin)
const gh = join(bin, 'gh')
writeFileSync(gh, `#!/usr/bin/env node
const fs = require('node:fs')
const path = require('node:path')
let cwd = process.cwd()
while (!fs.existsSync(path.join(cwd, '.git'))) cwd = path.dirname(cwd)
const file = path.join(cwd, 'github.json')
const states = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file)) : {}
if (process.env.PROVISION_EVIDENCE_FIXTURE) {
  const file = process.env.PROVISION_EVIDENCE_FIXTURE
  const d = JSON.parse(fs.readFileSync(file))
  const a = process.argv.slice(2)
  if (a[0] === 'repo') console.log('https://github.com/owner/b')
  else if (a[1] === 'user') console.log(JSON.stringify({ id: 1, login: 'owner' }))
  else if (a.includes('-F')) {
    const body = fs.readFileSync(a[a.indexOf('-F') + 1].slice(6), 'utf8')
    d.push({ id: 77, user: { id: 1, login: 'owner' }, body })
    fs.writeFileSync(file, JSON.stringify(d))
    console.log(JSON.stringify(d.at(-1)))
  } else console.log(JSON.stringify(d))
  process.exit(0)
}
const [kind, operation, url] = process.argv.slice(2)
if (kind === 'issue' && process.env.PROVISION_REMOVAL && !fs.existsSync(process.env.PROVISION_REMOVAL)) {
  // Capacity is read after the lease is assigned but before the brief exists.
  const script = path.join(path.dirname(process.env.PROVISION_REMOVAL), 'worktree-rm.sh')
  const removal = require('node:child_process').spawnSync('bash', [script, 'race', '--force'], { cwd, encoding: 'utf8' })
  fs.writeFileSync(process.env.PROVISION_REMOVAL, JSON.stringify({ status: removal.status, stderr: removal.stderr }))
}
// The round broker's forge-permission preflight (#2102 catch-up push).
if (process.argv.includes('.permissions.push')) { console.log('true'); process.exit(0) }
if (process.env.PROVISION_RELEASE_UNCLAIMED === '1' && process.argv[2] === 'api') {
  const endpoint = process.argv.slice(2).find((arg) => arg.startsWith('repos/owner/repo/issues/1'))
  if (endpoint === 'repos/owner/repo/issues/1') console.log(JSON.stringify({ state: 'open', labels: [], assignees: [] }))
  else if (endpoint === 'repos/owner/repo/issues/1/timeline' || endpoint === 'repos/owner/repo/issues/1/comments') console.log('[]')
  else process.exit(2)
  process.exit(0)
}
if (kind === 'label' && operation === 'list') { console.log('[]'); process.exit(0) }
if (states[url] === 'unavailable') process.exit(1)
console.log(JSON.stringify(states[url] ?? (kind === 'issue' ? { state: 'OPEN', labels: [{ name: 'claim:gpt' }] } : { state: 'OPEN', headRefOid: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', labels: [] })))
`)
chmodSync(gh, 0o755)
const gateStub = join(bin, 'readiness-gate.sh')
writeFileSync(gateStub, '#!/usr/bin/env bash\nprintf \'{"status":"fingerprint","fingerprint":"provision-gate"}\\n\'\n')
chmodSync(gateStub, 0o755)
process.env.PLAN_REVISE_READINESS_GATE = gateStub
process.env.PATH = bin + ':' + process.env.PATH
const at = new Date().toISOString().replace(/\.\d{3}Z$/, 'Z')
const policy = {
  rigor: 'thorough', rigor_source: 'explicit operator input (fixture maintainer)',
  caps: { challenge: 4, review: 4, integration: 5, remediation: 5, min_rounds: 1, wall_clock_min: 60 },
  breadth: { max_agent_runs: 12, max_parallel_agents: 4 },
  strategy: 'plan', strategy_source: 'default_strategy',
  role_tiers: { orchestrator: 'apex', implementer: 'frontier', challenger: 'apex', reviewer: 'frontier', integrator: 'economy' },
  operator_pins: ['maintainer fixture pin'],
}
function git(repo, ...args) {
  return execFileSync('git', args, { cwd: repo, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
}
function upstreamMerge(repo, branch) {
  try { return git(repo, 'config', '--get', `branch.${branch}.merge`) } catch { return '' }
}
// The stage-advance binding (harmon-devkit#958) for a fixture walk's
// transition out of an open confidence stage: the run.json digest and the
// generation of the run branch's active pointer.
const ADVANCE_FROM = { review: 'challenge', security: 'review' }
function advanceBinding(repo, runId, from) {
  if (from === undefined) return []
  const runs = join(git(repo, 'rev-parse', '--path-format=absolute', '--git-common-dir'), 'dev-flow-v2', 'runs', runId)
  const { branch } = JSON.parse(readFileSync(join(runs, 'branch.json'), 'utf8'))
  const pointer = JSON.parse(readFileSync(join(runs, '..', '..', 'active', `${createHash('sha256').update(branch, 'utf8').digest('hex')}.json`), 'utf8'))
  return ['--from-stage', from, '--record-digest', `sha256:${createHash('sha256').update(readFileSync(join(runs, 'run.json'))).digest('hex')}`,
    '--generation', String(pointer.generation)]
}
function node(repo, file, args) {
  return execFileSync(process.execPath, [file, ...args], { cwd: repo, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
}
function snapshot(root) {
  const entries = []
  const walk = (dir, prefix = '') => {
    if (!existsSync(dir)) return
    for (const entry of readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
      const name = `${prefix}${entry.name}`
      entries.push(entry.isDirectory() ? `${name}/` : `${name}:${readFileSync(join(dir, entry.name)).toString('base64')}`)
      if (entry.isDirectory()) walk(join(dir, entry.name), `${name}/`)
    }
  }
  walk(root)
  return entries
}
let serial = 0
function fixture(maxInFlight, parallel = 4, conductor, extraFence = [], originalFence, issueOneUrl, waveless = false, limits, laneRigor) {
  const selectedPolicy = structuredClone(policy)
  selectedPolicy.breadth.max_parallel_agents = parallel
  if (maxInFlight !== undefined) selectedPolicy.breadth.max_in_flight = maxInFlight
  const repo = join(temporary, `repo-${++serial}`)
  mkdirSync(repo)
  git(repo, 'init', '-q', '-b', 'lane-one')
  if (conductor) git(repo, 'remote', 'add', 'origin', `https://github.com/${conductor}.git`)
  writeFileSync(join(repo, 'agent-registry.json'), JSON.stringify({ ...JSON.parse(readFileSync(resolve(assets, '../../../../../agent-registry.json'), 'utf8')), trusted_orchestrator_actor_ids: [1] }))
  mkdirSync(join(repo, 'src'))
  writeFileSync(join(repo, 'src/one'), 'fixture surface\n')
  writeFileSync(join(repo, 'src/two'), 'fixture surface\n')
  git(repo, 'add', 'agent-registry.json', 'src')
  git(repo, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qm', 'fixture')
  const base = git(repo, 'rev-parse', 'HEAD')
  git(repo, 'update-ref', 'refs/remotes/origin/main', base)
  git(repo, 'symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main')
  const root = join(repo, '.git/dev-flow-v2')
  const token = node(repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--issues', '1'])
  const lane = { lane: 'l1', issue: 1, ...(waveless ? {} : { wave: 1 }), branch: 'lane-one', run_id: 'run-one',
    fence: originalFence ?? [{ path: 'src/one', note: 'owned section' }, ...extraFence], expansions: [] }
  let laneResolved
  if (limits) {
    writeFileSync(join(repo, '.devflow.toml'), policySource)
    writeFileSync(join(repo, 'answers.json'), JSON.stringify({ mode: 'customize', answers: limits }))
    const intake = (cmd) => JSON.parse(node(repo, join(assets, 'intake.mjs'), [cmd, '--answers', 'answers.json']))
    const effective = JSON.parse(node(repo, join(support, 'devflow-policy.mjs'), ['resolve', '--policy', '.devflow.toml',
      '--registry', join(repo, 'agent-registry.json'), '--task-targets', join(support, '../../../../schemas/fixtures/devflow-conformance/task-targets.json'), '--json', ...intake('args')]))
    selectedPolicy.breadth = planPolicy(effective).breadth
    if (laneRigor) laneResolved = JSON.parse(node(repo, join(support, 'devflow-policy.mjs'), ['resolve', '--policy', '.devflow.toml',
      '--rigor', laneRigor, '--registry', join(repo, 'agent-registry.json'), '--task-targets', join(support, '../../../../schemas/fixtures/devflow-conformance/task-targets.json'), '--json', ...intake('args')]))
    selectedPolicy.operator_pins = intake('pins')
    parallel = selectedPolicy.breadth.max_parallel_agents
  }
  const plan = {
    ...(conductor ? { repo: conductor } : {}), base_sha: base, policy: selectedPolicy,
    lane_profiles: [{ lane: 'l1', policy: { ...selectedPolicy, caps: { ...selectedPolicy.caps, wall_clock_min: 90 } } }],
    dispatcher: { kind: 'interactive', parallel_cap: parallel, foreman_max_parallel: null },
    issues: [{ number: 1, title: 'Support {{branch}} and `quotes`', url: issueOneUrl ?? (conductor ? `https://github.com/${conductor}/issues/1` : 'https://example.test/issues/1'), verdict: 'valid', candidate_files: ['src/one'], blocked_by: [] }],
    overlaps: [], ...(waveless ? {} : { waves: [{ number: 1, issues: [1] }] }), lanes: [lane],
  }
  if (laneResolved) plan.lane_profiles[0].policy = planPolicy(laneResolved, { operatorPins: selectedPolicy.operator_pins })
  const facts = {
    worktree_path: repo, harness: 'codex-cli', harness_text: 'Codex CLI', effort: 'high',
    codex_model_id: 'fixture-model', codex_launch_flags: '-s workspace-write', scratch_dir: temporary,
    repo_tier: 'heavy', gate_bounds_override: 'None.', gate_commands: 'task check; task security',
    git_sandbox_note: 'Fixture only.', known_environmental_failure: 'None.', unit_kind: 'implementation',
    pr_title: 'feat(orchestrate): fixture', verified_facts_and_rulings: 'An inserted {{branch}} remains literal.',
    claim_handoff: { comment_id: 1, author_id: 1, updated_at: at, assignees: ['owner'], labels: [], branch: lane.branch },
  }
  const planFile = join(root, 'slates/s/plan.json')
  const factsFile = join(repo, 'facts.json')
  const policyFile = join(repo, 'resolved-policy.json')
  mkdirSync(join(root, 'slates/s'), { recursive: true })
  const revisions = []
  function publish(reason) {
    const seq = revisions.length
    const prev_digest = revisions.at(-1)?.digest ?? 'genesis'
    const content = { seq, at, reason: reason ?? `fixture revision ${seq}`, plan: structuredClone(plan) }
    revisions.push({ ...content, prev_digest, digest: chainDigest(content, prev_digest) })
    writeFileSync(planFile, JSON.stringify({ schema: 1, slate_id: 's', revisions }))
    execFileSync(process.execPath, [validator, 'plan', planFile], { cwd: repo, stdio: 'inherit' })
  }
  function saveFacts() { writeFileSync(factsFile, JSON.stringify(facts)) }
  publish()
  lane.expansions.push({ path: 'tests/one', at, reason: 'regression test' })
  publish(); saveFacts()
  const args = (name = 'l1') => {
    const profile = plan.lane_profiles?.find((entry) => entry.lane === name)?.policy ?? plan.policy
    const full = structuredClone(laneResolved ?? resolvedPolicy)
    full.rigor = { ...full.rigor, level: profile.rigor, source: 'operator' }
    full.rounds = { ...full.rounds, full_gate_runs: null, ...profile.caps }
    full.breadth = { ...full.breadth, ...profile.breadth, max_in_flight: profile.breadth.max_in_flight ?? profile.breadth.max_parallel_agents }
    full.strategy.name = profile.strategy
    for (const [role, tier] of Object.entries(profile.role_tiers)) full.roles[role].tier = tier
    writeFileSync(policyFile, JSON.stringify(full))
    return ['--slate', 's', '--session', 'owner', '--owner-token', token, '--lane', name,
      '--facts', factsFile, '--policy', policyFile, '--nonce', 'a1', '--at', at]
  }
  return { repo, root, token, lane, plan, facts, planFile, factsFile, policyFile, publish, saveFacts, args }
}
function refusal(f, pattern, file = command, args = f.args(), name = 'refusal') {
  const before = snapshot(f.root)
  const result = spawnSync(process.execPath, [file, ...args], { cwd: f.repo, encoding: 'utf8' })
  assert.equal(result.status, 1, `${name}: expected refusal, got ${result.status}: ${result.stderr}`)
  assert.match(result.stderr, pattern,
    `unexpected refusal output (stdout=${JSON.stringify(result.stdout)}, stderr=${JSON.stringify(result.stderr)}, error=${result.error}, signal=${result.signal})`)
  assert.deepEqual(snapshot(f.root), before, `${name}: refusal changed durable record tree`)
  assert.ok(f.token.length > 0, 'fixture owner token must be non-empty')
  assert.ok(!result.stdout.includes(f.token) && !result.stderr.includes(f.token), 'owner token leaked')
}

function laneEnvironment(result, tree) {
  const admin = git(tree, 'rev-parse', '--absolute-git-dir')
  assert.equal(dirname(result.lease_file), git(tree, 'rev-parse', '--path-format=absolute', '--git-common-dir'))
  assert.deepEqual(JSON.parse(readFileSync(result.lease_file)).environment, result.environment)
  assert.ok(!readdirSync(admin).some(file => file.startsWith('dev-flow-lane-') && file.endsWith('.env')))
  const env = result.environment
  const start = Number(env.DEVFLOW_PORT_START)
  const end = Number(env.DEVFLOW_PORT_END)
  assert.ok(Number.isInteger(start) && Number.isInteger(end) && 1024 <= start && start < end && end <= 65535)
  assert.match(env.DEVFLOW_SANDBOX, /^[a-z][a-z0-9-]+$/)
  const exported = JSON.parse(execFileSync('bash', ['-c', result.launcher + ' node -p "JSON.stringify(process.env)"'],
    { cwd: tree, env: { PATH: process.env.PATH, DEVFLOW_GATE_DIR: pool, DEVFLOW_PORT_START: 'wrong' } }))
  const brief = readFileSync(result.brief_path, 'utf8')
  assert.ok(brief.includes(result.launcher) && brief.includes('push-fix-round.sh'))
  assert.ok(!brief.includes('export DEVFLOW_PORT_START='))
  for (const key of ['DEVFLOW_PORT_START', 'DEVFLOW_PORT_END', 'DEVFLOW_SANDBOX']) assert.equal(exported[key], env[key])
  return { start, end, sandbox: env.DEVFLOW_SANDBOX }
}

{
  const home = join(temporary, 'lane home')
  const dir = join(temporary, 'host pool')
  const settings = join(home, '.config/dev-flow/machine.toml')
  mkdirSync(dirname(settings), { recursive: true })
  mkdirSync(dir)
  const env = { ...process.env, HOME: home }
  delete env.DEVFLOW_GATE_DIR
  delete env.DEVFLOW_GATE_PROBE_ROOT
  const lease = (cwd, extra = {}) => spawnSync(process.execPath, [command, 'lease', '.'],
    { cwd, env: { ...env, ...extra }, encoding: 'utf8' })
  const first = fixture().repo
  const second = fixture().repo
  const own = join(home, '.local/state/dev-flow/gates')
  writeFileSync(settings, 'gate_dir = ' + JSON.stringify(dir) + '\n')
  assert.equal(lease(first).status, 0)
  assert.ok(existsSync(join(dir, 'lane-0.json')), 'ignored machine gate_dir')
  assert.ok(!existsSync(own))
  assert.equal(lease(second, { DEVFLOW_GATE_DIR: own }).status, 1, 'created an unavailable named pool')
  assert.equal(lease(second, { DEVFLOW_GATE_DIR: dir }).status, 0)
  assert.ok(existsSync(join(dir, 'lane-1.json')))
  writeFileSync(settings, 'gate_dir = "relative"\n')
  assert.match(lease(second, { DEVFLOW_GATE_DIR: dir }).stderr, /gate_dir must be an absolute/)
  writeFileSync(settings, 'gate_dir = ' + JSON.stringify(own) + '\n')
  assert.equal(lease(first).status, 1, 'missing host pool fell back to a private one')
  assert.equal(lease(first, { DEVFLOW_GATE_DIR: dir }).status, 0)
  rmSync(settings)
  assert.equal(lease(fixture().repo).status, 0)
  assert.ok(existsSync(join(own, 'lane-0.json')))
  console.log('PASS: lane pools honor validated machine settings, explicit overrides and the private default')
}

// A task that survives its runner can write as soon as teardown takes
// the checkout. Block on the real lock instead of guessing a sleep time.
{
  const dir = join(temporary, 'leased gate')
  mkdirSync(dir)
  git(dir, 'init', '-q')
  const env = { ...process.env, PATH: dir + ':' + process.env.PATH, DEVFLOW_GATE_DIR: dir,
    DEVFLOW_GATE_PROBE_ROOT: dir }
  for (const name of ['DEVFLOW_GATE_SLOT', 'DEVFLOW_LEASED_PRE_PR', 'DEVFLOW_LEASED_COMMAND']) delete env[name]
  const prefix = execFileSync(process.execPath, [command, 'lease', '.'], { cwd: dir, env, encoding: 'utf8' }).trim()
  // A project tool can have a run subcommand without being a gate runner.
  const tool = join(dir, 'tools.mjs')
  writeFileSync(tool, 'console.log(process.env.DEVFLOW_LEASED_COMMAND, ...process.argv.slice(2))\n')
  const runNode = (script, target) => spawnSync('bash', ['-c', prefix + ' node "$1" run "$2"', '_', script, target],
    { cwd: dir, env, encoding: 'utf8' })
  for (const script of ['tools.mjs', tool]) {
    const result = runNode(script, 'tests')
    assert.equal(result.status, 0, result.stderr)
    assert.equal(result.stdout, '1 run tests\n')
  }
  // Brief commands name the runner directly. A session alias to that
  // file must get the same check even without the standalone gate flag.
  const old = join(dir, 'gate-runner.mjs')
  const alias = join(dir, 'session runner')
  writeFileSync(old, 'import { writeFileSync } from "node:fs"; writeFileSync("old-started", "")\n')
  symlinkSync('gate-runner.mjs', alias)
  for (const script of [old, alias]) {
    const result = runNode(script, 'verify')
    assert.equal(result.status, 1)
    assert.match(result.stderr, /leased command group protocol/)
    assert.ok(!existsSync(join(dir, 'old-started')))
  }
  // Even matching hook selectors would silently redirect a gate's git -C.
  const other = join(temporary, 'other checkout')
  git(temporary, 'init', '-q', other)
  const checkout = { GIT_DIR: join(dir, '.git'), GIT_WORK_TREE: dir }
  const top = execFileSync('bash', ['-c', prefix + ' git -C "$1" rev-parse --show-toplevel', '_', other],
    { cwd: dir, env: { ...env, ...checkout }, encoding: 'utf8' })
  assert.equal(top.trim(), other)
  writeFileSync(join(dir, 'task'), `#!/usr/bin/env perl
use strict;
use Fcntl ':flock';
alarm 10;
open my $admin, '<', '.git' or die $!;
open my $slot, '<', 'lane-0.json' or die $!;
die "lease not held" if flock($admin, LOCK_EX | LOCK_NB) || flock($slot, LOCK_EX | LOCK_NB);
$SIG{TERM} = sub { print "stopped\\n"; exit 0 };
$| = 1;
print "running @ARGV\\n";
if ($ENV{MODE} eq 'cancel') { sleep 10; exit 99 }
if ($ENV{MODE} eq 'launcher') {
    select undef, undef, undef, 0.02 until -e 'finish';
    print "finished\\n";
}
if ($ENV{MODE} eq 'kill') {
    my $runner = getppid;
    $runner > 1 && kill('KILL', $runner) or die "no runner";
    flock($admin, LOCK_EX) or die $!;
    open my $late, '>', 'late' or die $!;
    print $late "survived";
}
`, { mode: 0o755 })
  for (const mode of ['success', 'cancel', 'kill']) {
    const launcher = spawn('bash', ['-c', 'exec ' + prefix + ' node "$1" run verify --wait-max 0', '_',
      join(support, 'gate-runner.mjs')], { cwd: dir, env: { ...env, MODE: mode }, stdio: ['ignore', 'pipe', 'inherit'] })
    let output = ''
    launcher.stdout.on('data', data => { output += data })
    if (mode === 'cancel') launcher.stdout.once('data', () => launcher.kill('SIGTERM'))
    // A survivor holds stdout open through its write under the teardown lock.
    const end = await new Promise(resolve => launcher.once('close', (code, signal) => resolve({ code, signal })))
    assert.equal(output, mode === 'cancel' ? 'running verify\nstopped\n' : 'running verify\n')
    assert.deepEqual(end, mode === 'success' ? { code: 0, signal: null }
      : { code: null, signal: mode === 'kill' ? 'SIGKILL' : 'SIGTERM' })
    assert.ok(!existsSync(join(dir, 'late')), 'leased task wrote under the teardown lock after its runner died')
  }
  // Kill only the outer launcher. Its exit precedes EOF while the real
  // runner and task still hold stdout. Probe both resources independently.
  const locks = () => execFileSync('perl', ['-MFcntl=:flock', '-e', `
    for (@ARGV) {
      open my $fd, '<', $_ or die $!;
      print flock($fd, LOCK_EX | LOCK_NB) ? "free " : "held ";
    }`, '.git', 'lane-0.json'], { cwd: dir, encoding: 'utf8' }).trim()
  const owner = spawn('bash', ['-c', 'exec ' + prefix + ' node "$1" run verify --wait-max 0', '_',
    join(support, 'gate-runner.mjs')], { cwd: dir, env: { ...env, MODE: 'launcher' }, stdio: ['ignore', 'pipe', 'inherit'] })
  let output = ''
  const closed = new Promise(resolve => owner.once('close', resolve))
  const exited = new Promise(resolve => owner.once('exit', (_, signal) => resolve(signal)))
  owner.stdout.on('data', data => { output += data })
  owner.stdout.once('data', () => owner.kill('SIGKILL'))
  try {
    assert.equal(await exited, 'SIGKILL')
    assert.equal(output, 'running verify\n')
    assert.equal(locks(), 'held held', 'launcher death released the checkout or slot during the gate')
  } finally {
    writeFileSync(join(dir, 'finish'), '')
    await closed
  }
  assert.equal(output, 'running verify\nfinished\n')
  assert.equal(locks(), 'free free', 'the completed gate leaked a lease lock')
  const selectors = ['GIT_INDEX_FILE', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES']
  const inherited = Object.fromEntries(selectors.map(key => [key, join(dir, 'wrong')]))
  const hook = { ...checkout, GIT_COMMON_DIR: checkout.GIT_DIR, GIT_PREFIX: 'hook/', GIT_IMPLICIT_WORK_TREE: '1' }
  for (const settings of [inherited, hook]) {
    const exported = execFileSync('bash', ['-c', prefix + ' env'], { cwd: dir, encoding: 'utf8',
      env: { ...env, ...settings, GIT_CONFIG_GLOBAL: '/dev/null' } })
    for (const key of Object.keys(settings)) assert.ok(!exported.includes(key + '='), 'leased command inherited ' + key)
    assert.match(exported, /^GIT_CONFIG_GLOBAL=\/dev\/null$/m)
  }
  console.log('PASS: the lease launcher owns the full gate through success, cancellation and runner death')
}

// Neither a stale backlink nor a missing clone proves a command has exited.
{
  const { repo } = fixture()
  const tree = join(repo, 'in-transit')
  git(repo, 'worktree', 'add', '-q', '--detach', tree)
  const dir = join(temporary, 'move pool')
  mkdirSync(dir)
  const env = { ...process.env, DEVFLOW_GATE_DIR: dir }
  const lease = cwd => execFileSync(process.execPath, [command, 'lease', '.'], { cwd, env, encoding: 'utf8', timeout: 10000 }).trim()
  const prefix = lease(tree)
  const slot = join(dir, 'lane-0.json')
  const owner = () => JSON.parse(readFileSync(slot)).id
  const held = owner()
  const tools = join(temporary, 'without-flock')
  mkdirSync(tools)
  for (const tool of ['git', 'perl']) {
    symlinkSync(execFileSync('which', [tool], { encoding: 'utf8' }).trim(), join(tools, tool))
  }
  const child = spawn('bash', ['-c', prefix + ' bash -c "echo ready; read -r line"'], { cwd: tree, env })
  const ended = new Promise(resolve => child.once('close', resolve))
  try {
    const ready = new Promise(resolve => child.stdout.once('data', data => resolve(String(data).trim())))
    assert.equal(await Promise.race([ready, ended]), 'ready')
    renameSync(tree, tree + '-moved')
    lease(repo)
    assert.equal(owner(), held, 'reclaimed resources of a running command')
    assert.ok(existsSync(join(dir, 'lane-1.json')))
    // Now the admin directory disappears too. Probe via the Perl fallback.
    renameSync(repo, repo + '-moved')
    env.PATH = tools
    lease(fixture().repo)
    assert.equal(owner(), held, 'reclaimed a running command after the whole clone moved')
  } finally {
    child.stdin.end('done\n')
    await ended
  }
  assert.equal(await ended, 0)
  lease(fixture().repo)
  assert.notEqual(owner(), held, 'orphaned lease was not reclaimed')
  console.log('PASS: a moved clone keeps its slot until the running command exits')
}

// An asynchronous reader keeps the same allocation even if another reader
// attaches from the new path or Git removes the checkout behind our back.
{
  const { withVerifiedLaneLease } = await import(command)
  const { repo } = fixture()
  const tree = join(temporary, 'reader')
  const moved = tree + '-moved'
  git(repo, 'worktree', 'add', '-q', '--detach', tree)
  const admin = git(tree, 'rev-parse', '--absolute-git-dir')
  const prefix = node(tree, command, ['lease', '.'])
  const slot = join(pool, 'lane-0.json')
  const original = readFileSync(slot, 'utf8')
  await withVerifiedLaneLease(tree, JSON.parse(original).id, async () => {
    await Promise.resolve()
    git(repo, 'worktree', 'move', tree, moved)
    const reader = spawnSync('bash', ['-c', prefix + ' true'], { cwd: moved, timeout: 5000, encoding: 'utf8' })
    assert.equal(reader.status, 0, reader.stderr)
    assert.equal(readFileSync(slot, 'utf8'), original, 'reattachment replaced a locked slot')
    git(repo, 'worktree', 'remove', moved)
    const release = spawnSync(process.execPath, [command, 'release', admin], { cwd: repo, timeout: 5000, encoding: 'utf8' })
    assert.equal(release.status, 1, release.stderr)
    assert.match(release.stderr, /lane slot.*in use/)
    assert.equal(readFileSync(slot, 'utf8'), original)
  })
  node(repo, command, ['release', admin])
  assert.ok(!existsSync(slot))
  console.log('PASS: concurrent readers preserve a slot across path refresh and explicit release until async completion')
}

// Neither an ordinary replacement nor one first leased in another pool
// should keep its predecessor's slot occupied in the original pool.
{
  const f = fixture()
  const other = fixture()
  const tree = join(f.repo, '.worktrees/reused')
  const original = join(temporary, 'old-pool')
  const alternate = join(temporary, 'new-pool')
  mkdirSync(original)
  mkdirSync(alternate)
  const inPool = (dir, cwd) => ({ cwd, env: { ...process.env, DEVFLOW_GATE_DIR: dir }, encoding: 'utf8' })
  const lease = (dir, cwd) => execFileSync(process.execPath, [command, 'lease', '.'], inPool(dir, cwd)).trim()
  const launch = (dir, cwd, prefix) => spawnSync('bash', ['-c', prefix + ' true'], inPool(dir, cwd)).status
  const create = () => git(f.repo, 'worktree', 'add', '-q', '--detach', tree)
  const skills = join(f.repo, '.agents/skills')
  mkdirSync(skills, { recursive: true })
  symlinkSync(dirname(assets), join(skills, 'orchestrate'))
  create()
  const token = join(original, `.lane-pool-${process.getuid()}.json`)
  writeFileSync(token, '{"id":"bad"}')
  const malformed = spawnSync(process.execPath, [command, 'lease', '.'], inPool(original, tree))
  assert.notEqual(malformed.status, 0, 'allocated a grant with an invalid pool UUID')
  assert.match(malformed.stderr, /cannot establish lane pool identity/)
  assert.ok(!existsSync(join(f.repo, '.git/dev-flow-lease-linked-reused.json')))
  assert.ok(!existsSync(join(original, 'lane-0.json')))
  rmSync(token)
  const first = lease(original, tree)
  const live = lease(alternate, other.repo)
  assert.notEqual(spawnSync(process.execPath, [command, 'lease', '.'], inPool(alternate, tree)).status, 0)
  assert.equal(launch(original, tree, first), 0)
  git(f.repo, 'worktree', 'remove', tree)
  create()
  const probeTree = join(other.repo, '.worktrees/probe')
  git(other.repo, 'worktree', 'add', '-q', '--detach', probeTree)
  const probe = lease(original, probeTree)
  const reclaimed = JSON.parse(readFileSync(join(original, 'lane-0.json'))).id === probe.split(' ').at(-2)
  const prior = lease(original, tree)
  assert.notEqual(prior, first)
  const oldSlot = readdirSync(original).find(name => name.startsWith('lane-') &&
    JSON.parse(readFileSync(join(original, name))).id === prior.split(' ').at(-2))
  const lost = original + '-offline'
  renameSync(original, lost)
  const removal = spawnSync('bash', [join(temporary, 'worktree-rm.sh'), 'reused'], inPool(alternate, f.repo))
  assert.equal(removal.status, 0, removal.stderr)
  assert.match(removal.stderr, /cleanup deferred/)
  create()
  assert.notEqual(spawnSync(process.execPath, [command, 'recover', '.', prior.split(' ').at(-2)],
    inPool(alternate, tree)).status, 0)
  // Fail the private JSON rename after the replacement anchor was linked.
  // Neither pool may pair the predecessor's ID with that new anchor.
  const fault = join(temporary, 'interrupt-publication.mjs')
  writeFileSync(fault, `
    import fs from 'node:fs'
    import { syncBuiltinESMExports } from 'node:module'
    const rename = fs.renameSync
    fs.renameSync = (from, to) => {
      if (to.endsWith('/dev-flow-lease-linked-reused.json') && fs.existsSync(to + '.anchor')) {
        throw new Error('interrupted private publication')
      }
      return rename(from, to)
    }
    syncBuiltinESMExports()
  `)
  const failed = spawnSync(process.execPath, ['--import', fault, command, 'lease', '.'], inPool(alternate, tree))
  assert.notEqual(failed.status, 0)
  assert.match(failed.stderr, /interrupted private publication/)
  renameSync(lost, original)
  for (const dir of [original, alternate]) {
    assert.notEqual(launch(dir, tree, prior), 0, 'replacement ran under predecessor ID')
    assert.notEqual(spawnSync(process.execPath, [command, 'recover', '.', prior.split(' ').at(-2)],
      inPool(dir, tree)).status, 0, 'replacement recovered predecessor ID')
  }
  renameSync(original, lost)
  const replacement = spawnSync(process.execPath, [command, 'lease', '.'], inPool(alternate, tree))
  assert.deepEqual([reclaimed, replacement.status], [true, 0], 'scan and direct replacement: ' + replacement.stderr)
  const current = replacement.stdout.trim()
  assert.notEqual(current, prior)
  assert.notEqual(launch(alternate, tree, prior), 0)
  renameSync(lost, original)
  const newOwner = lease(original, f.repo)
  assert.equal(JSON.parse(readFileSync(join(original, oldSlot))).id, newOwner.split(' ').at(-2))
  assert.equal(launch(original, probeTree, probe), 0)
  assert.equal(launch(alternate, other.repo, live), 0)
  assert.equal(launch(alternate, tree, current), 0)
  assert.notEqual(launch(original, tree, prior), 0)
  // A replacement clone can already have a marker in another pool.
  const clone = join(temporary, 'alternate-reclone')
  const recreate = () => git(temporary, 'clone', '-q', '--no-local', f.repo, clone)
  recreate()
  const stale = lease(original, clone)
  rmSync(clone, { recursive: true })
  recreate()
  const marked = lease(alternate, clone)
  const last = join(other.repo, '.worktrees/last')
  git(other.repo, 'worktree', 'add', '-q', '--detach', last)
  lease(original, last)
  const ids = readdirSync(original).filter(name => name.startsWith('lane-'))
    .map(name => JSON.parse(readFileSync(join(original, name))).id)
  assert.ok(!ids.includes(stale.split(' ').at(-2)), 'replacement in another pool kept the former slot')
  assert.equal(launch(alternate, clone, marked), 0)
  assert.equal(launch(original, f.repo, newOwner), 0)
  assert.equal(launch(alternate, tree, current), 0)
  console.log('PASS: ordinary reuse and removal after pool loss retire only the superseded assignment')
}

// An inherited Git directory can report the planned branch from one
// checkout while the work tree and lifecycle lock select another.
{
  const f = fixture()
  const tree = join(temporary, 'other-selected')
  git(f.repo, 'worktree', 'add', '-q', '-b', 'other-selected', tree)
  f.facts.worktree_path = tree
  f.saveFacts()
  const before = snapshot(f.root)
  const slotsBefore = snapshot(pool)
  const result = spawnSync(process.execPath, [command, ...f.args()], {
    cwd: f.repo, encoding: 'utf8', env: { ...process.env, GIT_DIR: join(f.repo, '.git'), GIT_WORK_TREE: tree },
  })
  assert.notEqual(result.status, 0, 'inherited selectors authorized another checkout')
  assert.match(result.stderr, /inherited Git selectors/)
  assert.deepEqual(snapshot(f.root), before)
  assert.deepEqual(snapshot(pool), slotsBefore)
  console.log('PASS: conflicting Git selectors refuse before any grant or run write')
}

// Replace the checked-out branch after the fence scan, just before the
// lifecycle lock opens. Each replacement is a valid Git checkout in its own right.
{
  const hook = join(temporary, 'swap-checkout.mjs')
  writeFileSync(hook, `
    import { renameSync, writeFileSync } from 'node:fs'
    import cp from 'node:child_process'
    import { syncBuiltinESMExports } from 'node:module'
    const execFileSync = cp.execFileSync
    const { TARGET_TREE, SWAP } = process.env
    const spawn = cp.spawnSync
    cp.spawnSync = (bin, ...args) => {
      if (bin === 'flock' && SWAP === 'marker') renameSync(process.env.MARKER, process.env.MARKER + '.held')
      return spawn(bin, ...args)
    }
    cp.execFileSync = (bin, args, options) => {
      const result = execFileSync(bin, args, options)
      if (bin === 'bash' && args[1] === 'orchestrator-dir' && SWAP !== 'marker') {
        const git = (...argv) => execFileSync('git', argv, { cwd: process.env.TARGET_CLONE })
        git('worktree', 'remove', '--force', TARGET_TREE)
        if (SWAP === 'clone') git('clone', '-q', '-b', 'lane-one', '.', TARGET_TREE)
        else if (SWAP === 'branch') git('worktree', 'add', '-q', '-b', 'other', TARGET_TREE)
        else {
          git('worktree', 'add', '-q', TARGET_TREE, process.env.TARGET_BRANCH || 'lane-one')
          if (SWAP === 'head') git('-C', TARGET_TREE, '-c', 'user.name=test', '-c', 'user.email=test@example.test',
            'commit', '-q', '--allow-empty', '-m', 'moved')
        }
        writeFileSync(TARGET_TREE + '.swapped', SWAP)
      }
      return result
    }
    syncBuiltinESMExports()
  `)
  for (const change of ['identical', 'branch', 'head', 'clone']) {
    const f = fixture()
    const tree = join(temporary, 'before-lock-' + change)
    git(f.repo, 'switch', '-qc', 'conductor')
    git(f.repo, 'worktree', 'add', '-q', tree, f.lane.branch)
    f.facts.worktree_path = tree
    f.saveFacts()
    const before = snapshot(pool)
    const result = spawnSync(process.execPath, ['--import', hook, command, ...f.args()], {
      cwd: f.repo, encoding: 'utf8', env: { ...process.env, SWAP: change, TARGET_TREE: tree },
    })
    assert.equal(readFileSync(tree + '.swapped', 'utf8'), change)
    assert.notEqual(result.status, 0, 'published after checkout changed: ' + change)
    assert.match(result.stderr, /prepared lane branch|HEAD moved|expected lane worktree root|checkout changed/)
    assert.deepEqual(snapshot(pool), before)
    assert.ok(!existsSync(join(f.root, 'runs', f.lane.run_id)))
  }
  console.log('PASS: pre-lock replacement cannot change the scanned branch, head or clone')
}

// Independent plan locks, identical lane/run/branch names, one machine.
{
  const pair = [fixture(), fixture()]
  const launch = (f) => new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [command, ...f.args()], { cwd: f.repo })
    let stdout = '', stderr = ''
    child.stdout.on('data', chunk => { stdout += chunk })
    child.stderr.on('data', chunk => { stderr += chunk })
    child.on('error', reject)
    child.on('close', status => status === 0 ? resolve(stdout) : reject(new Error(`provision exited ${status}: ${stdout} ${stderr}`)))
  })
  const prior = process.umask(0o077)
  const results = (await Promise.all(pair.map(launch))).map(text => JSON.parse(text))
  process.umask(prior)
  assert.equal(statSync(pool).mode & 0o7777, 0o1777)
  assert.equal(slots().length, 2)
  for (const file of slots()) assert.equal(statSync(join(pool, file)).mode & 0o777, 0o644)
  const [a, b] = results.map((result, index) => laneEnvironment(result, pair[index].repo))
  assert.ok(a.end < b.start || b.end < a.start)
  assert.notEqual(a.sandbox, b.sandbox)
  rmSync(pair[0].repo, { recursive: true })
  const replacement = fixture()
  assert.deepEqual(laneEnvironment(JSON.parse(node(replacement.repo, command, replacement.args())), replacement.repo), a)
  assert.deepEqual(laneEnvironment(results[1], pair[1].repo), b)
  console.log('PASS: concurrent clones lease disjoint environments and reclaim only a vanished lane')
}

// Shared pool, same apparent paths. A foreign filesystem view cannot
// establish death. Reattachment requires the matching private checkout.
{
  const f = fixture()
  const result = JSON.parse(node(f.repo, command, f.args()))
  const lease = JSON.parse(readFileSync(result.lease_file))
  const { activation, ...required } = JSON.parse(readFileSync(join(result.record_directory, 'lane-lease.json')))
  assert.match(activation, /^[a-f0-9]{64}$/)
  assert.deepEqual(required, { run_id: result.run_id, generation: result.generation, id: lease.id })
  const record = join(pool, 'lane-' + lease.slot + '.json')
  const owner = JSON.parse(readFileSync(record))
  const leaseFor = tree => node(tree, command, ['lease', tree])
  const run = () => spawnSync('bash', ['-c', result.launcher + ' echo ran'], { cwd: f.repo, encoding: 'utf8' })
  git(f.repo, 'switch', '-qc', 'next-branch')
  writeFileSync(join(f.repo, '.git', 'metadata-update'), 'changed')
  const count = slots().length
  assert.equal(leaseFor(f.repo), result.launcher)
  assert.equal(slots().length, count)
  const copy = join(temporary, 'copied-repo')
  cpSync(f.repo, copy, { recursive: true })
  const launchFrom = (cwd, overrides = {}) => spawnSync('bash', ['-c', result.launcher + ' echo ran'],
    { cwd, env: { ...process.env, ...overrides }, encoding: 'utf8' })
  assert.notEqual(launchFrom(copy).status, 0, 'copy borrowed the live original grant')
  assert.notEqual(spawnSync(process.execPath, [command, 'lease', copy]).status, 0)
  const empty = join(temporary, 'empty-copy-pool')
  mkdirSync(empty)
  assert.notEqual(spawnSync(process.execPath, [command, 'recover', copy, lease.id], {
    env: { ...process.env, DEVFLOW_GATE_DIR: empty },
  }).status, 0, 'copy recovered another checkout identity')
  assert.deepEqual(JSON.parse(readFileSync(record)), owner)
  const sibling = join(temporary, 'different-checkout')
  git(f.repo, 'worktree', 'add', '-q', '--detach', sibling)
  assert.notEqual(launchFrom(sibling, { GIT_DIR: join(f.repo, '.git'), GIT_WORK_TREE: f.repo }).status, 0,
    'inherited repository selectors chose another checkout')
  assert.equal(run().status, 0)
  writeFileSync(record, JSON.stringify({ ...owner, namespace: 'other-container', admin: '/missing/admin', worktree: '/missing/tree' }))
  const other = fixture()
  leaseFor(other.repo)
  assert.equal(slots().length, count + 1, 'foreign lease evicted on local absence')
  assert.equal(run().status, 0, 'persisted checkout cannot reattach')
  assert.equal(leaseFor(f.repo), result.launcher)
  assert.deepEqual(JSON.parse(readFileSync(record)), owner, 'owner view not refreshed')
  // Even the same visible paths in the pool cannot grant adoption to a
  // different checkout. Simulate replacing the directory at the same path.
  renameSync(f.repo, f.repo + '-saved')
  const fresh = fixture()
  renameSync(fresh.repo, f.repo)
  writeFileSync(record, JSON.stringify({ ...owner, namespace: 'other-container' }))
  assert.notEqual(leaseFor(f.repo), result.launcher)
  assert.equal(slots().length, count + 2)
  assert.notEqual(run().status, 0)
  console.log('PASS: branch-independent checkout, namespace isolation and verified reattachment')
}

// A fresh clone reusing both paths has no ownership proof. Neither it
// nor an old command may adopt the previous grant at that address.
{
  const f = fixture()
  const old = node(f.repo, command, ['lease', f.repo])
  const count = slots().length
  rmSync(f.repo, { recursive: true })
  git(temporary, 'init', '-q', f.repo)
  const current = node(f.repo, command, ['lease', f.repo])
  assert.notEqual(current, old)
  assert.equal(slots().length, count, 'replacing the clone leaked its predecessor slot')
  assert.notEqual(spawnSync('bash', ['-c', old + ' true'], { cwd: f.repo }).status, 0)
  assert.equal(spawnSync('bash', ['-c', current + ' true'], { cwd: f.repo }).status, 0)
  console.log('PASS: an unrelated replacement clone retires the vanished local grant')
}

// A copied absolute gitfile selects the original admin, but only a real
// Git move updates the link back. Recreating both paths is a new checkout.
{
  const source = fixture()
  const clone = join(temporary, 'replacement-clone')
  const tree = join(clone, '.worktrees/reused')
  const create = () => {
    git(temporary, 'clone', '-q', '--no-local', source.repo, clone)
    git(clone, 'worktree', 'add', '-q', '--detach', tree)
    return node(tree, command, ['lease', tree])
  }
  const launcher = create()
  const count = slots().length
  const launch = cwd => spawnSync('bash', ['-c', launcher + ' true'], { cwd })
  const copy = join(temporary, 'copied-linked')
  cpSync(tree, copy, { recursive: true })
  assert.equal(git(tree, 'rev-parse', '--absolute-git-dir'), git(copy, 'rev-parse', '--absolute-git-dir'))
  assert.notEqual(launch(copy).status, 0, 'copied gitfile borrowed the original grant')
  assert.notEqual(spawnSync(process.execPath, [command, 'lease', copy]).status, 0)
  const moved = tree + '-moved'
  git(clone, 'worktree', 'move', tree, moved)
  assert.equal(launch(moved).status, 0)
  git(clone, 'worktree', 'move', moved, tree)
  assert.equal(launch(tree).status, 0)
  git(clone, 'worktree', 'remove', tree)
  git(clone, 'worktree', 'add', '-q', '--detach', tree)
  const lost = join(temporary, 'empty-linked-pool')
  mkdirSync(lost)
  assert.notEqual(spawnSync(process.execPath, [command, 'recover', tree, launcher.split(' ').at(-2)], {
    env: { ...process.env, DEVFLOW_GATE_DIR: lost },
  }).status, 0, 'replacement recovered a prior checkout identity')
  const replacement = node(tree, command, ['lease', tree])
  assert.notEqual(replacement, launcher)
  assert.equal(slots().length, count)
  rmSync(clone, { recursive: true })
  assert.notEqual(create(), replacement)
  assert.notEqual(launch(tree).status, 0)
  assert.equal(slots().length, count, 'same linked path in replacement clone leaked a slot')
  console.log('PASS: linked copy refused, Git move preserved, replacement clone reclaimed')
}

// A saved launcher identifies the checkout. The transient assignment
// changes after explicit recovery, and can never authorize another owner.
{
  const f = fixture()
  const launcher = node(f.repo, command, ['lease', f.repo])
  const id = launcher.split(' ').at(-2)
  const name = slots().find(file => JSON.parse(readFileSync(join(pool, file))).id === id)
  const original = readFileSync(join(pool, name))
  const changed = join(temporary, 'changed-pool')
  mkdirSync(changed)
  const retry = (...args) => spawnSync(process.execPath, [command, ...args], {
    cwd: f.repo, encoding: 'utf8', env: { ...process.env, DEVFLOW_GATE_DIR: changed },
  })
  assert.notEqual(retry('lease', '.').status, 0)
  assert.equal(node(f.repo, command, ['lease', f.repo]), launcher)
  rmSync(join(pool, name))
  assert.notEqual(retry('recover', '.', 'wrong').status, 0)
  const recovered = retry('recover', '.', id)
  assert.equal(recovered.status, 0, recovered.stderr)
  assert.equal(recovered.stdout.trim(), launcher)
  assert.equal(retry('run', id, '--', 'true').status, 0)
  const slot = join(changed, 'lane-0.json')
  const current = readFileSync(slot)
  writeFileSync(slot, original)
  assert.notEqual(retry('run', id, '--', 'true').status, 0, 'retired assignment still verified')
  writeFileSync(slot, current)
  console.log('PASS: changed pools retain the existing grant until ID-bound recovery')
}

// Fail on either side of the real activation write. A completed activation
// remains authoritative even when its acknowledgement never reaches us.
{
  const hook = join(temporary, 'fail-activation.mjs')
  writeFileSync(hook, `
    import cp from 'node:child_process'
    import { syncBuiltinESMExports } from 'node:module'
    const exec = cp.execFileSync
    const expire = () => { Date.now = () => Number(process.env.DEADLINE) }
    if (process.env.EXPIRE === 'before') expire()
    cp.execFileSync = (bin, args, options) => {
      if (bin === 'bash' && args[1] === 'reserve-agent-run' && process.env.EXPIRE === 'monitor') {
        const clock = process.env.MONITOR_CLOCK
        return exec(bin, args, { ...options, env: { ...process.env, NODE_OPTIONS: '--require=' + clock } })
      }
      if (bin !== 'bash' || args[1] !== 'activate') return exec(bin, args, options)
      if (process.env.EXPIRE) {
        const result = exec(bin, args, options)
        process.stderr.write('activation acknowledged\\n')
        if (process.env.EXPIRE === 'after') expire()
        return result
      }
      if (process.env.FAIL_AFTER_ACTIVATE === '1') exec(bin, args, options)
      throw Object.assign(new Error(), { stderr: 'activation fixture fault' })
    }
    syncBuiltinESMExports()
  `)
  for (const after of [false, true]) {
    const f = fixture()
    const count = slots().length
    const args = after ? f.args().slice(0, -2) : f.args() // also retry without an explicit timestamp
    const failure = spawnSync(process.execPath, ['--import', hook, command, ...args], {
      cwd: f.repo, encoding: 'utf8', env: { ...process.env, FAIL_AFTER_ACTIVATE: after ? '1' : '0' },
    })
    assert.notEqual(failure.status, 0)
    assert.match(failure.stderr, /activation fixture fault.*repeat the same provisioning command/)
    const active = execFileSync('bash', [join(assets, 'dev-flow-monitor.sh'), 'active-path', '--branch', f.lane.branch],
      { cwd: f.repo, encoding: 'utf8' }).trim()
    assert.equal(existsSync(active), after)
    const run = join(f.root, 'runs', f.lane.run_id)
    const before = readFileSync(join(run, 'run.json'), 'utf8')
    const binding = readFileSync(join(run, 'lane-lease.json'), 'utf8')
    const { id } = JSON.parse(binding)
    assert.equal(slots().length, count + 1, 'released a grant required by the durable run')
    node(f.repo, command, ['run', id, '--', 'true'])
    // An explicit timestamp cannot extend the original budget. In the
    // acknowledged case advance the clock only after the replay returns.
    const started = JSON.parse(before).started_at
    const deadline = Date.parse(started) + f.plan.lane_profiles[0].policy.caps.wall_clock_min * 60000
    const expired = spawnSync(process.execPath, ['--import', hook, command, ...f.args().slice(0, -1), started], {
      cwd: f.repo, encoding: 'utf8', env: { ...process.env, EXPIRE: after ? 'after' : 'before', DEADLINE: String(deadline) },
    })
    assert.equal(expired.status, 1, expired.stderr)
    assert.match(expired.stderr, /deadline/)
    assert.equal(expired.stderr.includes('activation acknowledged'), after)
    assert.equal(existsSync(active), after)
    assert.ok(!existsSync(join(run, 'monitor.json')))
    if (after) {
      const clock = join(temporary, 'monitor-clock.cjs')
      writeFileSync(clock, 'Date.now = () => Number(process.env.DEADLINE)')
      const delayed = spawnSync(process.execPath, ['--import', hook, command, ...args], {
        cwd: f.repo, encoding: 'utf8', env: { ...process.env, EXPIRE: 'monitor', DEADLINE: String(deadline), MONITOR_CLOCK: clock },
      })
      assert.equal(delayed.status, 1, 'expired monitor charged the run')
      assert.match(delayed.stderr, /deadline/)
      assert.ok(!existsSync(join(run, 'monitor.json')))
      assert.ok(!existsSync(join(f.root, 'slates/s/orchestrator', f.lane.run_id, 'a1/lane-brief.md')))
    }
    // Transfer the actual lock. Only the current holder replaying the same
    // dispatch may repair the upstream and finish the original activation.
    node(f.repo, writer, ['lock', 'release', '--slate', 's', '--session', 'successor', '--force',
      '--reason', 'fixture operator confirmed prior writer has stopped'])
    const token = node(f.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'successor', '--issues', '1'])
    const resumed = args.map(v => v === 'owner' ? 'successor' : v === f.token ? token : v)
    git(f.repo, 'config', `branch.${f.lane.branch}.remote`, 'origin')
    git(f.repo, 'config', `branch.${f.lane.branch}.merge`, 'refs/heads/main')
    refusal(f, /locked by session/, command, args)
    refusal(f, /owner token does not match/, command, resumed.map(v => v === token ? 'wrong' : v))
    refusal(f, /activation retry/, command, resumed.map(v => v === 'a1' ? 'other-attempt' : v))
    if (!after) refusal(f, /activation retry/, command, [...resumed.slice(0, -1), new Date(deadline).toISOString().replace('.000Z', 'Z')])
    assert.equal(upstreamMerge(f.repo, f.lane.branch), 'refs/heads/main')
    const result = JSON.parse(node(f.repo, command, resumed))
    assert.equal(upstreamMerge(f.repo, f.lane.branch), '')
    assert.equal(result.record_directory, run)
    assert.equal(readFileSync(join(run, 'run.json'), 'utf8'), before)
    assert.equal(readFileSync(join(run, 'lane-lease.json'), 'utf8'), binding)
    assert.equal(JSON.parse(readFileSync(active)).generation, 1)
    assert.equal(JSON.parse(readFileSync(join(run, 'monitor.json'))).agent_run_budget.reservations.length, 1)
    assert.equal(slots().length, count + 1)
    assert.equal(result.launcher.split(' ').at(-2), id)
    laneEnvironment(result, f.repo)
    refusal(f, /run.json already exists/, command, resumed)
  }
  console.log('PASS: activation transfer respects the original deadline, repairs upstream and dispatches once')
}

// Race the real teardown against publication, then repeat after the
// provisioner exits. Neither process relies on a cooperating PID stamp.
{
  const f = fixture()
  const tree = join(f.repo, '.worktrees/race')
  git(f.repo, 'switch', '-qc', 'conductor')
  git(f.repo, 'worktree', 'add', '-q', tree, f.lane.branch)
  f.facts.worktree_path = tree
  f.saveFacts()
  const evidence = join(temporary, 'publication-removal.json')
  const child = spawnSync(process.execPath, [command, ...f.args()], { cwd: f.repo, encoding: 'utf8',
    env: { ...process.env, PROVISION_REMOVAL: evidence } })
  assert.equal(child.status, 0, child.stderr)
  const attempted = JSON.parse(readFileSync(evidence))
  assert.equal(attempted.status, 1)
  assert.match(attempted.stderr, /lane is provisioning/)
  const result = JSON.parse(child.stdout)
  laneEnvironment(result, tree)
  const pkg = join(tree, 'package')
  mkdirSync(pkg)
  assert.equal(execFileSync('bash', ['-c', result.launcher + ' pwd -P'], { cwd: pkg, encoding: 'utf8' }).trim(), pkg)
  // Inject a stop synchronously between creation of the detached group
  // and return from spawn. A handler registered after spawn misses it.
  const startup = join(temporary, 'startup.mjs')
  writeFileSync(startup, `
    import cp from 'node:child_process'
    import { syncBuiltinESMExports } from 'node:module'
    const spawn = cp.spawn
    cp.spawn = (...args) => {
      const child = spawn(...args)
      process.emit('SIGTERM', 'SIGTERM')
      return child
    }
    syncBuiltinESMExports()
  `)
  const interrupted = spawnSync(process.execPath, ['--import', startup, command, 'run',
    JSON.parse(readFileSync(result.lease_file)).id, '--', 'sleep', '1'], { cwd: pkg })
  assert.equal(interrupted.signal, 'SIGTERM', interrupted.stderr.toString())
  // A stop sent only to the wrapper must reach the running child. Keep
  // the child alive through cleanup and prove the wrapper waits for it.
  const ready = join(temporary, 'running')
  const stopped = join(temporary, 'stopped')
  const task = spawn('bash', ['-c', 'exec ' + result.launcher + ' node -e "$1" "$2" "$3"', '_', `
    const fs = require('node:fs')
    process.on('SIGTERM', () => setTimeout(() => {
      fs.writeFileSync(process.argv[2], 'done')
      process.kill(process.pid, 'SIGINT')
    }, 100))
    fs.writeFileSync(process.argv[1], 'ready')
    setTimeout(() => process.exit(99), 10000)
  `, ready, stopped], { cwd: pkg, stdio: 'inherit' })
  const done = new Promise(resolve => task.once('exit', (code, signal) => resolve({ code, signal })))
  for (let i = 0; i < 250 && !existsSync(ready); i++) await new Promise(resolve => setTimeout(resolve, 20))
  assert.ok(existsSync(ready))
  const lookup = spawnSync(process.execPath, [command, 'lease', tree], { cwd: pkg, timeout: 3000, encoding: 'utf8' })
  assert.equal(lookup.stdout.trim(), result.launcher, 'lookup blocked behind a running command')
  assert.notEqual(spawnSync('bash', [join(temporary, 'worktree-rm.sh'), 'race', '--force'], { cwd: f.repo }).status, 0)
  task.kill('SIGTERM')
  assert.deepEqual(await done, { code: null, signal: 'SIGINT' })
  assert.ok(existsSync(stopped))
  // A detached descendant must not keep the lifecycle lock after exit.
  execFileSync('bash', ['-c', result.launcher + ' sh -c "$1"', '_',
    'sleep 5 </dev/null >/dev/null 2>&1 &'], { cwd: tree })
  rmSync(pkg, { recursive: true })
  execFileSync('bash', [join(temporary, 'worktree-rm.sh'), 'race'], { cwd: f.repo })
  assert.ok(!existsSync(tree))
  console.log('PASS: teardown cannot remove a checkout during publication')
}

// Every capability refusal must leave both Git worktrees and run state untouched.
function allCapabilityRefusals(f, laneName, targetRepo, targetPath) {
  const base = git(f.repo, 'rev-parse', 'HEAD')
  const originalRegistry = readFileSync(join(f.repo, 'agent-registry.json'), 'utf8')
  for (const kind of ['unsupported-harness', 'unsupported-role', 'unsupported-effort', 'missing-result-schema', 'registry-snapshot-unavailable']) {
    const modified = JSON.parse(originalRegistry)
    if (kind === 'unsupported-role') modified.harnesses.find((entry) => entry.slug === 'codex-cli').roles = []
    if (kind === 'missing-result-schema') modified.roles.find((entry) => entry.slug === 'implementer').result_schema = 'ai/schemas/result.missing.schema.json'
    if (kind === 'registry-snapshot-unavailable') git(f.repo, 'rm', '-q', 'agent-registry.json')
    else writeFileSync(join(f.repo, 'agent-registry.json'), JSON.stringify(modified))
    if (['unsupported-role', 'missing-result-schema', 'registry-snapshot-unavailable'].includes(kind)) {
      git(f.repo, 'add', '-u')
      git(f.repo, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qm', `registry ${kind}`)
      const snapshotRef = git(f.repo, 'rev-parse', 'HEAD')
      git(f.repo, 'reset', '-q', '--hard', base)
      git(f.repo, 'update-ref', 'refs/remotes/origin/main', snapshotRef)
    } else writeFileSync(join(f.repo, 'agent-registry.json'), originalRegistry)
    f.facts.harness = kind === 'unsupported-harness' ? 'missing' : 'codex-cli'
    f.facts.effort = kind === 'unsupported-effort' ? 'invalid' : 'high'
    f.saveFacts()
    const worktrees = git(targetRepo, 'worktree', 'list', '--porcelain')
    refusal(f, new RegExp(`dispatch-preflight: ${kind}`), command, f.args(laneName), `${laneName} ${kind}`)
    assert.equal(git(targetRepo, 'worktree', 'list', '--porcelain'), worktrees, `${laneName} ${kind}: worktree changed`)
    if (targetPath) assert.ok(!existsSync(targetPath), `${laneName} ${kind}: worktree created`)
    const lane = f.plan.lanes.find((entry) => entry.lane === laneName)
    assert.ok(!existsSync(join(f.root, 'runs', lane.run_id)), `${laneName} ${kind}: run or reservation created`)
    assert.ok(!existsSync(join(f.root, 'slates/s/orchestrator', lane.run_id)), `${laneName} ${kind}: brief created`)
    git(f.repo, 'update-ref', 'refs/remotes/origin/main', base)
  }
  f.facts.harness = 'codex-cli'
  f.facts.effort = 'high'
  f.saveFacts()
}

// Capability checks share one registry lookup for every role and fail closed.
const { preflightCapability } = await import(join(assets, 'lib/preflight-capability.mjs'))
const registry = JSON.parse(readFileSync(resolve(assets, '../../../../../agent-registry.json'), 'utf8'))
const schemas = join(support, 'schemas')
const supportedRoles = registry.harnesses.find((entry) => entry.slug === 'claude-code').roles
assert.ok(supportedRoles.length > 0 && JSON.stringify([...new Set(supportedRoles)].sort()) === JSON.stringify(registry.roles.filter((entry) => entry.result_schema && supportedRoles.includes(entry.slug)).map((entry) => entry.slug).sort()), 'harness roles must be nonempty and match roles with result schemas')
for (const role of supportedRoles) {
  assert.equal(preflightCapability(registry, { harness: 'claude-code', role, effort: 'high' }, schemas), null)
}
assert.equal(preflightCapability(registry, { harness: 'codex-cli', role: 'integrator', effort: 'high' }, schemas), null)
for (const [tuple, expected] of [
  [{ harness: 'missing', role: 'implementer', effort: 'high' }, 'unsupported-harness'],
  [{ harness: 'codex-cli', role: 'missing', effort: 'high' }, 'unsupported-role'],
  [{ harness: 'copilot-cli', role: 'integrator', effort: 'high' }, 'unsupported-role'],
  [{ harness: 'codex-cli', role: 'implementer', effort: 'missing' }, 'unsupported-effort'],
  [{ harness: 'codex-cli', role: 'integrator', effort: 'minimal' }, 'unsupported-effort'],
  [{ harness: 'claude-code-glm', role: 'implementer', effort: 'high' }, 'unsupported-effort'],
]) assert.equal(preflightCapability(registry, tuple, schemas), expected)
assert.equal(preflightCapability(registry, { harness: 'codex-cli', role: 'implementer', effort: 'high' }, temporary), 'missing-result-schema')
assert.equal(preflightCapability({ ...registry, harnesses: [null] }, { harness: 'missing', role: 'implementer', effort: 'high' }, schemas), 'unsupported-harness')
assert.equal(preflightCapability({ ...registry, roles: [null] }, { harness: 'codex-cli', role: 'implementer', effort: 'high' }, schemas), 'missing-result-schema')
for (const effort of [null, undefined, 0]) assert.equal(preflightCapability(registry, { harness: 'claude-code-glm', role: 'implementer', effort }, schemas), 'unsupported-effort')
assert.equal(preflightCapability(registry, { harness: 'claude-code-glm', role: 'implementer', effort: '' }, schemas), null)
// A refusal reports the trusted policy's one-rung escalation option, with its source, and never applies it (#1994).
{
  const { escalationOption, authorizedEscalationOption } = await import(join(assets, 'lib/preflight-capability.mjs'))
  // The bottom rung has two spellings, `micro` and its deprecated alias `local`
  // (harmon-devkit#2518): a registry spelling it the other way from the policy
  // ladder still names the failed model's rung, and a prior failure's rung.
  for (const [bottom, other] of [['micro', 'local'], ['local', 'micro']]) {
    const aliasPolicy = {
      tier_order: [bottom, 'economy', 'standard', 'frontier', 'apex'],
      rigor: { level: 'standard', tier_escalation: true },
      roles: { integrator: { tier: bottom, families: ['fam'], harnesses: ['h'] } },
    }
    const aliasRegistry = (tier) => ({
      harnesses: [{ slug: 'h' }],
      families: [{ slug: 'fam', models: [{ slug: 'small', tier }, { slug: 'mid', tier: 'economy' }] }],
    })
    const tuple = { harness: 'h', model: 'small', effort: 'low', role: 'integrator', stage: 'integration' }
    const expected = { role: 'integrator', rigor: 'standard', tier_escalation: true, from: bottom, to: 'economy' }
    for (const spelled of [bottom, other]) {
      assert.deepEqual(authorizedEscalationOption(aliasPolicy, aliasRegistry(spelled), { ...tuple, monitor: null }), expected,
        `${bottom} ladder: a registry model spelled ${spelled} sits on the bottom rung`)
      const priorAtBottom = { agent_run_budget: { reservations: [{ outcome: 'no-required-artifact', tuple }] } }
      assert.deepEqual(authorizedEscalationOption(aliasPolicy, aliasRegistry(spelled), { ...tuple, monitor: priorAtBottom }), expected,
        `${bottom} ladder: a prior bottom-rung failure spelled ${spelled} is below the offered rung, not unknown`)
    }
  }
  const { escalationReport } = await import(join(assets, 'dispatch-preflight.mjs'))
  const toolRoot = resolve(assets, '../../../../..')
  const ref = 'refs/remotes/origin/main'
  const noPolicy = join(temporary, 'no-policy')
  mkdirSync(noPolicy)
  git(noPolicy, 'init', '-q', '-b', 'main')
  writeFileSync(join(noPolicy, 'agent-registry.json'), JSON.stringify(registry))
  git(noPolicy, 'add', 'agent-registry.json')
  git(noPolicy, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qm', 'registry only')
  git(noPolicy, 'update-ref', ref, 'HEAD')
  git(noPolicy, 'symbolic-ref', 'refs/remotes/origin/HEAD', ref)
  // HEAD and the working tree disable standard's escalation; only origin/main's policy may decide.
  const diverged = join(temporary, 'diverged-policy')
  const branchPolicy = policySource.replace(/(\[rigor\.standard\][^[]*?tier_escalation\s*=\s*)true/, '$1false')
  assert.equal(resolvePolicy(parseToml(branchPolicy), { rigor: 'standard' }).rigor.tier_escalation, false, 'diverged fixture precondition')
  mkdirSync(diverged)
  git(diverged, 'init', '-q', '-b', 'main')
  writeFileSync(join(diverged, 'agent-registry.json'), JSON.stringify(registry))
  writeFileSync(join(diverged, '.devflow.toml'), policySource)
  git(diverged, 'add', 'agent-registry.json', '.devflow.toml')
  git(diverged, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qm', 'trusted policy')
  git(diverged, 'update-ref', ref, 'HEAD')
  git(diverged, 'symbolic-ref', 'refs/remotes/origin/HEAD', ref)
  writeFileSync(join(diverged, '.devflow.toml'), branchPolicy)
  git(diverged, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qam', 'branch policy')
  // [repo, rigor, role, why, expected rungs]; no rigor means default_rigor (standard).
  for (const [repo, rigor, role, why, rungs] of [
    [toolRoot, 'standard', 'implementer', 'enabled', ['standard', 'frontier']],
    [diverged, 'standard', 'implementer', 'enabled', ['standard', 'frontier']],
    [toolRoot, 'thorough', 'reviewer', 'enabled', ['frontier', 'apex']],
    [toolRoot, undefined, 'integrator', 'enabled', ['economy', 'standard']],
    [toolRoot, 'cursory', 'implementer', 'disabled', null],
    [toolRoot, 'thorough', 'challenger', 'top', null],
    [noPolicy, undefined, 'implementer', 'disabled', null],
    [toolRoot, 'bogus', 'implementer', 'unavailable', null],
  ]) {
    const label = `${repo === noPolicy ? 'no policy' : repo === diverged ? 'diverged policy' : 'policy'} ${rigor ?? 'default'} ${role}`
    const tuple = Object.freeze({ harness: 'missing', role, effort: 'high' })
    const option = rungs && { role, rigor: rigor ?? 'standard', tier_escalation: true, from: rungs[0], to: rungs[1] }
    const report = escalationReport({ repo, defaultRef: ref, role, rigor })
    if (why === 'unavailable') assert.match(report.unavailable, /rigor level "bogus"/, label)
    else {
      const policy = repo === noPolicy ? null : resolvePolicy(parseToml(policySource), rigor ? { rigor } : {})
      if (policy) assert.equal(policy.rigor.tier_escalation, why !== 'disabled', `${label}: fixture precondition`)
      if (why === 'top') assert.equal(policy.roles[role].tier, policy.tier_order.at(-1), `${label}: fixture precondition`)
      if (policy) assert.deepEqual(escalationOption(policy, tuple.role), option, label)
      assert.deepEqual(report, { option }, label)
    }
    assert.equal(preflightCapability(registry, tuple, schemas), 'unsupported-harness', label)
    assert.deepEqual(tuple, { harness: 'missing', role, effort: 'high' }, `${label}: library tuple changed`)
    const state = () => [git(repo, 'rev-parse', 'HEAD'), git(repo, 'status', '--porcelain'), git(repo, 'for-each-ref')]
    const before = state()
    const cli = spawnSync(process.execPath, [join(assets, 'dispatch-preflight.mjs'), ...(rigor ? ['--rigor', rigor] : []), repo, ref, ...Object.values(tuple)], { cwd: repo, encoding: 'utf8' })
    const lines = cli.stderr.trimEnd().split('\n')
    assert.equal(cli.status, 1, `${label}: ${cli.stderr}`)
    assert.equal(cli.stdout, '', `${label}: CLI dispatched a substitute`)
    assert.equal(lines[0], 'dispatch-preflight: unsupported-harness', label)
    if (why === 'unavailable') assert.match(lines[1], /^dispatch-preflight: escalation-unavailable: rigor level "bogus"/, label)
    else assert.deepEqual(lines.slice(1), option ? [`dispatch-preflight: escalation-option role=${role} rigor=${option.rigor} tier_escalation=true from=${option.from} to=${option.to}`] : [], label)
    assert.equal(lines.length, why === 'unavailable' || option ? 2 : 1, label)
    assert.deepEqual(state(), before, `${label}: CLI changed the repository`)
  }
  // A ref other than the trusted origin/HEAD target never supplies the policy.
  for (const untrusted of ['refs/heads/main', 'HEAD']) {
    assert.match(escalationReport({ repo: diverged, defaultRef: untrusted, role: 'implementer', rigor: 'standard' }).unavailable ?? '', /is not the trusted/, `untrusted ref ${untrusted}`)
  }

  // #1915: refuse identical retry after no-required-artifact and offer only [role.*]-authorized escalation.
  const retryMonitorBin = join(assets, 'dev-flow-monitor.sh')
  const retryRunId = 'run-1915-retry-fixture'
  const retryBranch = 'feat/retry-fixture'
  const retryRev = git(diverged, 'rev-parse', `${ref}^{commit}`)
  const retryActive = execFileSync('bash', [retryMonitorBin, 'active-path', '--branch', retryBranch, '--repo-root', diverged], { encoding: 'utf8' }).trim()
  const retryState = execFileSync('bash', [retryMonitorBin, 'state-path', '--run-id', retryRunId, '--repo-root', diverged], { encoding: 'utf8' }).trim()
  mkdirSync(dirname(retryState), { recursive: true })
  writeFileSync(join(dirname(retryState), 'owner-slate'), 'fixture\n')
  writeFileSync(join(dirname(retryState), 'run.json'), JSON.stringify({
    schema: 2, run_id: retryRunId, outcome: null,
    dispatch_admission: { slate: 'fixture', working: 1, in_flight: 1, at: '2026-11-30T00:00:00Z' },
  }))
  execFileSync('bash', [retryMonitorBin, 'activate', '--active-state', retryActive, '--run-id', retryRunId,
    '--branch', retryBranch, '--expected-predecessor', 'absent', '--expected-generation', '0',
    '--registry-revision', retryRev, '--writer', 'feature-owner', '--repo-root', diverged], { encoding: 'utf8' })

  const preflightCli = join(assets, 'dispatch-preflight.mjs')
  const runPreflight = (extraArgs, repoPath = diverged) => spawnSync(process.execPath, [preflightCli, ...extraArgs], { cwd: repoPath, encoding: 'utf8' })
  // Partial retry context must fail closed; removed --state locator is rejected by CLI usage.
  const partialPreflight = runPreflight(['--run-id', retryRunId, diverged, ref, 'claude-code', 'integrator'])
  assert.notEqual(partialPreflight.status, 0, 'partial retry args must refuse')
  const legacyStateFlag = runPreflight(['--state', retryState, '--stage', 'integration', '--model', 'haiku', diverged, ref, 'claude-code', 'integrator', 'low'])
  assert.equal(legacyStateFlag.status, 2, 'single-locator contract rejects --state')

  // First attempt before any failure is permitted.
  const firstAttempt = runPreflight(['--rigor', 'standard', '--run-id', retryRunId, '--stage', 'integration', '--model', 'haiku', diverged, ref, 'claude-code', 'integrator', 'low'])
  assert.equal(firstAttempt.status, 0, firstAttempt.stderr)
  assert.equal(firstAttempt.stdout.trim(), 'ok')

  // #2482: explicit Codex CLI integrator selection passes trusted base preflight,
  // rejects invalid role/effort or untrusted refs, and keeps the Claude default intact.
  const defaultResolved = resolvePolicy(parseToml(policySource))
  assert.deepEqual(defaultResolved.roles.integrator.harnesses, ['claude-code'], 'default integrator harness must remain claude-code')
  assert.deepEqual(defaultResolved.roles.integrator.families, ['claude', 'gpt'], 'default integrator families must keep claude first')
  for (const [label, args] of [
    ['codex-cli integrator high (plain)', [diverged, ref, 'codex-cli', 'integrator', 'high']],
    ['codex-cli integrator high (with retry context)', ['--rigor', 'standard', '--run-id', retryRunId, '--stage', 'integration', '--model', 'gpt-6-luna', diverged, ref, 'codex-cli', 'integrator', 'high']],
  ]) {
    const ok = runPreflight(args)
    assert.equal(ok.status, 0, `${label}: ${ok.stderr}`)
    assert.equal(ok.stdout.trim(), 'ok', label)
  }
  for (const [label, args, expected] of [
    ['codex-cli invalid role', [diverged, ref, 'codex-cli', 'bogus-role', 'high'], 'dispatch-preflight: unsupported-role'],
    ['codex-cli integrator invalid effort', [diverged, ref, 'codex-cli', 'integrator', 'minimal'], 'dispatch-preflight: unsupported-effort'],
    ['codex-cli integrator untrusted ref', [diverged, 'refs/heads/main', 'codex-cli', 'integrator', 'high'], 'dispatch-preflight: registry-snapshot-unavailable'],
  ]) {
    const denied = runPreflight(args)
    assert.equal(denied.status, 1, `${label}: expected refusal, got ${denied.status}: ${denied.stdout} ${denied.stderr}`)
    assert.equal(denied.stdout, '', label)
    assert.equal(denied.stderr.trimEnd().split('\n')[0], expected, label)
  }

  // Table: malformed/empty/null/wrong-version state, dangling symlink, and unknown run id must fail closed.
  const badStateRunId = 'run-1915-bad-state'
  const badStatePath = execFileSync('bash', [retryMonitorBin, 'state-path', '--run-id', badStateRunId, '--repo-root', diverged], { encoding: 'utf8' }).trim()
  mkdirSync(dirname(badStatePath), { recursive: true })
  writeFileSync(join(dirname(badStatePath), 'run.json'), JSON.stringify({
    schema: 2, run_id: badStateRunId, outcome: null,
    dispatch_admission: { slate: 'fixture', working: 1, in_flight: 1, at: '2026-11-30T00:00:00Z' },
  }))
  for (const [label, setupState, targetRun, expectedRefusal] of [
    ['empty object monitor state', () => writeFileSync(badStatePath, '{}'), badStateRunId, 'monitor-state-invalid'],
    ['null monitor state', () => writeFileSync(badStatePath, 'null'), badStateRunId, 'monitor-state-invalid'],
    ['wrong version monitor state', () => writeFileSync(badStatePath, JSON.stringify({ version: 99, actions: 'bad' })), badStateRunId, 'monitor-state-invalid'],
    ['false tuple in monitor state', () => writeFileSync(badStatePath, JSON.stringify({ version: 1, actions: [], agent_run_budget: { max_agent_runs: 4, reservations: [{ event: 'e1', ordinal: 1, tuple: false }] } })), badStateRunId, 'monitor-state-invalid'],
    ['dangling symlink monitor state', () => { rmSync(badStatePath, { force: true }); symlinkSync('/nonexistent/target/monitor.json', badStatePath) }, badStateRunId, 'monitor-state-invalid'],
    ['unknown run id', () => {}, 'run-1915-does-not-exist', 'unknown-run'],
  ]) {
    rmSync(badStatePath, { force: true })
    setupState()
    const cli = runPreflight(['--rigor', 'standard', '--run-id', targetRun, '--stage', 'integration', '--model', 'haiku', diverged, ref, 'claude-code', 'integrator', 'low'])
    assert.equal(cli.status, 1, `${label}: expected refusal, got ${cli.status}: ${cli.stdout} ${cli.stderr}`)
    assert.equal(cli.stdout, '', label)
    assert.deepEqual(cli.stderr.trimEnd().split('\n'), [`dispatch-preflight: ${expectedRefusal}`], label)
  }

  // Record first failures for each table case via reserve-agent-run + reconcile-agent-run.
  const recordNoArtifact = (eventId, tuple, ordinal) => {
    execFileSync('bash', [retryMonitorBin, 'reserve-agent-run', '--state', retryState, '--event', eventId,
      '--max-agent-runs', '20', '--writer', 'feature-owner', '--active-state', retryActive, '--run-id', retryRunId,
      '--branch', retryBranch, '--generation', '1', '--repo-root', diverged,
      '--harness', tuple.harness, '--model', tuple.model, '--effort', tuple.effort, '--role', tuple.role, '--stage', tuple.stage], { encoding: 'utf8' })
    const obsPath = join(temporary, `obs-${eventId}.json`)
    writeFileSync(obsPath, JSON.stringify({ event: eventId, status: 'no-required-artifact' }))
    execFileSync('bash', [retryMonitorBin, 'reconcile-agent-run', '--state', retryState, '--event', eventId,
      '--observed', obsPath, '--active-state', retryActive, '--run-id', retryRunId,
      '--branch', retryBranch, '--generation', '1', '--repo-root', diverged], { encoding: 'utf8' })
    const recorded = JSON.parse(readFileSync(retryState, 'utf8')).agent_run_budget.reservations.find((entry) => entry.event === eventId)
    assert.equal(recorded.ordinal, ordinal)
    assert.equal(recorded.outcome, 'no-required-artifact')
  }

  // Stage outside run vocabulary refuses; arbitrary or effort-suffixed launch model strings preflight without unsupported-model refusal.
  const badStage = runPreflight(['--rigor', 'standard', '--run-id', retryRunId, '--stage', 'integrate', '--model', 'haiku', diverged, ref, 'claude-code', 'integrator', 'low'])
  assert.equal(badStage.status, 1)
  assert.equal(badStage.stdout, '')
  assert.deepEqual(badStage.stderr.trimEnd().split('\n'), ['dispatch-preflight: unsupported-stage'])
  for (const [label, flags] of [
    ['gemini-4-hydrogen-high at effort high', ['--stage', 'implement', '--model', 'gemini-4-hydrogen-high', diverged, ref, 'antigravity', 'implementer', 'high']],
    ['gemini-3.8-flash-high at effort high', ['--stage', 'implement', '--model', 'gemini-3.8-flash-high', diverged, ref, 'antigravity', 'implementer', 'high']],
  ]) {
    const cli = runPreflight(['--rigor', 'standard', '--run-id', retryRunId, ...flags])
    assert.equal(cli.status, 0, `${label}: expected ok, got ${cli.status}: ${cli.stdout} ${cli.stderr}`)
    assert.equal(cli.stdout.trim(), 'ok', label)
  }

  const cases = [
    {
      label: 'allowed same-family escalation for integrator (claude-code/haiku -> standard sonnet); respelled claude-haiku-5-5 is a different tuple',
      eventId: 'evt-integrator-economy',
      rigor: 'standard',
      tuple: { harness: 'claude-code', model: 'haiku', effort: 'low', role: 'integrator', stage: 'integration' },
      differentTupleModels: ['claude-haiku-5-5'],
      expectedEscalation: 'dispatch-preflight: escalation-option role=integrator rigor=standard tier_escalation=true from=economy to=standard',
      escalatedModel: 'sonnet',
      differentStage: 'implement',
    },
    {
      label: 'launch id with effort suffix (gemini-4-hydrogen-high at effort high) offers standard -> frontier escalation',
      eventId: 'evt-impl-gemini-effort-suffix',
      rigor: 'standard',
      tuple: { harness: 'antigravity', model: 'gemini-4-hydrogen-high', effort: 'high', role: 'implementer', stage: 'implement' },
      expectedEscalation: 'dispatch-preflight: escalation-option role=implementer rigor=standard tier_escalation=true from=standard to=frontier',
      escalatedModel: 'gemini-4-argon-high',
    },
    {
      label: 'another version of the same model line (claude-fable-5-2 after claude-fable-5-1) is a different tuple; failed unknown/apex model says no escalation available',
      eventId: 'evt-impl-fable-5-1',
      rigor: 'standard',
      tuple: { harness: 'claude-code', model: 'claude-fable-5-1', effort: 'high', role: 'implementer', stage: 'implement' },
      differentTupleModels: ['claude-fable-5-2'],
      expectedEscalation: null,
    },
    {
      label: 'disallowed escalation when rigor disables tier_escalation (cursory)',
      eventId: 'evt-impl-cursory',
      rigor: 'cursory',
      tuple: { harness: 'claude-code', model: 'haiku', effort: 'medium', role: 'implementer', stage: 'implement' },
      expectedEscalation: null,
    },
    {
      label: 'disallowed escalation when [role.*].families excludes tuple family',
      eventId: 'evt-integrator-disallowed-family',
      rigor: 'standard',
      tuple: { harness: 'claude-code-qwen', model: 'flash', effort: '', role: 'integrator', stage: 'integration' },
      expectedEscalation: null,
    },
    {
      label: 'disallowed escalation when [role.*].harnesses excludes tuple harness',
      eventId: 'evt-impl-disallowed-harness',
      rigor: 'standard',
      tuple: { harness: 'claude-code-action', model: 'sonnet', effort: 'high', role: 'implementer', stage: 'implement' },
      expectedEscalation: null,
    },
    {
      label: 'disallowed escalation when family has no higher-tier model (no vendor switch)',
      eventId: 'evt-impl-no-higher-model',
      rigor: 'standard',
      tuple: { harness: 'claude-code-deepseek', model: 'flash', effort: 'high', role: 'implementer', stage: 'implement' },
      expectedEscalation: null,
    },
    {
      label: 'hyphenated model id after recorded failure at escalated rung says no escalation available',
      eventId: 'evt-integrator-already-escalated',
      rigor: 'standard',
      tuple: { harness: 'claude-code', model: 'claude-sonnet-5-5', effort: 'medium', role: 'integrator', stage: 'integration' },
      differentTupleModels: ['sonnet'],
      expectedEscalation: null,
    },
    {
      label: 'failed model below profile rung says no escalation available',
      eventId: 'evt-impl-below-profile',
      rigor: 'deep',
      tuple: { harness: 'claude-code', model: 'haiku', effort: 'high', role: 'implementer', stage: 'implement' },
      expectedEscalation: null,
    },
    {
      label: 'model that does not resolve in registry says no escalation available',
      eventId: 'evt-impl-unresolvable-model',
      rigor: 'standard',
      tuple: { harness: 'claude-code', model: 'custom-unregistered-model', effort: 'high', role: 'implementer', stage: 'implement' },
      expectedEscalation: null,
    },
  ]

  for (const [index, testCase] of cases.entries()) {
    const { label, eventId, rigor, tuple, differentTupleModels = [], expectedEscalation, escalatedModel, differentStage } = testCase
    recordNoArtifact(eventId, tuple, index + 1)
    const beforeState = readFileSync(retryState, 'utf8')
    const cli = runPreflight([
      '--rigor', rigor, '--run-id', retryRunId, '--stage', tuple.stage, '--model', tuple.model,
      diverged, ref, tuple.harness, tuple.role, tuple.effort,
    ])
    const lines = cli.stderr.trimEnd().split('\n')
    assert.equal(cli.status, 1, `${label}: expected refusal, got ${cli.status} stdout=${cli.stdout} stderr=${cli.stderr}`)
    assert.equal(cli.stdout, '', label)
    assert.equal(lines[0], 'dispatch-preflight: identical-retry-after-no-required-artifact', label)
    assert.deepEqual(lines.slice(1), [expectedEscalation ?? 'dispatch-preflight: escalation-unavailable: no escalation is available'], label)
    assert.equal(readFileSync(retryState, 'utf8'), beforeState, `${label}: preflight mutated monitor state`)
    for (const altModel of differentTupleModels) {
      const altCli = runPreflight([
        '--rigor', rigor, '--run-id', retryRunId, '--stage', tuple.stage, '--model', altModel,
        diverged, ref, tuple.harness, tuple.role, tuple.effort,
      ])
      assert.equal(altCli.status, 0, `${label} (${altModel}): expected ok for different tuple, got ${altCli.status}: ${altCli.stderr}`)
      assert.equal(altCli.stdout.trim(), 'ok', `${label} (${altModel})`)
    }
    if (escalatedModel) {
      const escalated = runPreflight([
        '--rigor', rigor, '--run-id', retryRunId, '--stage', tuple.stage, '--model', escalatedModel,
        diverged, ref, tuple.harness, tuple.role, tuple.effort,
      ])
      assert.equal(escalated.status, 0, `${label}: escalated tuple refused: ${escalated.stderr}`)
      assert.equal(escalated.stdout.trim(), 'ok', label)
    }
    if (differentStage) {
      const otherStage = runPreflight([
        '--rigor', rigor, '--run-id', retryRunId, '--stage', differentStage, '--model', tuple.model,
        diverged, ref, tuple.harness, tuple.role, tuple.effort,
      ])
      assert.equal(otherStage.status, 0, `${label}: different stage refused: ${otherStage.stderr}`)
      assert.equal(otherStage.stdout.trim(), 'ok', label)
    }
  }
  // Omitted --rigor reads the run's own policy.json rigor instead of defaulting to standard.
  const deepRunId = 'run-1915-deep-policy'
  const deepBranch = 'feat/deep-retry-fixture'
  const deepActive = execFileSync('bash', [retryMonitorBin, 'active-path', '--branch', deepBranch, '--repo-root', diverged], { encoding: 'utf8' }).trim()
  const deepState = execFileSync('bash', [retryMonitorBin, 'state-path', '--run-id', deepRunId, '--repo-root', diverged], { encoding: 'utf8' }).trim()
  mkdirSync(dirname(deepState), { recursive: true })
  writeFileSync(join(dirname(deepState), 'owner-slate'), 'fixture\n')
  writeFileSync(join(dirname(deepState), 'run.json'), JSON.stringify({
    schema: 2, run_id: deepRunId, outcome: null,
    dispatch_admission: { slate: 'fixture', working: 1, in_flight: 1, at: '2026-11-30T00:00:00Z' },
  }))
  writeFileSync(join(dirname(deepState), 'policy.json'), JSON.stringify(resolvePolicy(parseToml(policySource), { rigor: 'deep' })))
  execFileSync('bash', [retryMonitorBin, 'activate', '--active-state', deepActive, '--run-id', deepRunId,
    '--branch', deepBranch, '--expected-predecessor', 'absent', '--expected-generation', '0',
    '--registry-revision', retryRev, '--writer', 'feature-owner', '--repo-root', diverged], { encoding: 'utf8' })
  execFileSync('bash', [retryMonitorBin, 'reserve-agent-run', '--state', deepState, '--event', 'evt-deep-1',
    '--max-agent-runs', '10', '--writer', 'feature-owner', '--active-state', deepActive, '--run-id', deepRunId,
    '--branch', deepBranch, '--generation', '1', '--repo-root', diverged,
    '--harness', 'claude-code', '--model', 'opus', '--effort', 'high', '--role', 'implementer', '--stage', 'implement'], { encoding: 'utf8' })
  const deepObs = join(temporary, 'obs-deep-1.json')
  writeFileSync(deepObs, JSON.stringify({ event: 'evt-deep-1', status: 'no-required-artifact' }))
  execFileSync('bash', [retryMonitorBin, 'reconcile-agent-run', '--state', deepState, '--event', 'evt-deep-1',
    '--observed', deepObs, '--active-state', deepActive, '--run-id', deepRunId,
    '--branch', deepBranch, '--generation', '1', '--repo-root', diverged], { encoding: 'utf8' })
  const deepOmittedRigor = runPreflight([
    '--run-id', deepRunId, '--stage', 'implement', '--model', 'opus',
    diverged, ref, 'claude-code', 'implementer', 'high',
  ])
  assert.equal(deepOmittedRigor.status, 1)
  assert.deepEqual(deepOmittedRigor.stderr.trimEnd().split('\n'), [
    'dispatch-preflight: identical-retry-after-no-required-artifact',
    'dispatch-preflight: escalation-option role=implementer rigor=deep tier_escalation=true from=frontier to=apex',
  ])
  // Once the escalated tier (sonnet / standard) has also recorded no-required-artifact, retrying haiku says no escalation available.
  const exhausted = runPreflight([
    '--rigor', 'standard', '--run-id', retryRunId, '--stage', 'integration', '--model', 'haiku',
    diverged, ref, 'claude-code', 'integrator', 'low',
  ])
  assert.equal(exhausted.status, 1)
  assert.deepEqual(exhausted.stderr.trimEnd().split('\n'), [
    'dispatch-preflight: identical-retry-after-no-required-artifact',
    'dispatch-preflight: escalation-unavailable: no escalation is available',
  ])
}
{
  // Provisioning refuses two disagreeing model values, takes facts.codex_model_id or --model, and keeps legacy shape with neither.
  const fConflict = fixture()
  fConflict.facts.codex_model_id = 'gpt-6-luna'
  fConflict.saveFacts()
  refusal(fConflict, /facts\.codex_model_id \(gpt-6-luna\) disagrees with --model \(gpt-6\.1-sol\)/, command, [...fConflict.args(), '--model', 'gpt-6.1-sol'], 'disagreeing model values')

  const fFacts = fixture()
  fFacts.facts.codex_model_id = 'gpt-6.1-sol'
  fFacts.saveFacts()
  const provisionedFacts = JSON.parse(node(fFacts.repo, command, fFacts.args()))
  const monitorFacts = JSON.parse(readFileSync(join(provisionedFacts.record_directory, 'monitor.json'), 'utf8'))
  assert.deepEqual(monitorFacts.agent_run_budget.reservations[0].tuple, {
    harness: 'codex-cli',
    model: 'gpt-6.1-sol',
    effort: 'high',
    role: 'implementer',
    stage: 'implement',
  }, 'provisioned implementer reservation carries tuple from facts.codex_model_id')

  const fArg = fixture()
  fArg.facts.harness = 'antigravity'
  fArg.facts.codex_model_id = 'n/a'
  fArg.saveFacts()
  const provisionedArg = JSON.parse(node(fArg.repo, command, [...fArg.args(), '--model', 'gemini-4-hydrogen-high']))
  const monitorArg = JSON.parse(readFileSync(join(provisionedArg.record_directory, 'monitor.json'), 'utf8'))
  assert.deepEqual(monitorArg.agent_run_budget.reservations[0].tuple, {
    harness: 'antigravity',
    model: 'gemini-4-hydrogen-high',
    effort: 'high',
    role: 'implementer',
    stage: 'implement',
  }, 'provisioned implementer reservation carries tuple from --model when facts model is n/a')

  const fNone = fixture()
  fNone.facts.harness = 'claude-code-glm'
  fNone.facts.effort = ''
  fNone.facts.codex_model_id = 'n/a'
  fNone.saveFacts()
  const provisionedNone = JSON.parse(node(fNone.repo, command, fNone.args()))
  const monitorNone = JSON.parse(readFileSync(join(provisionedNone.record_directory, 'monitor.json'), 'utf8'))
  assert.deepEqual(monitorNone.agent_run_budget.reservations[0], {
    event: 'dispatch-l1-a1',
    ordinal: 1,
  }, 'provisioning with neither facts model nor --model keeps legacy tuple-less reservation')
}
{
  const f = fixture()
  f.facts.harness = 'missing'
  f.saveFacts()
  const worktrees = git(f.repo, 'worktree', 'list', '--porcelain')
  refusal(f, /dispatch-preflight: unsupported-harness/, command, f.args(), 'capability refusal precedes every provisioning write')
  assert.equal(git(f.repo, 'worktree', 'list', '--porcelain'), worktrees, 'preflight refusal must not create a worktree')
  assert.ok(!existsSync(join(f.root, 'runs', f.lane.run_id)), 'preflight refusal must not create a run or reservation')
  assert.ok(!existsSync(join(f.root, 'slates/s/orchestrator', f.lane.run_id)), 'preflight refusal must not create a brief')
  console.log('PASS: capability refusal precedes every provisioning write')
}
{ const f = fixture(); allCapabilityRefusals(f, 'l1', f.repo) }
{
  const f = fixture()
  f.facts.harness = 'claude-code-glm'
  f.facts.effort = ''
  f.saveFacts()
  const result = JSON.parse(node(f.repo, command, f.args()))
  assert.ok(existsSync(result.brief_path), 'empty effort for a harness without efforts must provision')
}


// Malformed facts and an absent default ref refuse by name before any write.
{
  const f = fixture()
  const args = f.args()
  writeFileSync(f.factsFile, 'null')
  refusal(f, /facts must be an object/, command, args)
}
{
  const f = fixture()
  const args = f.args()
  git(f.repo, 'symbolic-ref', '--delete', 'refs/remotes/origin/HEAD')
  refusal(f, /dispatch-preflight: registry-snapshot-unavailable/, command, args)
}

// The CLI reads only the remote default snapshot, not a candidate worktree file.
{
  const f = fixture()
  const preflight = join(assets, 'dispatch-preflight.mjs')
  writeFileSync(join(f.repo, 'agent-registry.json'), '{}')
  assert.equal(node(f.repo, preflight, [f.repo, 'refs/remotes/origin/main', 'codex-cli', 'implementer', 'high']), 'ok')
  const rejected = spawnSync(process.execPath, [preflight, f.repo, 'HEAD', 'codex-cli', 'implementer', 'high'], { cwd: f.repo, encoding: 'utf8' })
  assert.equal(rejected.status, 1)
  assert.match(rejected.stderr, /registry-snapshot-unavailable/)
}
{
  const f = fixture()
  f.facts.effort = 'invalid'
  f.saveFacts()
  refusal(f, /dispatch-preflight: unsupported-effort/)
}

// #1722: refusal precedes lane-init and every durable provisioning write.
{
  const f = fixture()
  cpSync(assets, join(f.repo, 'skills/orchestrate/assets'), { recursive: true })
  cpSync(support, join(f.repo, 'skills/dev-flow-support/assets'), { recursive: true })
  const localCommand = join(f.repo, 'skills/orchestrate/assets/provision-lane.mjs')
  writeFileSync(join(f.repo, '.skills-sync.yaml'), 'source:\n  ref: v1\n')
  git(f.repo, 'add', '.skills-sync.yaml', 'skills')
  git(f.repo, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qm', 'old pin')
  const old = git(f.repo, 'rev-parse', 'HEAD')
  writeFileSync(join(f.repo, '.skills-sync.yaml'), 'source:\n  ref: v2\n')
  git(f.repo, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qam', 'new pin')
  const tip = git(f.repo, 'rev-parse', 'HEAD')
  git(f.repo, 'update-ref', 'refs/remotes/origin/main', tip)
  git(f.repo, 'checkout', '-q', '--detach', old)
  refusal(f, new RegExp(`BLOCKER:.*${old}.*${tip}.*v1.*v2.*fetch origin.*merge --ff-only origin/main`), localCommand)
  git(f.repo, 'checkout', '-q', '--detach', tip)
  const checked = spawnSync('bash', [join(f.repo, 'skills/orchestrate/assets/dev-flow-monitor.sh'), 'check-assets'], { cwd: f.repo, encoding: 'utf8' })
  assert.equal(checked.status, 0, checked.stderr)
}


function capacityFixture(parallel, flight, issueOneUrl) {
  const f = fixture(flight, parallel, undefined, [], undefined, issueOneUrl)
  f.plan.policy.breadth.max_parallel_agents = parallel
  f.plan.lane_profiles[0].policy.breadth.max_parallel_agents = parallel
  f.plan.dispatcher.parallel_cap = parallel
  f.publish()
  return f
}
function addSecond(f) {
  node(f.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--issues', '1,2'])
  f.plan.issues.push({ number: 2, title: 'second', url: 'https://example.test/issues/2', verdict: 'valid', candidate_files: ['src/two'], blocked_by: [] })
  f.plan.lanes.push({ lane: 'l2', issue: 2, wave: 2, branch: 'lane-two', run_id: 'run-two', fence: ['src/two'], expansions: [] })
  f.plan.lane_profiles.push({ lane: 'l2', policy: structuredClone(f.plan.policy) })
  f.plan.waves.push({ number: 2, issues: [2] })
  f.publish()
  git(f.repo, 'switch', '-q', '-c', 'lane-two')
  f.facts.claim_handoff.branch = 'lane-two'; f.saveFacts()
}
function live(f, state) { writeFileSync(join(f.repo, 'github.json'), JSON.stringify(state)) }
{
  const f = fixture()
  f.lane.run_id = 'run-1-reserved'
  f.lane.expansions = []
  f.publish()
  f.args()
  refusal(f, /run run-1-reserved is reserved by locked slate s \(lane l1\)/, writer,
    ['solo-init', '--session', 'owner', '--run-id', 'run-1-reserved', '--issue', '1', '--title', 'fixture',
      '--url', 'https://github.com/owner/repo/issues/1', '--branch', 'lane-one', '--base', f.plan.base_sha,
      '--policy', f.policyFile, '--actor-id', '1', '--strategy-source', 'operator'])
  console.log('PASS: solo-init refuses a run reserved by a current slate plan')
}
// A retired lane's run record preserves ownership, including in another slate.
for (const otherSlate of [false, true]) {
  const f = fixture(undefined, 4, undefined, [], undefined, 'https://github.com/owner/repo/issues/1')
  f.lane.run_id = 'run-1-reserved'
  f.lane.expansions = []
  f.publish()
  process.env.PROVISION_RELEASE_UNCLAIMED = '1'
  const gateFile = join(f.repo, 'handoff-gate.json')
  writeFileSync(gateFile, JSON.stringify({ status: 'pass', condition: 'ready', head: 'a'.repeat(40), fingerprint: 'provision-gate' }))
  node(f.repo, join(support, 'plan-revise.mjs'), ['handoff', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--issue', '1', '--pr', '101', '--check-result', gateFile, '--reason', 'fixture handoff', '--at', at])
  delete process.env.PROVISION_RELEASE_UNCLAIMED
  if (otherSlate) {
    const document = JSON.parse(readFileSync(f.planFile, 'utf8'))
    document.slate_id = 'second'
    mkdirSync(join(f.root, 'slates/second'), { recursive: true })
    writeFileSync(join(f.root, 'slates/second/plan.json'), JSON.stringify(document))
    // Leave the plan only under the unlocked second slate.
    rmSync(join(f.root, 'slates/s/plan.json'))
  }
  f.args()
  const soloArgs = ['solo-init', '--session', 'owner', '--run-id', 'run-1-reserved', '--issue', '1', '--title', 'fixture',
    '--url', 'https://github.com/owner/repo/issues/1', '--branch', 'lane-one', '--base', f.plan.base_sha,
    '--policy', f.policyFile, '--actor-id', '1', '--strategy-source', 'operator']
  const runDir = join(f.root, 'runs/run-1-reserved')
  if (otherSlate) {
    assert.equal(existsSync(runDir), false)
    // A missing solo lock is now the next precondition, after checking the run ID.
    refusal(f, /is unlocked; run lock acquire/, writer, soloArgs, 'unlocked plan without a run')
  }
  const owner = otherSlate ? 'second' : 's'
  mkdirSync(runDir, { recursive: true })
  writeFileSync(join(runDir, 'owner-slate'), `${owner}\n`)
  refusal(f, new RegExp(`run run-1-reserved is owned by slate ${owner}`), writer, soloArgs)
}
console.log('PASS: solo-init refuses historical reservations across slates')
// Fence completeness is checked before any durable provisioning state exists.
function addFenceConsumer(f) {
  mkdirSync(join(f.repo, 'src'), { recursive: true })
  mkdirSync(join(f.repo, 'scripts'), { recursive: true })
  writeFileSync(join(f.repo, 'src/one'), 'fixture surface\n')
  writeFileSync(join(f.repo, 'scripts/test-one.sh'), 'assert src/one\n')
  git(f.repo, 'add', 'scripts/test-one.sh')
}
const incompleteFence = fixture()
addFenceConsumer(incompleteFence)
refusal(incompleteFence, /missing: scripts\/test-one\.sh/)
const mixedFailure = fixture(undefined, 4, undefined, ['src/planned'])
addFenceConsumer(mixedFailure)
refusal(mixedFailure, /(?=[\s\S]*missing: scripts\/test-one\.sh)(?=[\s\S]*incomplete: src\/planned)/)
const completeFence = fixture()
addFenceConsumer(completeFence)
completeFence.lane.expansions.push({ path: 'scripts/test-one.sh', at, reason: 'test coverage' })
completeFence.publish()
node(completeFence.repo, command, completeFence.args())
const recordedWaiver = fixture()
addFenceConsumer(recordedWaiver)
recordedWaiver.publish('fence-waiver: l1 scripts/test-one.sh: orchestrator accepts omission')
node(recordedWaiver.repo, command, recordedWaiver.args())
console.log('PASS: provisioning refuses missing fence consumers and accepts expansions or recorded waivers')

// #1799: fencing wiring does not pull in its test list or a second hop.
{
  const wiring = ['Taskfile.yml', 'Taskfile.yaml', 'Taskfile.dist.yml', 'Taskfile.dist.yaml', 'taskfiles/extra.yml', 'taskfiles/extra.yaml']
  const f = fixture(undefined, 4, undefined, [], [...wiring, 'src/one'])
  mkdirSync(join(f.repo, 'scripts'))
  mkdirSync(join(f.repo, 'taskfiles'))
  for (const path of wiring) writeFileSync(join(f.repo, path), 'scripts/test-wired.sh\n')
  writeFileSync(join(f.repo, 'scripts/test-wired.sh'), 'scripts/test-next.sh\n')
  writeFileSync(join(f.repo, 'scripts/test-next.sh'), 'fixture\n')
  writeFileSync(join(f.repo, 'scripts/test-asset.sh'), 'src/one\n')
  git(f.repo, 'add', ...wiring, 'scripts')
  refusal(f, /missing: scripts\/test-asset\.sh/)
  f.lane.expansions.push({ path: 'scripts/test-asset.sh', at, reason: 'asset validator' })
  f.publish()
  node(f.repo, command, f.args())
}
console.log('PASS: fenced wiring does not expand its test list during provisioning')

// #1792: lane-1734's original five paths reach a shared hub once. Adding
// that hub must not pull its own tests, consumers or documentation into scope.
{
  const original = [
    'ai/skills/universal/dev-flow-support/assets/run-record.mjs',
    'ai/skills/universal/dev-flow-support/assets/test-run-record.sh',
    'ai/skills/universal/orchestrate/assets/dev-flow-monitor.sh',
    'ai/skills/universal/orchestrate/assets/test-dev-flow-monitor.sh',
    'ai/skills/universal/orchestrate/SKILL.md',
  ]
  const f = fixture(undefined, 4, undefined, [], original)
  const files = new Map(original.map((path) => [path, 'fixture surface\n']))
  files.set('scripts/test-skills.sh', `${original.join('\n')}\nscripts/test-plan-revise.sh\n`)
  files.set('scripts/test-plan-revise.sh', 'fixture surface\n')
  files.set('scripts/validate-agent-registry.mjs', 'read("scripts/test-skills.sh")\n')
  files.set('ai/skills/README.md', `${original[4]}\nscripts/test-skills.sh\n`)
  files.set('Taskfile.yml', 'run: scripts/test-skills.sh\n')
  for (const [path, content] of files) {
    mkdirSync(resolve(f.repo, path, '..'), { recursive: true })
    writeFileSync(join(f.repo, path), content)
  }
  git(f.repo, 'add', ...files.keys())
  f.publish()
  const scan = () => spawnSync('bash', [join(assets, 'validator-dependency-scan.sh'),
    '--check-plan', f.planFile, '--lane', 'l1'], { cwd: f.repo, encoding: 'utf8' })
  const first = scan()
  assert.equal(first.status, 1, first.stderr)
  assert.deepEqual(first.stdout.split('\n').filter((line) => line.includes(': missing:'))
    .map((line) => line.split(': ')[2]), ['scripts/test-skills.sh'])
  f.lane.expansions.push({ path: 'scripts/test-skills.sh', at, reason: 'first-hop validator' })
  f.publish()
  const second = scan()
  assert.equal(second.status, 0, second.stdout + second.stderr)
  assert.ok(!second.stdout.includes('test-plan-revise.sh'), 'expansion became a new scan source')
  node(f.repo, command, f.args())
}

// A validator owned by another live lane asks for sequencing, never takeover.
{
  const f = fixture()
  addFenceConsumer(f)
  node(f.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--issues', '1,2'])
  f.plan.issues.push({ number: 2, title: 'validator owner', url: 'https://example.test/issues/2', verdict: 'valid', candidate_files: ['scripts/test-one.sh'], blocked_by: [] })
  f.plan.lanes.push({ lane: 'l2', issue: 2, wave: 2, branch: 'lane-two', run_id: 'run-two', fence: ['scripts/test-*.sh'], expansions: [] })
  f.plan.lane_profiles.push({ lane: 'l2', policy: structuredClone(f.plan.policy) })
  f.plan.waves.push({ number: 2, issues: [2] })
  f.publish()
  refusal(f, /shared-validator overlap: scripts\/test-one\.sh: owned by live lane l2; merge-order decision required/)
  // An omission waiver cannot resolve ownership.
  f.publish('fence-waiver: l1 scripts/test-one.sh: omission accepted')
  refusal(f, /shared-validator overlap:/)
  // Once its owner is done, ordinary first-hop coverage suffices.
  f.plan.issues[1].verdict = 'done'
  f.plan.lanes.pop()
  f.plan.waves.pop()
  f.plan.lane_profiles.pop()
  f.lane.expansions.push({ path: 'scripts/test-one.sh', at, reason: 'owner finished' })
  f.publish()
  node(f.repo, command, f.args())
}
console.log('PASS: lane-1734 converges after one expansion and shared validators require merge ordering')

// The public overlap writer unblocks a validator held in an expansion.
{
  const shared = 'scripts/test-one.sh'
  const f = fixture()
  addFenceConsumer(f)
  writeFileSync(join(f.repo, 'src/two'), `${shared}\n`)
  node(f.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--issues', '1,2'])
  f.lane.expansions.push({ path: shared, at, reason: 'accepted coverage' })
  f.plan.issues.push({ number: 2, title: 'validator owner', url: 'https://example.test/issues/2', verdict: 'valid', candidate_files: ['src/two'], blocked_by: [] })
  f.plan.lanes.push({ lane: 'l2', issue: 2, wave: 2, branch: 'lane-two', run_id: 'run-two', fence: ['src/two'], expansions: [] })
  f.plan.lane_profiles.push({ lane: 'l2', policy: structuredClone(f.plan.policy) })
  f.plan.waves.push({ number: 2, issues: [2] })
  f.facts.fence_notes = { [shared]: { l1: 'first section', l2: 'second section' } }
  git(f.repo, 'switch', '-c', 'lane-two')
  f.facts.claim_handoff.branch = 'lane-two'
  f.saveFacts(); f.publish()
  refusal(f, /shared-validator overlap:/, command, f.args('l2'))
  node(f.repo, join(support, 'plan-revise.mjs'), ['overlap', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--lane-a', 'l1', '--lane-b', 'l2', '--path', shared, '--resolution', 'serialize', '--before', '1', '--after', '2', '--reason', 'verified ordering', '--at', at])
  node(f.repo, command, f.args('l2'))
}
console.log('PASS: recorded expansion overlap unblocks provisioning')

// Challenge r1: an already approved merge order must unblock shared validators.
for (const resolution of ['serialize', 'split']) {
  const shared = 'scripts/test-one.sh'
  const f = fixture(undefined, 4, undefined, [shared])
  addFenceConsumer(f)
  writeFileSync(join(f.repo, 'src/one'), `${shared}\n`)
  node(f.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--issues', '1,2'])
  f.plan.issues[0].candidate_files.push(shared)
  f.plan.issues.push({ number: 2, title: 'shared validator', url: 'https://example.test/issues/2', verdict: 'valid', candidate_files: [shared], blocked_by: [] })
  f.plan.lanes.push({ lane: 'l2', issue: 2, wave: 2, branch: 'lane-two', run_id: 'run-two', fence: [shared], expansions: [] })
  f.plan.lane_profiles.push({ lane: 'l2', policy: structuredClone(f.plan.policy) })
  f.plan.waves.push({ number: 2, issues: [2] })
  f.plan.overlaps.push({ issue_a: 1, issue_b: 2, paths: [shared], resolution, merge_dependency: { before: 1, after: 2 } })
  f.facts.fence_notes = { [shared]: { l1: 'first assertion section', l2: 'second assertion section' } }
  f.saveFacts(); f.publish()
  const result = JSON.parse(node(f.repo, command, f.args()))
  assert.ok(readFileSync(result.brief_path, 'utf8').includes(`resolution ${resolution}; #1 merges before #2`))
}
console.log('PASS: approved serialize and split resolutions provision shared validators')



// A claim remains Working even after a run ends, until the label is removed.
for (const outcome of ['ready-for-review', 'capped', 'escalated', 'abandoned']) {
  const f = capacityFixture(1, 1)
  node(f.repo, command, f.args())
  if (outcome === 'ready-for-review') {
    for (const stage of ['claim', 'implement', 'verify', 'challenge', 'review', 'security', 'integration']) {
      node(f.repo, writer, ['transition', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
        '--run-id', 'run-one', '--stage', stage, ...(stage === 'claim' ? [] : ['--exit', 'fixture gate passed']), '--at', at, ...advanceBinding(f.repo, 'run-one', ADVANCE_FROM[stage])])
    }
    node(f.repo, writer, ['bind-pr', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
      '--run-id', 'run-one', '--number', '101', '--url', 'https://example.test/pull/101', '--at', at])
    node(f.repo, writer, ['promote', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
      '--run-id', 'run-one', '--head', f.plan.base_sha, '--fingerprint', 'fixture', '--gate', (writeFileSync(join(f.repo, 'readiness-pass.json'), JSON.stringify({status: 'pass', condition: 'ready', head: f.plan.base_sha, fingerprint: 'fixture'})), join(f.repo, 'readiness-pass.json')), '--at', at])
    live(f, { 'https://example.test/pull/101': { state: 'MERGED' } })
  } else {
    node(f.repo, writer, ['transition', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
      '--run-id', 'run-one', '--stage', 'claim', '--at', at])
    node(f.repo, writer, ['close', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
      '--run-id', 'run-one', '--outcome', outcome, '--exit', 'fixture terminal run', '--at', at])
  }
  addSecond(f)
  refusal(f, /max_parallel_agents 1/, command, f.args('l2'))
  live(f, { 'https://example.test/issues/1': { state: 'OPEN', labels: [] }, 'https://example.test/pull/101': { state: 'MERGED' } })
  node(f.repo, command, f.args('l2'))
}
console.log('PASS: terminal runs retain a claimed working slot until claim removal')

const closedIssue = capacityFixture(1, 1)
node(closedIssue.repo, command, closedIssue.args())
addSecond(closedIssue)
closedIssue.plan.issues[0].pr = 101
closedIssue.publish()
live(closedIssue, { 'https://example.test/issues/1': { state: 'CLOSED', labels: [{ name: 'claim:gpt' }] } })
node(closedIssue.repo, command, closedIssue.args('l2'))
console.log('PASS: a closed issue releases its working slot')

for (const ceiling of ['working', 'in-flight']) {
  const f = capacityFixture(1, 1)
  node(f.repo, command, f.args())
  const liveRun = JSON.parse(readFileSync(join(f.root, 'runs/run-one/run.json')))
  addSecond(f)
  if (ceiling === 'in-flight') {
    node(f.repo, writer, ['transition', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
      '--run-id', 'run-one', '--stage', 'claim', '--at', at])
    node(f.repo, writer, ['close', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
      '--run-id', 'run-one', '--outcome', 'abandoned', '--exit', 'fixture terminal run', '--at', at])
    f.plan.issues[0].pr = 101; f.publish()
    live(f, { 'https://example.test/issues/1': { state: 'OPEN', labels: [] } })
  }
  f.args('l2') // Materialize the candidate's resolved policy.
  const pattern = ceiling === 'working' ? /max_parallel_agents 1: working 2, in-flight 2/ : /max_in_flight 1: working 1, in-flight 2/
  refusal(f, pattern, writer, ['lane-init', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
    '--lane', 'l2', '--policy', f.policyFile, '--at', at])
  const monitor = join(assets, 'dev-flow-monitor.sh')
  const active = execFileSync('bash', [monitor, 'active-path', '--repo-root', f.repo, '--branch', 'lane-two'], { encoding: 'utf8' }).trim()
  const before = snapshot(f.root)
  const result = spawnSync('bash', [monitor, 'activate', '--repo-root', f.repo, '--active-state', active,
    '--run-id', 'run-two', '--branch', 'lane-two', '--expected-predecessor', 'absent', '--expected-generation', '0',
    '--registry-revision', f.plan.base_sha, '--writer', 'feature-owner'], { cwd: f.repo, encoding: 'utf8' })
  assert.equal(result.status, 2, result.stderr) // Monitor refusals use exit 2.
  assert.match(result.stderr, /dispatch admission/)
  assert.deepEqual(snapshot(f.root), before, 'refused monitor activation changed durable state')
  for (const name of ['run.json', 'owner-slate', 'policy.json']) {
    assert.ok(!existsSync(join(f.root, 'runs/run-two', name)), `${name} survived capacity refusal`)
  }
  // An older, valid run record is readable but cannot be newly activated without admission.
  const unadmitted = structuredClone(liveRun)
  unadmitted.run_id = 'run-two'
  delete unadmitted.dispatch_admission
  mkdirSync(join(f.root, 'runs/run-two'), { recursive: true })
  writeFileSync(join(f.root, 'runs/run-two/run.json'), JSON.stringify(unadmitted))
  const unadmittedBefore = snapshot(f.root)
  const unadmittedActivation = spawnSync('bash', [monitor, 'activate', '--repo-root', f.repo, '--active-state', active,
    '--run-id', 'run-two', '--branch', 'lane-two', '--expected-predecessor', 'absent', '--expected-generation', '0',
    '--registry-revision', f.plan.base_sha, '--writer', 'feature-owner'], { cwd: f.repo, encoding: 'utf8' })
  assert.equal(unadmittedActivation.status, 2, unadmittedActivation.stderr)
  assert.match(unadmittedActivation.stderr, /dispatch admission/)
  assert.deepEqual(snapshot(f.root), unadmittedBefore)
  rmSync(join(f.root, 'runs/run-two'), { recursive: true })
  if (ceiling === 'working') {
    node(f.repo, writer, ['transition', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
      '--run-id', 'run-one', '--stage', 'claim', '--at', at])
    node(f.repo, writer, ['close', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
      '--run-id', 'run-one', '--outcome', 'abandoned', '--exit', 'fixture terminal run', '--at', at])
  }
  live(f, { 'https://example.test/issues/1': { state: 'CLOSED', labels: [] } })
  node(f.repo, writer, ['lane-init', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
    '--lane', 'l2', '--policy', f.policyFile, '--at', at])
  const record = JSON.parse(readFileSync(join(f.root, 'runs/run-two/run.json')))
  assert.deepEqual(record.dispatch_admission, { slate: 's', working: 1, in_flight: 1, at })
  // Neither a missing plan nor unavailable GitHub may turn activation into a second admission.
  rmSync(f.planFile)
  live(f, { 'https://example.test/issues/2': 'unavailable' })
  execFileSync('bash', [monitor, 'activate', '--repo-root', f.repo, '--active-state', active,
    '--run-id', 'run-two', '--branch', 'lane-two', '--expected-predecessor', 'absent', '--expected-generation', '0',
    '--registry-revision', f.plan.base_sha, '--writer', 'feature-owner'], { cwd: f.repo, stdio: 'pipe' })
}
console.log('PASS: lane-init refuses without state, retries after capacity frees, and activation requires admission without capacity reads')

for (const damage of ['missing', 'unreadable', 'mismatched']) {
  const f = capacityFixture(1, 1)
  f.args()
  if (damage === 'missing') rmSync(f.planFile)
  else if (damage === 'unreadable') writeFileSync(f.planFile, '{')
  else {
    const document = JSON.parse(readFileSync(f.planFile))
    document.slate_id = 'another-slate'
    writeFileSync(f.planFile, JSON.stringify(document))
  }
  refusal(f, /owner plan|invalid|slate_id|cannot read valid JSON/, writer, ['lane-init', '--slate', 's',
    '--session', 'owner', '--owner-token', f.token, '--lane', 'l1', '--policy', f.policyFile, '--at', at])
}
console.log('PASS: missing, unreadable and mismatched owner plans refuse admission without writes')

const missingIssue = capacityFixture(1, 1)
node(missingIssue.repo, command, missingIssue.args())
addSecond(missingIssue)
// Simulate a retained historical lane with a missing issue identity, bypassing
// fixture validation to exercise the runtime refusal on a damaged revision.
const damaged = JSON.parse(readFileSync(missingIssue.planFile))
for (const revision of damaged.revisions) {
  if (!revision.plan.lanes.some((lane) => lane.run_id === 'run-one')) continue
  revision.plan.issues = revision.plan.issues.filter((issue) => issue.number !== 1)
}
// The shared counter accepts a supplied plan but reads historical bindings.
writeFileSync(missingIssue.planFile, JSON.stringify(damaged))
const { assertDispatchCapacity } = await import(writer)
assert.throws(() => assertDispatchCapacity(missingIssue.root, missingIssue.plan, missingIssue.plan.lanes[1], 's'),
  (error) => error.name !== 'TypeError' && /missing issue|validation/.test(error.message))
console.log('PASS: a missing historical issue refuses cleanly instead of throwing TypeError')

// #2659: the real provisional admission counts the candidate once against both numeric limits.
{
  const f = fixture(undefined, undefined, undefined, [], undefined, undefined, false, { 'parallel-lanes': 2, 'in-flight': 6 })
  assert.deepEqual(f.plan.policy.breadth, { max_parallel_agents: 2, max_in_flight: 6, max_agent_runs: 6 })
  node(f.repo, command, f.args())
  addSecond(f)
  node(f.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--issues', '1,2,3,4,5,6,7'])
  const states = {}
  f.plan.merge_queue = []
  for (const number of [3, 4, 5, 6, 7]) {
    const url = `https://example.test/issues/${number}`, pr = 100 + number
    f.plan.issues.push({ number, title: 'delivery', url, verdict: 'handed-off', candidate_files: [], blocked_by: [], pr })
    f.plan.merge_queue.push({ issue: number, pr })
    states[url] = { state: 'OPEN', labels: [] }
  }
  f.publish()
  live(f, { ...states, 'https://example.test/issues/3': { state: 'OPEN', labels: [{ name: 'claim:gpt' }] },
    'https://example.test/pull/106': { state: 'MERGED' }, 'https://example.test/pull/107': { state: 'CLOSED' } })
  refusal(f, /max_parallel_agents 2: working 3, in-flight 5/, command, f.args('l2'))
  live(f, states)
  refusal(f, /max_in_flight 6: working 2, in-flight 7/, command, f.args('l2'))
  live(f, { ...states, 'https://example.test/pull/107': { state: 'CLOSED' } })
  const admitted = JSON.parse(node(f.repo, command, f.args('l2')))
  const { dispatch_admission: counted } = JSON.parse(readFileSync(join(admitted.record_directory, 'run.json')))
  assert.deepEqual([counted.working, counted.in_flight], [2, 6])
}
for (const deep of [false, true]) {
  const f = fixture(undefined, undefined, undefined, [], undefined, undefined, false,
    deep ? { 'parallel-lanes': 2 } : { 'agent-runs': 1 }, deep ? 'deep' : undefined)
  const cap = deep ? 20 : 1
  if (deep) assert.equal(f.plan.policy.breadth.max_agent_runs, 6)
  const result = JSON.parse(node(f.repo, command, f.args()))
  const state = join(result.record_directory, 'monitor.json')
  const reserve = (event) => spawnSync('bash', [join(assets, 'dev-flow-monitor.sh'), 'reserve-agent-run', '--state', state,
    '--event', event, '--max-agent-runs', String(cap), '--writer', 'feature-owner', '--active-state', result.active_state_path,
    '--run-id', 'run-one', '--branch', 'lane-one', '--generation', '1', '--repo-root', f.repo,
    '--harness', 'codex-cli', '--model', 'fixture-model', '--effort', 'high', '--role', 'implementer', '--stage', 'implement'], { cwd: f.repo, encoding: 'utf8' })
  if (deep) {
    for (let n = 2; n <= 7; n++) assert.equal(reserve(`remediation-${n}`).status, 0)
    assert.equal(JSON.parse(readFileSync(state)).agent_run_budget.reservations.length, 7)
    continue
  }
  assert.match(reserve('dispatch-l1-a1').stdout, /adopt agent-run dispatch-l1-a1 1\/1/)
  const second = reserve('remediation-1')
  assert.equal(second.status, 2)
  assert.match(second.stdout + second.stderr, /agent-run budget exhausted \(1\/1\)/)
  assert.equal(JSON.parse(readFileSync(state)).agent_run_budget.reservations.length, 1)
}
console.log('PASS: numeric intake enforces working, in-flight and per-issue reservations')

const cappedWorking = capacityFixture(1, 3)
node(cappedWorking.repo, command, cappedWorking.args())
addSecond(cappedWorking)
const duplicateSlate = JSON.parse(readFileSync(cappedWorking.planFile))
duplicateSlate.slate_id = 'another'
mkdirSync(join(cappedWorking.root, 'slates/another'))
writeFileSync(join(cappedWorking.root, 'slates/another/plan.json'), JSON.stringify(duplicateSlate))
refusal(cappedWorking, /max_parallel_agents 1: working 2, in-flight 2/, command, cappedWorking.args('l2'))
live(cappedWorking, { 'https://example.test/issues/1': { state: 'OPEN', labels: [{ name: 'slated' }] } })
refusal(cappedWorking, /max_parallel_agents 1: working 2, in-flight 1/, command, cappedWorking.args('l2'))
console.log('PASS: admitted unclaimed run retains its working slot')

for (const binding of ['issue', 'queue', 'run']) {
  const f = capacityFixture(2, 2)
  const first = JSON.parse(node(f.repo, command, f.args()))
  addSecond(f)
  // A second handed-off delivery occupies the other in-flight slot, but no
  // working slot. The planned second lane is still undispatched.
  node(f.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--issues', '1,2,3'])
  f.plan.issues.push({ number: 3, title: 'delivery', url: 'https://example.test/issues/3', verdict: 'handed-off', candidate_files: [], blocked_by: [], pr: 103 })
  f.plan.merge_queue = [{ issue: 3, pr: 103 }]
  if (binding === 'issue') f.plan.issues[0].pr = 101
  else if (binding === 'queue') {
    f.plan.issues[0].verdict = 'handed-off'
    f.plan.lanes.shift(); f.plan.lane_profiles.shift()
    f.plan.merge_queue.unshift({ issue: 1, pr: 101 })
  } else {
    for (const stage of ['claim', 'implement', 'verify', 'challenge', 'review', 'security', 'integration']) {
      node(f.repo, writer, ['transition', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
        '--run-id', 'run-one', '--stage', stage, ...(stage === 'claim' ? [] : ['--exit', 'fixture gate passed']), '--at', at, ...advanceBinding(f.repo, 'run-one', ADVANCE_FROM[stage])])
    }
    node(f.repo, writer, ['bind-pr', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
      '--run-id', 'run-one', '--number', '101', '--url', 'https://example.test/pull/101', '--at', at])
  }
  f.publish()
  live(f, { 'https://example.test/issues/1': { state: 'OPEN', labels: [] }, 'https://example.test/issues/3': { state: 'OPEN', labels: [] } })
  refusal(f, binding === 'run' ? /max_in_flight 2: working 1, in-flight 3/ : /max_in_flight 2: working 2, in-flight 3/, command, f.args('l2'))
  live(f, { 'https://example.test/issues/1': { state: 'OPEN', labels: [] }, 'https://example.test/issues/3': { state: 'OPEN', labels: [] }, 'https://example.test/pull/101': { state: 'MERGED' } })
  node(f.repo, command, f.args('l2'))
  assert.ok(existsSync(join(first.record_directory, 'run.json')))
}
console.log('PASS: issue, queue-only and run PR bindings hold in-flight slots until closed/merged')

const remediating = capacityFixture(1, 2)
node(remediating.repo, command, remediating.args())
addSecond(remediating)
// addSecond moved the conductor to lane-two; retain lane-one's real worktree.
git(remediating.repo, 'worktree', 'add', '-q', join(temporary, 'remediation-lane-one'), 'lane-one')
for (const stage of ['claim', 'implement', 'verify', 'challenge', 'review', 'security', 'integration']) {
  node(remediating.repo, writer, ['transition', '--slate', 's', '--session', 'owner', '--owner-token', remediating.token,
    '--run-id', 'run-one', '--stage', stage, ...(stage === 'claim' ? [] : ['--exit', 'fixture gate passed']), '--at', at, ...advanceBinding(remediating.repo, 'run-one', ADVANCE_FROM[stage])])
}
// Remediation requires its original PR even when no reviewer was reserved.
node(remediating.repo, writer, ['bind-pr', '--slate', 's', '--session', 'owner', '--owner-token', remediating.token,
  '--run-id', 'run-one', '--number', '101', '--url', 'https://github.com/example/repo/pull/101', '--at', at])
node(remediating.repo, writer, ['transition', '--slate', 's', '--session', 'owner', '--owner-token', remediating.token,
  '--run-id', 'run-one', '--stage', 'implement', '--exit', 'fixture gate passed', '--at', at])
live(remediating, { 'https://example.test/issues/1': { state: 'OPEN', labels: [{ name: 'claim:gpt' }] } })
refusal(remediating, /max_parallel_agents 1/, command, remediating.args('l2'))
console.log('PASS: remediation holds the working slot after integration')

const handedOff = capacityFixture(1, 2)
node(handedOff.repo, command, handedOff.args())
addSecond(handedOff)
for (const stage of ['claim', 'implement', 'verify', 'challenge', 'review', 'security', 'integration']) {
  node(handedOff.repo, writer, ['transition', '--slate', 's', '--session', 'owner', '--owner-token', handedOff.token,
    '--run-id', 'run-one', '--stage', stage, ...(stage === 'claim' ? [] : ['--exit', 'fixture gate passed']), '--at', at, ...advanceBinding(handedOff.repo, 'run-one', ADVANCE_FROM[stage])])
}
live(handedOff, { 'https://example.test/issues/1': { state: 'OPEN', labels: [{ name: 'claim:gpt' }] } })
refusal(handedOff, /max_parallel_agents 1/, command, handedOff.args('l2'))
live(handedOff, { 'https://example.test/issues/1': { state: 'OPEN', labels: [] } })
node(handedOff.repo, command, handedOff.args('l2'))
live(handedOff, { 'https://example.test/issues/1': { state: 'OPEN', labels: [{ name: 'claim:gpt' }] } })
assert.throws(() => assertDispatchCapacity(handedOff.root, handedOff.plan, handedOff.plan.lanes[1], 's'), /max_parallel_agents 1/)
console.log('PASS: integration claim counts, removal releases, and resumed claim counts again')

const equal = capacityFixture(1, 1, 'https://github.com/owner/repo/issues/1')
node(equal.repo, command, equal.args())
addSecond(equal)
live(equal, { 'https://github.com/owner/repo/issues/1': { state: 'OPEN', labels: [] } })
for (const stage of ['claim', 'implement', 'verify', 'challenge', 'review', 'security', 'integration']) {
  node(equal.repo, writer, ['transition', '--slate', 's', '--session', 'owner', '--owner-token', equal.token,
    '--run-id', 'run-one', '--stage', stage, ...(stage === 'claim' ? [] : ['--exit', 'fixture gate passed']), '--at', at, ...advanceBinding(equal.repo, 'run-one', ADVANCE_FROM[stage])])
}
process.env.PROVISION_RELEASE_UNCLAIMED = '1'
const equalGateFile = join(equal.repo, 'handoff-gate.json')
writeFileSync(equalGateFile, JSON.stringify({ status: 'pass', condition: 'ready', head: 'a'.repeat(40), fingerprint: 'provision-gate' }))
node(equal.repo, join(support, 'plan-revise.mjs'), ['handoff', '--slate', 's', '--session', 'owner', '--owner-token', equal.token, '--issue', '1', '--pr', '101', '--check-result', equalGateFile, '--reason', 'verified boundary handoff', '--at', at])
delete process.env.PROVISION_RELEASE_UNCLAIMED
node(equal.repo, join(support, 'plan-revise.mjs'), ['wave-release', '--slate', 's', '--session', 'owner', '--owner-token', equal.token, '--wave', '2', '--reason', 'verified boundary handoff', '--at', at])
refusal(equal, /max_in_flight 1: working 1, in-flight 2/, command, equal.args('l2'))
console.log('PASS: equal-ceiling boundary handoff and released plan validate; only next dispatch refuses')

const legacyCapacity = capacityFixture(1)
node(legacyCapacity.repo, command, legacyCapacity.args())
addSecond(legacyCapacity)
refusal(legacyCapacity, /max_parallel_agents 1/, command, legacyCapacity.args('l2'))
console.log('PASS: legacy profiles remain readable and use the parallel ceiling at dispatch')

const unavailable = fixture()
live(unavailable, { 'https://example.test/issues/1': 'unavailable' })
refusal(unavailable, /indeterminate.*could not read issue/)
live(unavailable, { 'https://example.test/issues/1': { labels: [] } })
refusal(unavailable, /invalid issue state/)
console.log('PASS: failed and incomplete live reads refuse without durable writes')

const racing = capacityFixture(1, 3)
addSecond(racing)
git(racing.repo, 'switch', '-q', 'lane-one')
const secondTree = join(temporary, 'race-second-tree')
git(racing.repo, 'worktree', 'add', '-q', secondTree, 'lane-two')
const firstArgs = racing.args().map((arg) => arg === racing.policyFile ? join(racing.repo, 'first-policy.json') : arg)
writeFileSync(join(racing.repo, 'first-policy.json'), readFileSync(racing.policyFile))
racing.facts.claim_handoff.branch = 'lane-one'; racing.saveFacts()
writeFileSync(join(racing.repo, 'first-facts.json'), readFileSync(racing.factsFile))
firstArgs[firstArgs.indexOf('--facts') + 1] = join(racing.repo, 'first-facts.json')
const secondArgs = racing.args('l2')
racing.facts.worktree_path = secondTree; racing.facts.claim_handoff.branch = 'lane-two'; racing.saveFacts()
function dispatch(args) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [command, ...args], { cwd: racing.repo })
    let stderr = ''
    child.stdout.resume()
    child.stderr.on('data', (data) => { stderr += data })
    child.on('error', reject)
    child.on('close', (status) => resolve({ status, stderr }))
  })
}
const raced = await Promise.all([dispatch(firstArgs), dispatch(secondArgs)])
assert.deepEqual(raced.map((result) => result.status).sort(), [0, 1])
assert.match(raced.find((result) => result.status === 1).stderr, /max_parallel_agents 1: working 2/)
console.log('PASS: simultaneous provisioners in separate worktrees share one capacity slot')

// A slow scan must not hold the plan mutex, and its plan must remain current.
{
  const scanner = join(assets, 'validator-dependency-scan.sh')
  const realScanner = join(assets, 'validator-dependency-scan-real.sh')
  cpSync(scanner, realScanner)
  writeFileSync(scanner, `#!/usr/bin/env bash
set -euo pipefail
if [ -n "\${TEST_SCAN_SIGNAL:-}" ]; then
  : > "$TEST_SCAN_SIGNAL"
  while [ ! -e "$TEST_SCAN_RELEASE" ]; do sleep 0.1; done
fi
exec bash "$(dirname "$0")/validator-dependency-scan-real.sh" "$@"
`)
  async function waitForScan(signal) {
    const deadline = Date.now() + 120000
    while (!existsSync(signal)) {
      if (Date.now() > deadline) throw new Error('slow scan did not reach its barrier')
      await new Promise((resolve) => setTimeout(resolve, 100))
    }
  }
  function startSlow(f, args, signal, release) {
    return new Promise((resolve, reject) => {
      const child = spawn(process.execPath, [command, ...args], {
        cwd: f.repo, env: { ...process.env, TEST_SCAN_SIGNAL: signal, TEST_SCAN_RELEASE: release },
      })
      let stderr = '', stdout = ''
      child.stdout.on('data', (data) => { stdout += data })
      child.stderr.on('data', (data) => { stderr += data })
      child.on('error', reject)
      child.on('close', (status) => resolve({ status, stderr, stdout }))
    })
  }
  try {
    const slow = capacityFixture(1, 3)
    node(slow.repo, command, slow.args())
    addSecond(slow)
    const args = slow.args('l2')
    const before = snapshot(slow.root)
    const signal = join(temporary, 'slow-scan-started')
    const release = join(temporary, 'slow-scan-release')
    const pending = startSlow(slow, args, signal, release)
    await waitForScan(signal)
    const contender = spawnSync(process.execPath, [command, ...args], { cwd: slow.repo, encoding: 'utf8' })
    writeFileSync(release, '')
    const first = await pending
    assert.equal(contender.status, 1, contender.stderr)
    assert.match(contender.stderr, /max_parallel_agents 1: working 2/)
    assert.equal(first.status, 1, first.stderr)
    assert.match(first.stderr, /max_parallel_agents 1: working 2/)
    assert.deepEqual(snapshot(slow.root), before, 'slow scan refusal changed durable state')
    console.log('PASS: a slow scan does not hold the plan mutex against a capacity refusal')

    const revised = fixture()
    const revisedArgs = revised.args()
    const revisedSignal = join(temporary, 'revised-scan-started')
    const revisedRelease = join(temporary, 'revised-scan-release')
    const scanning = startSlow(revised, revisedArgs, revisedSignal, revisedRelease)
    await waitForScan(revisedSignal)
    revised.publish('plan changed during scan')
    const afterRevision = snapshot(revised.root)
    writeFileSync(revisedRelease, '')
    const result = await scanning
    assert.equal(result.status, 1, result.stderr)
    assert.match(result.stderr, /plan revised during the fence scan; retry/)
    assert.deepEqual(snapshot(revised.root), afterRevision, 'revised plan refusal changed durable state')
    console.log('PASS: a revision during the scan refuses before durable writes')

    const factsRace = fixture()
    const factsArgs = factsRace.args()
    const factsSignal = join(temporary, 'facts-scan-started')
    const factsRelease = join(temporary, 'facts-scan-release')
    const factsPending = startSlow(factsRace, factsArgs, factsSignal, factsRelease)
    await waitForScan(factsSignal)
    factsRace.facts.effort = 'invalid'
    factsRace.saveFacts()
    writeFileSync(factsRelease, '')
    const factsResult = await factsPending
    assert.equal(factsResult.status, 0, `facts snapshot race: ${factsResult.stderr}`)
    const factsBrief = readFileSync(JSON.parse(factsResult.stdout).brief_path, 'utf8')
    assert.match(factsBrief, /reasoning effort `high`/)
    assert.doesNotMatch(factsBrief, /reasoning effort `invalid`/)
    console.log('PASS: facts snapshot survives a rewrite during the scan')

  } finally {
    cpSync(realScanner, scanner)
    rmSync(realScanner, { force: true })
  }
}

// #1802: a profile derived from --policy provisions without a copied projection.
for (const operation of ['add-issue', 'done']) {
  const derived = fixture(undefined, 4, 'example/repo')
  derived.args() // Materialize complete devflow-policy resolve JSON.
  const addition = {
    issue: { number: 2, title: 'Resolved-policy addition', url: 'https://github.com/example/repo/issues/2', verdict: 'valid', candidate_files: ['src/two'], blocked_by: [] },
    lane: { lane: 'l2', issue: 2, wave: 1, branch: 'lane-two', run_id: 'run-two', fence: [{ path: 'src/two' }], expansions: [] },
  }
  const inputFile = join(derived.repo, 'addition.json')
  writeFileSync(inputFile, JSON.stringify(operation === 'done' ? { addition } : addition))
  node(derived.repo, join(support, 'plan-revise.mjs'), [operation, '--slate', 's', '--session', 'owner',
    '--owner-token', derived.token, '--input', inputFile, '--policy', derived.policyFile,
    ...(operation === 'done' ? ['--issue', '1'] : []), '--reason', 'resolved addition', '--at', at])
  const revised = JSON.parse(readFileSync(derived.planFile)).revisions.at(-1).plan
  Object.assign(derived.plan, revised)
  git(derived.repo, 'switch', '-qc', addition.lane.branch)
  derived.facts.claim_handoff.branch = addition.lane.branch
  derived.saveFacts()
  const result = JSON.parse(node(derived.repo, command, derived.args('l2')))
  assert.equal(result.run_id, 'run-two')
  assert.ok(existsSync(join(result.record_directory, 'run.json')))
  assert.equal(JSON.parse(readFileSync(join(result.record_directory, 'policy.json'))).rigor.level,
    revised.lane_profiles.find((entry) => entry.lane === 'l2').policy.rigor)
  node(derived.repo, validator, ['brief', result.brief_path])
}
console.log('PASS: add-issue and done accept resolved-policy files and their derived profiles provision')

const f = fixture()
for (const maxInFlight of [undefined, 15]) {
  const plan = structuredClone(f.plan)
  if (maxInFlight !== undefined) plan.lane_profiles[0].policy.breadth.max_in_flight = maxInFlight
  const { values, envelope } = buildBriefValues({ plan, lane: f.lane, facts: f.facts,
    nonce: 'breadth', at, generation: 1, active: '/tmp/active.json', runDir: '/tmp/run', defaultBranch: 'main' })
  assert.equal(envelope.breadth.max_in_flight, maxInFlight ?? 4)
  assert.equal(values['max-in-flight'], String(maxInFlight ?? 4))
  assert.ok(values['policy-projection'].includes(`"max_in_flight":${maxInFlight ?? 4}`))
}
const explicitBreadth = fixture(15)
const explicitArgs = explicitBreadth.args()
const explicitMismatch = JSON.parse(readFileSync(explicitBreadth.policyFile))
explicitMismatch.breadth.max_in_flight = 14
writeFileSync(explicitBreadth.policyFile, JSON.stringify(explicitMismatch))
refusal(explicitBreadth, /does not match the lane profile/, command, explicitArgs)
const explicitResult = JSON.parse(node(explicitBreadth.repo, command, explicitBreadth.args()))
assert.equal(JSON.parse(readFileSync(join(explicitResult.record_directory, 'policy.json'))).breadth.max_in_flight, 15)
const explicitBrief = readFileSync(explicitResult.brief_path, 'utf8')
assert.ok(explicitBrief.includes('"max_in_flight":15'))
node(explicitBreadth.repo, validator, ['brief', explicitResult.brief_path])
console.log('PASS: explicit in-flight ceiling provisions, is rendered and retained; mismatches refuse without writes')

refusal(f, /unknown lane/, command, f.args('missing'))
for (const mutate of [
  (full) => { delete full.tier_order },
  (full) => { full.tier_order.reverse() },
  (full) => { delete full.stages },
  (full) => { delete full.gates },
]) {
  const invalidArgs = f.args()
  const full = JSON.parse(readFileSync(f.policyFile))
  mutate(full)
  writeFileSync(f.policyFile, JSON.stringify(full))
  const initArgs = ['lane-init', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
    '--lane', 'l1', '--policy', f.policyFile, '--at', at]
  refusal(f, /not a complete resolved policy projection/, writer, initArgs)
  refusal(f, /not a complete resolved policy projection/, command, invalidArgs)
}
console.log('PASS: missing/reordered tier order and incomplete stages/gates are refused by lane-init and provisioning with no writes')
const mismatched = f.args()
const badPolicy = JSON.parse(readFileSync(f.policyFile))
// Differs from the profile's apex challenger, yet stays at or above the frontier implementer.
Object.assign(badPolicy.roles.challenger, { tier: 'frontier', profile_tier: 'frontier' })
writeFileSync(f.policyFile, JSON.stringify(badPolicy))
refusal(f, /does not match the lane profile/, command, mismatched)
f.facts.claim_handoff.branch = 'wrong-branch'; f.saveFacts()
const leasesBeforeFailure = snapshot(pool)
refusal(f, /rendered lane brief failed/)
assert.deepEqual(snapshot(pool), leasesBeforeFailure, 'invalid brief leaked a lease')
assert.ok(!readdirSync(join(f.repo, '.git')).some(name => name.startsWith('dev-flow-lease-')))
const preparedEnv = node(f.repo, command, ['lease', f.repo])
const heldBeforeFailure = snapshot(pool)
refusal(f, /rendered lane brief failed/)
assert.deepEqual(snapshot(pool), heldBeforeFailure, 'refused retry dropped an existing lease')
f.facts.claim_handoff.branch = f.lane.branch; f.saveFacts()
refusal(f, /owner token does not match/, command, f.args().map((v) => v === f.token ? 'wrong-token' : v))
// Keep the invalid calendar date beyond the deadline check so the writer sees it.
refusal(f, /candidate refused by.*run.*validation/, command, f.args().map((v) => v === at ? '2099-02-30T06:00:00Z' : v))
const first = JSON.parse(node(f.repo, command, f.args()))
assert.equal(first.launcher, preparedEnv)
assert.deepEqual(snapshot(pool), heldBeforeFailure, 'provisioning duplicated the worktree lease')
assert.equal(first.generation, 1)
assert.equal(first.record_directory, join(f.root, 'runs/run-one'))
assert.equal(first.brief_path, join(f.root, 'slates/s/orchestrator/run-one/a1/lane-brief.md'))
node(f.repo, validator, ['run', join(first.record_directory, 'run.json'), '--receipts', join(first.record_directory, 'run.json'), '--no-adjudications'])
node(f.repo, validator, ['brief', first.brief_path])
const run = JSON.parse(readFileSync(join(first.record_directory, 'run.json')))
assert.deepEqual(run.receipts, [])
assert.equal(readFileSync(join(first.record_directory, 'owner-slate'), 'utf8').trim(), 's')
const brief = readFileSync(first.brief_path, 'utf8')
assert.ok(brief.includes('An inserted {{branch}} remains literal.'))
assert.ok(brief.includes('Support {{branch}} and'))
assert.ok(brief.includes(new Date(Date.parse(at) + 90 * 60000).toISOString().replace('.000Z', 'Z')),
  'lane profile must override slate profile')
assert.ok(brief.includes('tests/one') && brief.includes('owned section'))
assert.ok(!brief.includes('reactivated lane: awaiting orchestrator instructions (#2399)') && !brief.includes('reactivated-lane -->'),
  'a fresh lane brief carries no reactivated-lane hold')
const pointer = JSON.parse(readFileSync(first.active_state_path))
assert.equal(pointer.run_id, 'run-one')
const budget = JSON.parse(readFileSync(join(first.record_directory, 'monitor.json'))).agent_run_budget
assert.equal(budget.max_agent_runs, 12)
assert.equal(budget.reservations.length, 1)
assert.equal(budget.reservations[0].event, 'dispatch-l1-a1')
const givenPolicy = JSON.parse(readFileSync(f.policyFile))
assert.deepEqual(JSON.parse(readFileSync(join(first.record_directory, 'policy.json'))),
  { ...givenPolicy, disclosures: [...givenPolicy.disclosures, { kind: 'operator pin', detail: 'maintainer fixture pin' }] })
for (const stage of ['claim', 'implement', 'verify', 'challenge']) {
  node(f.repo, writer, ['transition', '--slate', 's', '--session', 'owner', '--owner-token', f.token,
    '--run-id', 'run-one', '--stage', stage, ...(stage === 'claim' ? [] : ['--exit', 'fixture gate passed']), '--at', at])
}
const passFile = join(f.repo, 'challenge-pass.json')
const pass = {
  schema: 2, role: 'challenger', status: 'completed', head: f.plan.base_sha,
  produced_at: at, producer: { harness: 'codex-cli', model: 'gpt-6-astra', tier: 'apex' },
  run: { run_id: 'run-one', initiated_by: 'human' },
  payload: { stage: 'challenge', round: 1, reviewed_head: f.plan.base_sha,
    finder: 'codex-adversarial', slot: 'codex-adversarial', findings: [],
    counts: { P0: 0, P1: 0, P2: 0, P3: 0 },
    attack_scenarios: [{ id: 'as-1', description: 'fixture invariant check', outcome: 'held', finding_id: null }] },
}
const receiptArgs = ['receipt', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--run-id', 'run-one', '--pass', passFile]
writeFileSync(passFile, JSON.stringify({ ...pass, producer: { harness: 'codex-cli', model: 'gpt-6-luna', tier: 'economy' } }))
refusal(f, /producer tier "economy" is below/, writer, receiptArgs)
writeFileSync(passFile, JSON.stringify(pass))
assert.match(node(f.repo, writer, receiptArgs), /recorded pass receipt challenge-r1-codex-adversarial/)
console.log('PASS: provisioned lane accepts its configured challenge receipt and enforces producer tier')
refusal(f, /run.json already exists/)
console.log('PASS: complete provisioning, lane profile, literal substitution, all required input refusals preserve state')

const unwidened = fixture()
node(unwidened.repo, command, unwidened.args())
unwidened.plan.issues.push({ number: 2, title: 'unreserved lane', url: 'https://example.test/issues/2', verdict: 'valid', candidate_files: ['src/two'], blocked_by: [] })
unwidened.plan.lanes.push({ lane: 'l2', issue: 2, wave: 2, branch: 'lane-two', run_id: 'run-two', fence: ['src/two'], expansions: [] })
unwidened.plan.lane_profiles.push({ lane: 'l2', policy })
unwidened.plan.waves.push({ number: 2, issues: [2] })
unwidened.publish()
git(unwidened.repo, 'switch', '-q', '-c', 'lane-two')
unwidened.facts.claim_handoff.branch = 'lane-two'; unwidened.saveFacts()
refusal(unwidened, /outside the reserved scope/, command, unwidened.args('l2'))
console.log('PASS: unreserved added lane is refused with byte-unchanged durable record tree')

const deferredProvision = fixture()
const monitor = join(assets, 'dev-flow-monitor.sh')
const deferredRun = 'run-deferred-provision'
const deferredBranch = 'lane-one'
const deferredHead = git(deferredProvision.repo, 'rev-parse', 'HEAD')
const activeState = execFileSync('bash', [monitor, 'active-path', '--branch', deferredBranch,
  '--repo-root', deferredProvision.repo], { encoding: 'utf8' }).trim()
mkdirSync(join(deferredProvision.root, 'runs', deferredRun), { recursive: true })
writeFileSync(join(deferredProvision.root, 'runs', deferredRun, 'owner-slate'), 's\n')
writeFileSync(join(deferredProvision.root, 'runs', deferredRun, 'run.json'), JSON.stringify({
  schema: 2, run_id: deferredRun, outcome: null,
  dispatch_admission: { slate: 's', working: 1, in_flight: 1, at },
}))
execFileSync('bash', [monitor, 'activate', '--active-state', activeState,
  '--run-id', deferredRun, '--branch', deferredBranch, '--expected-predecessor', 'absent',
  '--expected-generation', '0',
  '--registry-revision', deferredHead, '--writer', 'feature-owner', '--repo-root', deferredProvision.repo],
{ stdio: 'ignore' })
const monitorState = execFileSync('bash', [monitor, 'state-path', '--run-id', deferredRun,
  '--repo-root', deferredProvision.repo], { encoding: 'utf8' }).trim()
execFileSync('bash', [monitor, 'reserve', '--state', monitorState, '--event', 'evt-provision',
  '--action', 'push', '--expected-head', deferredHead, '--writer', 'feature-owner',
  '--active-state', activeState, '--run-id', deferredRun, '--branch', deferredBranch,
  '--generation', '1', '--repo-root', deferredProvision.repo], { stdio: 'ignore' })
writeFileSync(join(monitorState, '..', 'run.json'),
  JSON.stringify({ schema: 2, run_id: deferredRun, outcome: 'abandoned' }))
refusal(deferredProvision, /activation refused:.*run-deferred-provision.*evt-provision.*cancel --state/)
console.log('PASS: provision-lane uses the shared activation guard for a deferred terminal reservation')

// Reservation widening precedes publishing the added-lane revision (#1410).
node(f.repo, writer, ['lock', 'acquire', '--slate', 'other', '--session', 'other', '--issues', '2'])
const widen = ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--issues', '1,2']
refusal(f, /already locked/, writer, widen)
const added = fixture()
node(added.repo, command, added.args())
const priorRun = readFileSync(join(added.root, 'runs/run-one/run.json'), 'utf8')
const widened = node(added.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', added.token, '--issues', '1,2'])
assert.equal(widened, '', 'widening must not mint or print another token')
const second = { lane: 'l2', issue: 2, wave: 2, branch: 'lane-two', run_id: 'run-two', fence: ['src/two'], expansions: [] }
added.plan.issues.push({ number: 2, title: 'added lane', url: 'https://example.test/issues/2', verdict: 'valid', candidate_files: ['src/two'], blocked_by: [] })
added.plan.lanes.push(second)
added.plan.lane_profiles.push({ lane: 'l2', policy })
added.plan.waves.push({ number: 2, issues: [2] })
// Direct fixture publication models #1410; provisioning does not write plans.
added.publish()
git(added.repo, 'switch', '-q', '-c', 'lane-two')
added.facts.claim_handoff.branch = 'lane-two'; added.saveFacts()
added.facts.claim_handoff.comment_id = 0; added.saveFacts()
refusal(added, /rendered lane brief failed/, command, added.args('l2'))
added.facts.claim_handoff.comment_id = 1; added.saveFacts()
const planBefore = readFileSync(added.planFile, 'utf8')
const result = JSON.parse(node(added.repo, command, added.args('l2')))
node(added.repo, writer, ['intervention', '--slate', 's', '--session', 'owner', '--owner-token', added.token,
  '--run-id', 'run-two', '--kind', 'asked', '--note', 'added lane provisioned through supported writers', '--at', at])
const addedRun = JSON.parse(readFileSync(join(result.record_directory, 'run.json')))
assert.equal(addedRun.interventions.length, 1)
assert.deepEqual(addedRun.receipts, [])
assert.equal(readFileSync(added.planFile, 'utf8'), planBefore)
assert.equal(readFileSync(join(added.root, 'runs/run-one/run.json'), 'utf8'), priorRun)
const addedBrief = readFileSync(result.brief_path, 'utf8')
assert.ok(addedBrief.includes('lane `l1`'))
assert.ok(!JSON.parse(addedBrief.match(/```json\n([^\n]+)\n```/)[1]).live_lane_overlaps.some((line) => line.includes('lane `l2`')))
console.log('PASS: nonempty slate, widen → fixture plan revision → added-lane provision → intervention')

// A plan without waves (harmon-devkit#2273) provisions and briefs a lane with
// no wave number anywhere, and its live-lane tuple still validates.
{
  const waveless = fixture(undefined, 4, undefined, [], undefined, undefined, true)
  node(waveless.repo, command, waveless.args())
  node(waveless.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', waveless.token, '--issues', '1,2'])
  waveless.plan.issues.push({ number: 2, title: 'ready issue', url: 'https://example.test/issues/2', verdict: 'valid', candidate_files: ['src/two'], blocked_by: [] })
  waveless.plan.lanes.push({ lane: 'l2', issue: 2, branch: 'lane-two', run_id: 'run-two', fence: ['src/two'], expansions: [] })
  waveless.plan.lane_profiles.push({ lane: 'l2', policy })
  waveless.publish()
  git(waveless.repo, 'switch', '-q', '-c', 'lane-two')
  waveless.facts.claim_handoff.branch = 'lane-two'; waveless.saveFacts()
  const provisioned = JSON.parse(node(waveless.repo, command, waveless.args('l2')))
  const brief = readFileSync(provisioned.brief_path, 'utf8')
  assert.deepEqual(JSON.parse(brief.match(/```json\n([^\n]+)\n```/)[1]).live_lane_overlaps,
    ['lane `l1` (#1, branch `lane-one`) has a disjoint effective fence.'])
  assert.ok(!/\bwave\b/i.test(brief), 'a wave-less lane brief names no wave')
  console.log('PASS: a plan without waves provisions a lane whose brief names no wave')
}

function withOther(fence, expansion, recorded = false) {
  const overlap = fixture()
  overlap.plan.issues.push({ number: 2, title: 'other', url: 'u', verdict: 'valid', candidate_files: recorded ? ['src/one'] : ['src/two'], blocked_by: [] })
  overlap.plan.lanes.push({ ...second, fence, expansions: [] })
  overlap.plan.lane_profiles.push({ lane: 'l2', policy })
  if (recorded) overlap.plan.overlaps.push({ issue_a: 1, issue_b: 2, paths: ['src/one'], resolution: 'serialize', merge_dependency: { before: 1, after: 2 } })
  overlap.plan.waves.push({ number: 2, issues: [2] }); overlap.publish()
  if (expansion) {
    overlap.plan.lanes[1].expansions.push({ path: expansion, at, reason: 'expansion overlaps l1' })
    overlap.publish()
  }
  return overlap
}
refusal(withOther(['src/one']), /effective fence overlaps live lane l2/)
refusal(withOther(['src/two'], 'src/one'), /effective fence overlaps live lane l2/)
refusal(withOther(['src/**']), /effective fence overlaps live lane l2/)
const overlap = withOther(['src/two'], 'tests/one')
refusal(overlap, /effective fence overlaps live lane l2/)
refusal(withOther(['src/one'], 'tests/one', true), /tests\/one \/ tests\/one; no plan-recorded overlap/)
console.log('PASS: an overlap recording path A does not authorize shared path B, with no writes')
const recorded = withOther(['src/one'], undefined, true)
recorded.facts.fence_notes = { 'src/one': { l1: 'Section One', l2: 'Section Two' } }; recorded.saveFacts()
node(recorded.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', recorded.token, '--issues', '1,2'])
const sharedResult = JSON.parse(node(recorded.repo, command, recorded.args()))
const sharedBrief = readFileSync(sharedResult.brief_path, 'utf8')
assert.ok(sharedBrief.includes('lane `l2`') && sharedBrief.includes('resolution serialize; #1 merges before #2'))
console.log('PASS: recorded serialize overlap provisions and carries its merge dependency')
assert.ok(sharedBrief.includes('src/one` (l1: Section One; l2: Section Two)'))
const split = withOther(['src/one'], undefined, true)
split.plan.overlaps[0].resolution = 'split'; split.publish()
node(split.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', split.token, '--issues', '1,2'])
refusal(split, /missing section notes for shared path src\/one/)
split.facts.fence_notes = { 'src/one': { l1: 'Lane one owns the First section' } }; split.saveFacts()
refusal(split, /missing section notes for shared path src\/one/)
split.facts.fence_notes['src/one'].l2 = 'Lane two owns the Second section'; split.saveFacts()
const splitFirst = JSON.parse(node(split.repo, command, split.args()))
git(split.repo, 'switch', '-q', '-c', 'lane-two')
split.facts.claim_handoff.branch = 'lane-two'; split.saveFacts()
const splitSecond = JSON.parse(node(split.repo, command, split.args('l2')))
for (const result of [splitFirst, splitSecond]) {
  const rendered = readFileSync(result.brief_path, 'utf8')
  assert.ok(rendered.includes('src/one` (') && rendered.includes('resolution split'))
  assert.ok(rendered.includes('l1: Lane one owns the First section'))
  assert.ok(rendered.includes('l2: Lane two owns the Second section'))
}
console.log('PASS: split overlap without both section notes refuses without writes; both briefs carry both shared-path boundaries')
assert.throws(() => assertDisjointFences({ ...overlap.plan, lanes: [
  { ...overlap.lane, fence: ['src/a*'] }, { ...second, fence: ['src/*b'] },
] }, { ...overlap.lane, fence: ['src/a*'] }), /effective fence overlaps/)
console.log('PASS: effective-fence overlap refusals include expansions and unmaterialized globs')

const invalid = fixture()
const doc = JSON.parse(readFileSync(invalid.planFile))
doc.revisions[0].digest = '0'.repeat(64)
writeFileSync(invalid.planFile, JSON.stringify(doc))
refusal(invalid, /failed.*validation/)
console.log('PASS: invalid plan chain preserves prior durable state')

const nested = fixture()
const subdir = join(nested.repo, 'nested')
mkdirSync(subdir)
const nestedResult = JSON.parse(node(subdir, command, nested.args()))
assert.equal(nestedResult.record_directory, join(nested.root, 'runs/run-one'))
node(nested.repo, validator, ['brief', nestedResult.brief_path])
console.log('PASS: invoking provisioning from a subdirectory finds the root registry and publishes a valid brief')

const { values } = buildBriefValues({ plan: added.plan, lane: second, facts: added.facts, nonce: 'a2', at,
  generation: 1, active: result.active_state_path, runDir: '/nonexistent/provision-fixture', defaultBranch: 'main' })
const template = join(temporary, 'template.md')
writeFileSync(template, readFileSync(join(assets, 'lane-brief.md'), 'utf8') + '\n{{unknown}}')
assert.throws(() => renderBrief(template, resolve(assets, '../SKILL.md'), values), /placeholder sets differ/)
const contaminated = { ...added.facts, live_lane_overlaps: ['copied prose'] }
assert.throws(() => buildBriefValues({ plan: added.plan, lane: second, facts: contaminated }), /unknown facts field/)
console.log('PASS: renderer checks catalog before insertion and facts cannot replace plan-owned values')
// Real independent histories, equal issue numbers and fences, conductor-owned state.
for (const [mapped, retryPrepared, replace] of [[false, false], [true, false], [false, true], [true, true], [true, true, true]]) {
  const f = fixture(undefined, 4, 'owner/a')
  const clone = join(temporary, `foreign-${++serial}`)
  mkdirSync(clone)
  git(clone, 'init', '-q', '-b', 'main')
  git(clone, 'remote', 'add', 'origin', 'git@github.com:owner/b.git')
  writeFileSync(join(clone, 'foreign.txt'), 'different history\n')
  mkdirSync(join(clone, 'src'))
  mkdirSync(join(clone, 'scripts'))
  writeFileSync(join(clone, 'src/one'), 'foreign surface\n')
  writeFileSync(join(clone, 'scripts/test-foreign.sh'), 'assert src/one\n')
  if (mapped) {
    writeFileSync(join(clone, 'Taskfile.yml'), "version: '3'\ntasks:\n  worktree:new:\n    cmds:\n      - bash scripts/prepare.sh {{.CLI_ARGS}}\n")
    writeFileSync(join(clone, 'scripts/prepare.sh'), `set -eu
lane="$1"; shift
[ "$1" = --branch ]; branch="$2"; shift 2
[ "$1" = --base ]; base="$2"
git worktree add -b "$branch" ".worktrees/$lane" "$base"
git -C ".worktrees/$lane" branch --set-upstream-to=origin/main
printf prepared > ".worktrees/$lane/prepared.fixture"
`)
  }
  git(clone, 'add', '.')
  git(clone, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qm', 'foreign base')
  let base = git(clone, 'rev-parse', 'HEAD')
  git(clone, 'update-ref', 'refs/remotes/origin/main', base)
  git(clone, 'symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main')
  const lane = { ...structuredClone(f.lane), repo: 'owner/b', lane: 'foreign-lane', branch: 'feat/foreign', run_id: 'run-1-foreign', base_sha: base, expansions: [] }
  f.plan.issues.push({ ...structuredClone(f.plan.issues[0]), repo: 'owner/b', url: 'https://github.com/owner/b/issues/1' })
  f.plan.repository_bases = [{ repo: 'owner/b', base_sha: base }]
  f.plan.lanes.push(lane)
  f.plan.lane_profiles.push({ lane: lane.lane, policy: structuredClone(f.plan.lane_profiles[0].policy) })
  if (mapped) {
    lane.wave = 2
    f.plan.waves.push({ number: 2, issues: ['owner/b#1'] })
  } else f.plan.waves[0].issues.push('owner/b#1')
  f.facts.worktree_path = join(clone, '.worktrees', lane.lane)
  f.facts.claim_handoff.branch = lane.branch
  f.publish(); f.saveFacts()
  node(f.repo, writer, ['lock', 'acquire', '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--issues', '1,owner/b#1'])
  allCapabilityRefusals(f, lane.lane, clone, f.facts.worktree_path)
  // Foreign dispatch is governed by the conductor, and refuses before worktree creation.
  assert.ok(!existsSync(join(clone, 'agent-registry.json')), 'foreign target must not have a registry')
  f.facts.harness = 'missing'
  f.saveFacts()
  const beforeWorktrees = git(clone, 'worktree', 'list', '--porcelain')
  refusal(f, /dispatch-preflight: unsupported-harness/, command, f.args(lane.lane))
  assert.equal(git(clone, 'worktree', 'list', '--porcelain'), beforeWorktrees, 'foreign refusal must not create a worktree')
  assert.ok(!existsSync(f.facts.worktree_path), 'foreign refusal created a worktree path')
  assert.ok(!existsSync(join(f.root, 'runs', lane.run_id)), 'foreign refusal created a run or reservation')
  assert.ok(!existsSync(join(f.root, 'slates/s/orchestrator', lane.run_id)), 'foreign refusal created a brief')
  f.facts.harness = 'codex-cli'
  f.saveFacts()
  console.log('PASS: foreign capability refusal precedes every provisioning write')
  // A missing repository and an explicitly wrong origin must fail before writes.
  const args = f.args(lane.lane)
  refusal(f, /no matching clone for owner\/b/, command, [...args, '--repo-root', `owner/b=${f.repo}`])
  const origin = 'git@github.com:owner/b.git'
  git(clone, 'remote', 'set-url', 'origin', 'git@github.com:owner/missing.git')
  refusal(f, /clone for owner\/b/, command, args)
  git(clone, 'remote', 'set-url', 'origin', origin)
  // Hide the test in the current checkout: the recorded base still contains
  // it, so an incomplete fence must still be rejected.
  git(clone, 'switch', '-qc', 'hide-validator')
  git(clone, 'rm', 'scripts/test-foreign.sh')
  git(clone, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qm', 'hide current-checkout validator')
  const foreignArgs = mapped ? [...args, '--repo-root', `owner/b=${clone}`] : args
  refusal(f, /missing: scripts\/test-foreign\.sh/, command, foreignArgs)
  assert.ok(existsSync(f.facts.worktree_path), 'scan must use the prepared lane worktree at base')
  assert.equal(git(f.facts.worktree_path, 'rev-parse', 'HEAD'), base)
  if (retryPrepared) {
    // Reuse the exact worktree retained by the failed scan. A successful
    // retry must not rerun worktree:new, which would fail on this existing tree.
    lane.expansions.push({ path: 'scripts/test-foreign.sh', at, reason: 'foreign repository consumer' })
    f.publish()
    if (!mapped) git(f.facts.worktree_path, 'branch', '--set-upstream-to=origin/main')
    assert.equal(upstreamMerge(f.facts.worktree_path, lane.branch), 'refs/heads/main', 'fixture must start with a default-branch upstream')
    if (replace) {
      const tree = f.facts.worktree_path
      const before = snapshot(pool)
      const marker = join(git(tree, 'rev-parse', '--absolute-git-dir'), 'dev-flow-preparation.json')
      const swap = change => spawnSync(process.execPath, ['--import', join(temporary, 'swap-checkout.mjs'), command, ...foreignArgs], {
        cwd: f.repo, encoding: 'utf8', env: { ...process.env, SWAP: change, TARGET_TREE: tree, MARKER: marker,
          TARGET_CLONE: clone, TARGET_BRANCH: lane.branch },
      })
      const missing = swap('marker')
      assert.notEqual(missing.status, 0)
      assert.match(missing.stderr, /preparation changed/)
      renameSync(marker + '.held', marker)
      const swapped = swap('identical')
      assert.equal(readFileSync(tree + '.swapped', 'utf8'), 'identical')
      assert.equal(git(tree, 'branch', '--show-current'), lane.branch)
      assert.equal(git(tree, 'rev-parse', 'HEAD'), base)
      assert.ok(!existsSync(join(tree, 'prepared.fixture')))
      assert.notEqual(swapped.status, 0, 'the replacement inherited foreign preparation')
      assert.match(swapped.stderr, /checkout changed|preparation changed/)
      assert.deepEqual(snapshot(pool), before)
      assert.ok(!existsSync(join(f.root, 'runs', lane.run_id)))
      git(clone, 'remote', 'set-url', 'origin', 'git@github.com:owner/retired-fixture.git')
      console.log('PASS: identical foreign replacement cannot borrow preparation from the scanned checkout')
      continue
    }
    const retried = JSON.parse(node(f.repo, command, foreignArgs))
    assert.equal(upstreamMerge(f.facts.worktree_path, lane.branch), '', 'retained worktree must lose its default-branch upstream')
    const retryBrief = readFileSync(retried.brief_path, 'utf8')
    assert.ok(retryBrief.includes(mapped ? 'task worktree:new prepared dependencies' : 'dependencies and hooks were NOT prepared'))
    assert.equal(retryBrief.includes('dependencies and hooks were NOT prepared'), !mapped)
    assert.equal(existsSync(join(f.facts.worktree_path, 'prepared.fixture')), mapped)
    assert.equal(git(f.facts.worktree_path, 'rev-parse', 'HEAD'), base)
    assert.equal(git(f.facts.worktree_path, 'branch', '--show-current'), lane.branch)
    git(clone, 'remote', 'set-url', 'origin', 'git@github.com:owner/retired-fixture.git')
    console.log(`PASS: retained ${mapped ? 'task-prepared' : 'unprepared'} worktree retry reports its preparation accurately`)
    continue
  }
  rmSync(join(f.facts.worktree_path, 'prepared.fixture'), { force: true })
  git(clone, 'worktree', 'remove', f.facts.worktree_path)
  git(clone, 'branch', '-D', lane.branch)
  lane.expansions.push({ path: 'scripts/test-foreign.sh', at, reason: 'foreign repository consumer' })
  f.publish()
  git(clone, 'switch', '-q', 'main')
  if (mapped) {
    const conductorLanes = structuredClone(f.plan.lanes.filter((entry) => !entry.repo))
    writeFileSync(join(clone, 'unrelated.txt'), 'new default head\n')
    git(clone, 'add', '.')
    git(clone, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qm', 'move foreign base')
    base = git(clone, 'rev-parse', 'HEAD')
    git(clone, 'update-ref', 'refs/remotes/origin/main', base)
    refusal(f, /tracking head differs/, command, [...args, '--repo-root', `owner/b=${clone}`])
    node(f.repo, join(support, 'plan-revise.mjs'), ['base-move', '--slate', 's', '--session', 'owner',
      '--owner-token', f.token, '--repo', 'owner/b', '--repo-root', clone,
      '--new-base', base, '--reason', 'foreign later-wave base moved'])
    const revised = JSON.parse(readFileSync(join(f.root, 'slates/s/plan.json'), 'utf8')).revisions.at(-1).plan
    assert.equal(revised.repository_bases.find((entry) => entry.repo === 'owner/b').base_sha, base)
    assert.equal(revised.base_sha, f.plan.base_sha)
    assert.deepEqual(revised.lanes.filter((entry) => !entry.repo), conductorLanes)
  }
  const result = JSON.parse(node(f.repo, command, mapped ? [...args, '--repo-root', `owner/b=${clone}`] : args))
  laneEnvironment(result, f.facts.worktree_path)
  assert.equal(git(f.facts.worktree_path, 'rev-parse', 'HEAD'), base)
  assert.equal(git(f.facts.worktree_path, 'branch', '--show-current'), lane.branch)
  assert.equal(upstreamMerge(f.facts.worktree_path, lane.branch), '', 'a provisioned lane branch must not track the default branch')
  assert.ok(result.record_directory.startsWith(f.root + '/'))
  assert.ok(result.brief_path.startsWith(f.root + '/'))
  assert.ok(!existsSync(join(clone, '.git/dev-flow-v2')), 'foreign clone must not own slate state')
  const brief = readFileSync(result.brief_path, 'utf8')
  assert.ok(brief.includes('Repository: `owner/b`'))
  assert.ok(brief.includes(mapped ? 'task worktree:new prepared dependencies' : 'dependencies and hooks were NOT prepared'))
  assert.equal(existsSync(join(f.facts.worktree_path, 'prepared.fixture')), mapped)
  const binding = JSON.parse(readFileSync(join(result.record_directory, 'branch.json'), 'utf8'))
  assert.equal(binding.repo, 'owner/b')
  assert.equal(binding.repo_root, clone)
  assert.ok(brief.includes('owner/a#1'), 'same-number other lane must retain its repository')
  assert.ok(brief.includes('https://github.com/owner/b/issues/1'))
  assert.ok(brief.includes(`"base_sha":"${base}"`))
  // Real pass/adjudication/ledger writers run from the conductor, whose
  // object database contains neither the foreign history nor its branch.
  const write = (operation, ...extra) => node(f.repo, writer, [operation, '--slate', 's', '--session', 'owner',
    '--owner-token', f.token, '--run-id', lane.run_id, ...extra])
  write('transition', '--stage', 'claim')
  for (const stage of ['implement', 'verify', 'challenge']) write('transition', '--stage', stage, '--exit', 'fixture complete')
  const passFile = join(f.repo, 'foreign-pass.json'), adjFile = join(f.repo, 'foreign-adjudication.json')
  const slot = JSON.parse(readFileSync(join(result.record_directory, 'policy.json'), 'utf8')).stages.challenge.finders[0]
  const pass = { schema: 2, role: 'challenger', status: 'completed', head: base, produced_at: new Date().toISOString(),
    producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: lane.run_id, initiated_by: 'human' },
    payload: { stage: 'challenge', round: 1, reviewed_head: base, finder: slot, slot, findings: [], counts: { P0: 0, P1: 0, P2: 0, P3: 0 },
      attack_scenarios: [{ id: 'foreign-branch', description: 'branch exists only in foreign clone', outcome: 'held', finding_id: null }] } }
  writeFileSync(passFile, JSON.stringify(pass))
  writeFileSync(adjFile, JSON.stringify({ schema: 2, run_id: lane.run_id, stage: 'challenge', round: 1, reviewed_head: base, adjudications: [] }))
  const recorder = resolve(assets, '../../review/assets/record-pass.sh')
  const recordArgs = [recorder, '--repo-root', f.repo, '--slate', 's', '--session', 'owner', '--owner-token', f.token,
    '--run-id', lane.run_id, '--pass', passFile, '--head', base, '--policy', resolve(assets, '../../../../../.devflow.toml'), '--adjudication', adjFile]
  const recorded = spawnSync('bash', recordArgs, { cwd: f.repo, encoding: 'utf8' })
  assert.equal(recorded.status, 20, recorded.stdout + recorded.stderr)
  assert.equal(JSON.parse(recorded.stdout).reason, 'empty_round')
  assert.ok(existsSync(join(result.record_directory, 'adjudications/challenge-r1.json')))
  assert.ok(JSON.parse(readFileSync(join(result.record_directory, 'heads.json'), 'utf8'))[base])
  const beforeMismatch = snapshot(result.record_directory)
  git(clone, 'remote', 'set-url', 'origin', 'https://github.com/owner/wrong')
  const refusedPass = spawnSync('bash', recordArgs, { cwd: f.repo, encoding: 'utf8' })
  assert.notEqual(refusedPass.status, 0)
  assert.match(refusedPass.stderr, /origin does not match/)
  assert.deepEqual(snapshot(result.record_directory), beforeMismatch)
  git(clone, 'remote', 'set-url', 'origin', origin)
  const evidenceData = join(f.repo, 'evidence-data.json')
  writeFileSync(evidenceData, '[]')
  const markerFile = join(f.repo, 'evidence-marker.json'), bodyFile = join(f.repo, 'evidence-body.md')
  writeFileSync(markerFile, JSON.stringify({ run_id: lane.run_id, stage: 'challenge', round: 1, sequence: 1, destination: 'issue' }))
  writeFileSync(bodyFile, 'Foreign lane round\n\n```json\n' + JSON.stringify({ run_id: lane.run_id, stage: 'challenge', round: 1,
    reviewed_head: base, passes: [pass], findingAttributions: null }) + '\n```\n')
  const scannerBin = join(f.repo, 'scan-bin')
  mkdirSync(scannerBin)
  writeFileSync(join(scannerBin, 'gitleaks'), '#!/bin/sh\ncat >/dev/null\n')
  chmodSync(join(scannerBin, 'gitleaks'), 0o755)
  const posted = spawnSync('bash', [resolve(assets, '../../review/assets/post-evidence.sh'), '--repo', 'owner/b', '--repo-root', f.repo,
    '--run', join(result.record_directory, 'run.json'), '--branch', lane.branch, '--generation', '1', '--active-state', result.active_state_path,
    '--head', base, '--actor-id', '1', '--role', 'challenger', '--finder', slot, '--issue', '1', '--marker-file', markerFile,
    '--body-file', bodyFile, '--scratch-dir', temporary], { cwd: clone, encoding: 'utf8',
    env: { ...process.env, PROVISION_EVIDENCE_FIXTURE: evidenceData, PATH: scannerBin + ':' + process.env.PATH } })
  assert.equal(posted.status, 0, posted.stdout + posted.stderr)
  assert.equal(JSON.parse(readFileSync(join(result.record_directory, 'run.json'), 'utf8')).evidence_comments[0].id, '77')
  // Remove only this disposable clone's origin identity before the next iteration,
  // so automatic discovery continues to have one matching candidate.
  git(clone, 'remote', 'set-url', 'origin', 'git@github.com:owner/retired-fixture.git')
}
console.log('PASS: two-repository provisioning selects verified clone origins, refuses missing/wrong mappings, keeps state under conductor, and unsets a default-branch upstream')


// #2102: a reactivated lane whose branch is ahead of the plan base provisions
// under its fresh run id, through the real bind-pr/close/prune/reactivate path.
const plansRevise = join(support, 'plan-revise.mjs')
const commitAll = (repo, message, ...extra) => git(repo, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '-qam', message, ...extra)
function reactivatedLane(name) {
  // The plan names no repository: the issue's address on GitHub does, and the
  // gate runner of the fix-round push reads the issue of the run from there.
  const f = fixture(undefined, 4, undefined, [], undefined, 'https://github.com/owner/repo/issues/1')
  // The conductor stands elsewhere; the lane keeps its own clean worktree.
  git(f.repo, 'switch', '-q', '--detach')
  const tree = join(temporary, `reactivated-${name}`)
  git(f.repo, 'worktree', 'add', '-q', tree, f.lane.branch)
  f.facts.worktree_path = tree
  f.saveFacts()
  const original = JSON.parse(node(f.repo, command, f.args()))
  // reactivate folds the expansion into the fence, so the lane's own test exists.
  writeFileSync(join(tree, 'src/one'), 'lane change\n')
  mkdirSync(join(tree, 'tests'))
  writeFileSync(join(tree, 'tests/one'), 'lane regression test\n')
  git(tree, 'add', 'tests/one')
  commitAll(tree, 'lane change')
  const owner = ['--slate', 's', '--session', 'owner', '--owner-token', f.token]
  for (const stage of ['claim', 'implement', 'verify', 'challenge', 'review', 'security', 'integration']) {
    node(f.repo, writer, ['transition', ...owner, '--run-id', 'run-one', '--stage', stage, ...(stage === 'claim' ? [] : ['--exit', 'fixture gate passed']), '--at', at, ...advanceBinding(f.repo, 'run-one', ADVANCE_FROM[stage])])
  }
  node(f.repo, writer, ['bind-pr', ...owner, '--run-id', 'run-one', '--number', '101', '--url', 'https://example.test/pull/101', '--at', at])
  node(f.repo, plansRevise, ['bind-pr', ...owner, '--issue', '1', '--pr', '101', '--reason', 'fixture draft', '--at', at])
  node(f.repo, writer, ['close', ...owner, '--run-id', 'run-one', '--outcome', 'capped', '--exit', 'fixture cap', '--at', at])
  node(f.repo, writer, ['prune', '--repo-root', f.repo])
  node(f.repo, plansRevise, ['reactivate', ...owner, '--issue', '1', '--run-id', 'run-one-a2', '--reason', 'fixture catch-up', '--at', at])
  Object.assign(f.plan, JSON.parse(readFileSync(f.planFile, 'utf8')).revisions.at(-1).plan)
  return { f, tree, head: git(tree, 'rev-parse', 'HEAD'), original }
}
{
  const { f, tree, original } = reactivatedLane('replacement')
  git(tree, 'switch', '-q', '--detach')
  const sibling = join(temporary, 'replacement-sibling')
  git(f.repo, 'worktree', 'add', '-q', sibling, f.lane.branch)
  f.facts.worktree_path = sibling
  f.saveFacts()
  const lease = readFileSync(original.lease_file)
  const before = snapshot(pool)
  git(f.repo, 'config', `branch.${f.lane.branch}.remote`, 'origin')
  git(f.repo, 'config', `branch.${f.lane.branch}.merge`, 'refs/heads/main')
  refusal(f, /lane lease missing or reassigned/, command, f.args(), 'reactivation in a sibling')
  assert.equal(upstreamMerge(f.repo, f.lane.branch), 'refs/heads/main')
  assert.deepEqual(snapshot(pool), before)
  assert.deepEqual(readFileSync(original.lease_file), lease)
  assert.ok(!existsSync(join(f.repo, '.git/dev-flow-lease-linked-replacement-sibling.json')))
  const other = node(sibling, command, ['lease', sibling])
  const held = snapshot(pool)
  refusal(f, /lane lease has changed/, command, f.args(), 'sibling with a different grant')
  assert.deepEqual(snapshot(pool), held)
  assert.equal(upstreamMerge(f.repo, f.lane.branch), 'refs/heads/main')

  // A legacy predecessor has no binding to carry into the new run.
  rmSync(join(original.record_directory, 'lane-lease.json'))
  const legacy = JSON.parse(node(f.repo, command, f.args()))
  assert.equal(legacy.launcher, other)
  console.log('PASS: reactivation refuses a sibling with or without its own grant and supports legacy unbound drafts')
}
{
  const { f, original } = reactivatedLane('binding')
  const binding = join(original.record_directory, 'lane-lease.json')
  const saved = readFileSync(binding)
  const lease = JSON.parse(saved)
  const before = snapshot(pool)
  for (const change of [{ run_id: 'run-one-a2' }, { generation: 2 }, { id: 'invalid' }]) {
    writeFileSync(binding, JSON.stringify({ ...lease, ...change }))
    refusal(f, /invalid predecessor lane lease/)
  }
  writeFileSync(binding, saved)
  renameSync(binding, binding + '.saved')
  symlinkSync(binding + '.saved', binding)
  refusal(f, /invalid predecessor lane lease/)
  rmSync(binding)
  renameSync(binding + '.saved', binding)
  const branchPath = join(original.record_directory, 'branch.json')
  const priorBranch = readFileSync(branchPath)
  writeFileSync(branchPath, JSON.stringify({ ...JSON.parse(priorBranch), branch: 'other' }))
  refusal(f, /invalid predecessor lane lease/)
  writeFileSync(branchPath, priorBranch)
  assert.deepEqual(snapshot(pool), before)

  // Interrupt after publishing the fresh run. Its retry must still agree
  // with the predecessor even when its own lease and activation are valid.
  const fault = spawnSync(process.execPath, ['--import', join(temporary, 'fail-activation.mjs'), command, ...f.args()],
    { cwd: f.repo, encoding: 'utf8' })
  assert.match(fault.stderr, /activation fixture fault/)
  writeFileSync(binding, JSON.stringify({ ...lease, id: '00000000-0000-4000-8000-000000000000' }))
  refusal(f, /activation retry differs from the predecessor lane lease/)
  assert.deepEqual(snapshot(pool), before)
  writeFileSync(binding, saved)
  assert.equal(JSON.parse(node(f.repo, command, f.args())).launcher, original.launcher)
  console.log('PASS: reactivated lease evidence must be regular, valid and consistent on activation retry')
}
{
  const { f, tree: initial, head, original } = reactivatedLane('provisioned')
  const tree = join(temporary, 'reactivated-moved')
  git(f.repo, 'worktree', 'move', initial, tree)
  f.facts.worktree_path = tree
  f.saveFacts()
  assert.notEqual(head, f.plan.base_sha, 'fixture lane must be ahead of the plan base')
  const result = JSON.parse(node(f.repo, command, f.args()))
  assert.equal(result.run_id, 'run-one-a2')
  assert.equal(result.launcher, original.launcher)
  assert.deepEqual(result.environment, original.environment)
  assert.equal(JSON.parse(readFileSync(join(result.record_directory, 'lane-lease.json'))).id,
    JSON.parse(readFileSync(join(original.record_directory, 'lane-lease.json'))).id)
  node(f.repo, validator, ['brief', result.brief_path])
  const envelope = JSON.parse(/```json\n(.*)\n```/.exec(readFileSync(result.brief_path, 'utf8'))[1])
  assert.equal(envelope.base_sha, f.plan.base_sha, 'brief base fact stays the plan base')
  assert.equal(envelope.entry_head_sha, head, 'brief entry HEAD fact is the lane HEAD')
  const held = readFileSync(result.brief_path, 'utf8')
  assert.ok(held.includes('reactivated lane: awaiting orchestrator instructions (#2399)') && !held.includes('reactivated-lane -->'),
    'a reactivated lane brief holds before /implement until #2399')
  assert.ok(held.indexOf('Reactivated lane: hold before') < held.indexOf('### Claude Code (Skill tool)'), 'the hold precedes /implement')
  assert.ok(existsSync(result.active_state_path), 'reactivated lane gets an active pointer')
  const state = execFileSync('bash', [join(assets, 'dev-flow-monitor.sh'), 'state-path', '--run-id', 'run-one-a2', '--repo-root', f.repo], { encoding: 'utf8' }).trim()
  assert.ok(existsSync(state), 'reactivated lane gets a monitor')
  console.log('PASS: a reactivated lane ahead of the plan base provisions with a brief, a monitor and an active pointer')

  // The same lane catches up a moved default branch and pushes the merge
  // through the existing round broker under its fresh run.
  const gateFile = (name, body) => { mkdirSync(dirname(join(f.repo, name)), { recursive: true }); writeFileSync(join(f.repo, name), body) }
  git(f.repo, 'switch', '-q', '-c', 'next-main', f.plan.base_sha)
  for (const file of ['ai/skills/universal/review/assets/round-push.sh', 'ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs',
    'ai/skills/universal/dev-flow-support/assets/lib/toml-lite.mjs', 'scripts/gitleaks-scan.sh', 'scripts/summarize-gitleaks.mjs', '.gitleaks.toml',
    // The broker starts the full gate through the merge base's gate runner (harmon-devkit#2541).
    'ai/skills/universal/dev-flow-support/assets/gate-runner.mjs', 'ai/skills/universal/dev-flow-support/assets/lib/gate-ledger.mjs']) {
    gateFile(file, readFileSync(resolve(assets, '../../../../..', file)))
  }
  chmodSync(join(f.repo, 'ai/skills/universal/review/assets/round-push.sh'), 0o755)
  chmodSync(join(f.repo, 'scripts/gitleaks-scan.sh'), 0o755)
  gateFile('Taskfile.yml', "version: '3'\ntasks:\n" + ['verify', 'check', 'security:secrets', 'security', 'test:lane'].map(name =>
    '  ' + name + ':\n    cmds:\n      - echo "' + name + ' $DEVFLOW_PORT_START $DEVFLOW_PORT_END $DEVFLOW_SANDBOX" >> "$FIXTURE_LEASE_LOG"\n').join(''))
  gateFile('.devflow.toml', [
    'schema_version = 2', 'default_rigor = "standard"', 'default_strategy = "solo"',
    'rigor_order = ["cursory", "light", "standard", "thorough", "deep", "forensic"]', 'tier_order = ["local", "economy", "standard", "frontier", "apex"]',
    '[strategy.solo]', 'topology = "single-agent"', 'planning = "inline"', 'delegation = "none"',
    '[rigor.standard]', 'rounds = "test"', 'breadth = "test"',
    '[rounds.test]', 'challenge = 0', 'review = 0', 'integration = 0', 'remediation = 0', 'min_rounds = 0', 'wall_clock_min = 60',
    '[breadth.test]', 'max_agent_runs = 1', 'max_parallel_agents = 1',
    '[gates]', 'round_code = "verify"', 'round_docs = "check"', 'secret_scan = "security:secrets"', 'pre_pr = "security"', 'docs_only_paths = ["docs/**"]',
    '[convergence.converged]', 'all = [{ predicate = "no_gating_findings" }]', '[convergence.diverging]', 'any = [{ predicate = "repeat_after_fix" }]',
    ...['orchestrator', 'implementer', 'challenger', 'reviewer', 'integrator'].flatMap((role) => [`[role.${role}]`, 'tier = "standard"', 'families = ["claude"]']),
  ].join('\n') + '\n')
  git(f.repo, 'add', '-A', 'ai', 'scripts', '.gitleaks.toml', 'Taskfile.yml', '.devflow.toml')
  commitAll(f.repo, 'default branch moves')
  git(f.repo, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
  git(tree, '-c', 'user.name=test', '-c', 'user.email=test@example.test', 'merge', '-q', '--no-edit', 'refs/remotes/origin/main')
  const merged = git(tree, 'rev-parse', 'HEAD')
  assert.equal(git(tree, 'rev-list', '--parents', '-n', '1', merged).split(' ').length, 3, 'catch-up is a merge commit')
  const bare = join(temporary, 'reactivated-origin.git')
  execFileSync('git', ['init', '-q', '--bare', bare])
  git(f.repo, 'remote', 'add', 'origin', bare)
  git(f.repo, 'config', 'remote.origin.pushurl', 'ssh://git@github.com/owner/repo.git')
  const ssh = join(bin, 'fixture-ssh')
  writeFileSync(ssh, '#!/bin/sh\nfor a do c=$a; done\ncase "$c" in "git-upload-pack "*) exec git-upload-pack "$FIXTURE_BARE";; "git-receive-pack "*) exec git-receive-pack "$FIXTURE_BARE";; esac\nexit 1\n')
  chmodSync(ssh, 0o755)
  // Ambient insteadOf rules would rewrite the fixture's SSH push URL.
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^GIT_CONFIG_(COUNT|KEY_|VALUE_|PARAMETERS)/.test(key)))
  Object.assign(env, { GIT_CONFIG_GLOBAL: join(temporary, 'reactivated-gitconfig'), GIT_CONFIG_NOSYSTEM: '1',
    GIT_SSH_COMMAND: ssh, GIT_SSH_VARIANT: 'ssh', FIXTURE_BARE: bare })
  // The gate runner must not read this machine's memory or load, or wait
  // behind a real gate: it gets a machine with room and slots of its own.
  const machine = join(temporary, 'gate-machine')
  for (const [file, text] of [['proc/meminfo', 'MemTotal:       268435456 kB\nMemFree:           1 kB\nMemAvailable:   209715200 kB\n'],
    ['proc/loadavg', '0.00 0.00 0.00 1/100 1\n'], ['sys/devices/system/cpu/online', '0-63\n']]) {
    mkdirSync(dirname(join(machine, file)), { recursive: true })
    writeFileSync(join(machine, file), text)
  }
  mkdirSync(join(pool, 'slots'), { recursive: true })
  for (const name of ['DEVFLOW_GATE_SLOT', 'DEVFLOW_GATE_KEEP_FREE']) delete env[name]
  Object.assign(env, { DEVFLOW_GATE_PROBE_ROOT: machine, FIXTURE_LEASE_LOG: join(temporary, 'broker-lease.log') })
  for (const key of Object.keys(result.environment)) delete env[key]
  const ownerPush = (cwd, generation = '1') => spawnSync('bash', [
    resolve(assets, '../../review/assets/push-fix-round.sh'), '--fix-test', 'test:lane', '--run-id', 'run-one-a2',
    '--active-state', result.active_state_path, '--generation', generation, '--event', 'catch-up-1', '--remote', 'origin',
    '--branch', f.lane.branch, '--host', 'github.com', '--repo', 'owner/repo', '--against', 'refs/remotes/origin/main',
    '--scratch-dir', join(temporary, 'reactivated-push')], { cwd, encoding: 'utf8', env })
  const before = readFileSync(state, 'utf8')
  const refuseLease = (cwd, generation) => {
    const attempt = ownerPush(cwd, generation)
    assert.notEqual(attempt.status, 0)
    assert.match(attempt.stderr, /lease/i)
    assert.equal(readFileSync(state, 'utf8'), before, 'lease refusal changed the reservation')
    assert.ok(!existsSync(env.FIXTURE_LEASE_LOG))
  }
  refuseLease(tree, '2')
  renameSync(result.lease_file, result.lease_file + '.missing')
  refuseLease(tree)
  renameSync(result.lease_file + '.missing', result.lease_file)
  git(tree, 'switch', '-q', '--detach')
  const moved = join(temporary, 'moved-branch')
  git(f.repo, 'worktree', 'add', '-q', moved, f.lane.branch)
  refuseLease(moved)
  node(moved, command, ['lease', moved])
  refuseLease(moved)
  git(f.repo, 'worktree', 'remove', moved)
  git(tree, 'switch', '-q', f.lane.branch)
  const prior = JSON.parse(readFileSync(result.lease_file))
  const runLease = join(result.record_directory, 'lane-lease.json')
  const required = readFileSync(runLease, 'utf8')
  rmSync(join(pool, 'lane-' + prior.slot + '.json'))
  // Another checkout has already taken this exact slot.
  const successor = fixture()
  node(successor.repo, command, ['lease', successor.repo])
  const reassigned = readFileSync(join(pool, 'lane-' + prior.slot + '.json'), 'utf8')
  assert.notEqual(JSON.parse(reassigned).id, prior.id)
  refuseLease(tree)
  assert.notEqual(spawnSync(process.execPath, [command, 'lease', tree]).status, 0)
  assert.equal(node(tree, command, ['recover', tree, prior.id]), result.launcher)
  assert.equal(readFileSync(runLease, 'utf8'), required)
  assert.equal(readFileSync(result.brief_path, 'utf8'), held)
  assert.equal(readFileSync(join(pool, 'lane-' + prior.slot + '.json'), 'utf8'), reassigned)
  const recovered = JSON.parse(readFileSync(result.lease_file))
  assert.notEqual(recovered.slot, prior.slot)
  assert.equal(execFileSync('bash', ['-c', result.launcher + ' printenv DEVFLOW_SANDBOX'], { cwd: tree, encoding: 'utf8' }).trim(),
    recovered.environment.DEVFLOW_SANDBOX)
  const pushed = ownerPush(tree)
  assert.equal(pushed.status, 0, pushed.stdout + pushed.stderr)
  const { DEVFLOW_PORT_START, DEVFLOW_PORT_END, DEVFLOW_SANDBOX } = recovered.environment
  const logged = readFileSync(env.FIXTURE_LEASE_LOG, 'utf8').split('\n')
  for (const name of ['verify', 'test:lane']) {
    assert.ok(logged.includes([name, DEVFLOW_PORT_START, DEVFLOW_PORT_END, DEVFLOW_SANDBOX].join(' ')), logged.join('\n'))
  }
  assert.equal(execFileSync('git', ['--git-dir', bare, 'rev-parse', `refs/heads/${f.lane.branch}`], { encoding: 'utf8' }).trim(), merged)
  const actions = JSON.parse(readFileSync(state, 'utf8')).actions
  assert.deepEqual(actions.map((entry) => [entry.event, entry.state, entry.expected_head]), [['catch-up-1', 'adopted', merged]])
  console.log('PASS: the reactivated lane pushes a catch-up merge through the round broker under its fresh run')
}
// The plan base must be contained, and only a clean reactivated lane may be ahead of it.
for (const [name, pattern, prepare] of [
  ['branch lacks the plan base', /reactivated lane branch does not contain the validated plan base/, ({ tree }) => {
    const orphan = execFileSync('git', ['commit-tree', git(tree, 'rev-parse', 'HEAD^{tree}'), '-m', 'unrelated history'], { cwd: tree, encoding: 'utf8',
      env: { ...process.env, GIT_AUTHOR_NAME: 'test', GIT_AUTHOR_EMAIL: 'test@example.test', GIT_COMMITTER_NAME: 'test', GIT_COMMITTER_EMAIL: 'test@example.test' } }).trim()
    git(tree, 'reset', '-q', '--hard', orphan)
  }],
  ['dirty worktree', /reactivated lane worktree must be clean/, ({ tree }) => writeFileSync(join(tree, 'stray'), 'untracked\n')],
  // Every path an ahead lane changed since the base must be in its effective fence.
  ['unfenced addition', /changes paths outside its effective fence since the plan base: scripts\/test-lane\.sh$/m, ({ tree }) => {
    mkdirSync(join(tree, 'scripts'))
    writeFileSync(join(tree, 'scripts/test-lane.sh'), 'src/one\n')
    git(tree, 'add', 'scripts/test-lane.sh')
    commitAll(tree, 'unpublished unfenced addition')
  }],
  ['unfenced modification', /changes paths outside its effective fence since the plan base: src\/two$/m, ({ tree }) => {
    writeFileSync(join(tree, 'src/two'), 'unpublished lane edit\n')
    commitAll(tree, 'unpublished unfenced modification')
  }],
  ['unfenced deletion', /changes paths outside its effective fence since the plan base: src\/two$/m, ({ tree }) => {
    git(tree, 'rm', '-q', 'src/two')
    commitAll(tree, 'unpublished unfenced deletion')
  }],
]) {
  const lane = reactivatedLane(name.replace(/\W+/g, '-'))
  prepare(lane)
  refusal(lane.f, pattern, command, lane.f.args(), name)
  console.log(`PASS: reactivated lane refused: ${name}`)
}
{
  // A fresh lane keeps the exact-HEAD rule.
  const f = fixture()
  commitAll(f.repo, 'empty change', '--allow-empty')
  refusal(f, /must be the prepared lane branch at the validated plan base/, command, f.args(), 'fresh lane ahead of base')
  console.log('PASS: a fresh lane ahead of the plan base is still refused')
}
{
  // Only a recorded reactivation admits an ahead lane. bind-pr followed by a
  // run-id replacement of a never-provisioned lane is not one.
  const f = fixture()
  commitAll(f.repo, 'empty change', '--allow-empty')
  f.plan.issues[0].pr = 101
  f.publish('bind-pr')
  // As replace-unprovisioned does: a new run starts with its expansions folded in.
  f.lane.run_id = 'run-one-r2'
  f.lane.fence = [...f.lane.fence, ...f.lane.expansions.map((entry) => ({ path: entry.path }))]
  f.lane.expansions = []
  f.publish('replace-unprovisioned')
  refusal(f, /must be the prepared lane branch at the validated plan base/, command, f.args(), 'replaced unprovisioned lane ahead of base')
  console.log('PASS: bind-pr then replace-unprovisioned without reactivate keeps the exact-HEAD rule')
}
// The fence scan reads the recorded base, from outside every checkout, with
// no checkout module importable by the scanner's Python.
const plant = (dir, marker) => writeFileSync(join(dir, 'fnmatch.py'), `open(${JSON.stringify(marker)}, 'w').write('imported')\n`)
{
  const f = fixture()
  const marker = join(temporary, 'planted-fresh')
  plant(f.repo, marker)
  node(f.repo, command, f.args())
  assert.equal(existsSync(marker), false, 'scanner imported a module from the fresh lane checkout')
  console.log('PASS: a module planted in a fresh lane checkout is not imported by the fence scan')
}
{
  const { f, tree } = reactivatedLane('base-scan')
  const marker = join(temporary, 'planted-ahead')
  // A module beside the conductor's cwd is never importable by the scanner.
  plant(f.repo, marker)
  // A fenced source the lane deleted: still present in the scanned base. Its
  // fenced addition tests/one (a folded expansion) is scanned.
  git(tree, 'rm', '-q', 'src/one')
  commitAll(tree, 'fenced source deleted')
  const result = JSON.parse(node(f.repo, command, f.args()))
  assert.equal(result.run_id, 'run-one-a2')
  assert.equal(existsSync(marker), false, 'scanner imported a module from the conductor checkout')
  console.log('PASS: a reactivated lane changing only fenced paths is scanned at the recorded base plus its fenced additions')
}
{
  // An inherited GIT_INDEX_FILE (as inside a Git hook) names another
  // repository's index; materializing the base must never write it.
  const { f, tree } = reactivatedLane('inherited-index')
  const index = git(tree, 'rev-parse', '--path-format=absolute', '--git-path', 'index')
  const before = readFileSync(index)
  const listed = git(tree, 'ls-files', '-s')
  const result = spawnSync(process.execPath, [command, ...f.args()], { cwd: f.repo, encoding: 'utf8', env: { ...process.env, GIT_INDEX_FILE: index } })
  assert.equal(result.status, 0, result.stderr)
  assert.equal(git(tree, 'ls-files', '-s'), listed, 'the inherited index lost or gained entries')
  assert.ok(readFileSync(index).equals(before), 'the inherited index was rewritten')
  console.log('PASS: an exported GIT_INDEX_FILE is never touched by the scratch base materialization')
}
{
  const { isReactivatedLane } = await import(command)
  const { f } = reactivatedLane('shapes')
  const document = JSON.parse(readFileSync(f.planFile, 'utf8'))
  const current = document.revisions.at(-1).plan
  assert.equal(isReactivatedLane(document, current, current.lanes[0], f.root, 's'), true, 'a real reactivate is recognized')
  assert.equal(isReactivatedLane(document, current, current.lanes[0], f.root, 'other-slate'), false, 'another slate does not own the predecessor')
  const lane = (runId, issue = 1, branch = 'lane-one') => ({ ...structuredClone(current.lanes[0]), run_id: runId, issue, branch })
  const plan = (laneEntry, pr) => ({ ...structuredClone(current), lanes: [laneEntry],
    issues: [{ ...current.issues[0], ...(pr === undefined ? { pr: undefined } : { pr }) }, { ...current.issues[0], number: 2, pr: undefined }] })
  const shape = (...plans) => ({ revisions: plans.map((entry) => ({ plan: entry })) })
  // Probe A: genesis -> bind-pr -> replace-unprovisioned; the replaced run never ran.
  const replaced = plan(lane('run-one-a3'), 101)
  assert.equal(isReactivatedLane(shape(plan(lane('run-never-ran')), plan(lane('run-never-ran'), 101), replaced), replaced, replaced.lanes[0], f.root, 's'), false,
    'replace-unprovisioned after bind-pr is not a reactivation')
  // Probe B: the lane name was used before for another issue and branch, by a terminal run.
  const reused = plan(lane('run-one-a3'), 101)
  assert.equal(isReactivatedLane(shape(plan(lane('run-one', 2, 'fix/2'), 101), reused), reused, reused.lanes[0], f.root, 's'), false,
    'a lane name reused for another issue is not a reactivation')
  console.log('PASS: a reactivation needs a recorded reactivate of the same lane, issue, branch and bound PR')
}
{
  // harmon-devkit#2502 (AC3, AC4, challenge r1 findings 1 & 6, challenge r2 findings 3, 4 & 9):
  // Own the fixture policy TOML here rather than reading the repository's live .devflow.toml.
  const gateFixtureToml = `
schema_version = 2
default_rigor = "thorough"
default_strategy = "plan"
rigor_order = ["cursory", "light", "standard", "thorough", "deep", "forensic"]
tier_order = ["micro", "economy", "standard", "frontier", "apex"]

[rigor.thorough]
rounds = "thorough"
breadth = "thorough"
orchestrator_tier = "apex"
implementer_tier = "frontier"
challenger_tier = "apex"
reviewer_tier = "frontier"
integrator_tier = "economy"
tier_escalation = true

[rounds.thorough]
challenge = 4
review = 4
integration = 5
remediation = 5
min_rounds = 1
wall_clock_min = 60

[breadth.thorough]
max_agent_runs = 12
max_parallel_agents = 3
challenge_finders = 1
review_finders = 1

[gates]
round_code = "verify"
round_docs = "check"
secret_scan = "security:secrets"
pre_pr = "security"
docs_only_paths = ["docs/**", "specs/**", "*.md"]

[convergence]
converged = { all = [ { predicate = "no_gating_findings" } ] }
diverging = { any = [ { predicate = "count_rising", increases = 2 } ] }

[role.orchestrator]
tier = "apex"
families = ["claude", "gpt"]

[role.implementer]
tier = "frontier"
families = ["claude", "gpt", "gemini"]
harnesses = ["claude-code", "codex-cli", "antigravity"]

[role.challenger]
tier = "apex"
families = ["gpt", "claude", "gemini"]
harnesses = ["codex-cli", "claude-code"]

[role.reviewer]
tier = "frontier"
families = ["gpt", "claude", "gemini"]
harnesses = ["codex-cli", "claude-code"]

[role.integrator]
tier = "economy"
families = ["claude", "gpt"]
harnesses = ["claude-code"]

[stage.challenge]
finders = ["codex-adversarial"]

[stage.review]
finders = ["codex-verification"]

[stage.integration]
finder = [
  { id = "codex-cloud", trigger = "@codex review", completion = { kind = "comment", actor_id = 199175422, body = "Reviewed commit:" }, gates = true, carry = "identity" },
]
review_trigger = "after-ci"

[strategy.plan]
topology = "single-agent"
planning = "explicit"
delegation = "optional"
human_gates = []
description = "Plan first"

[review_guidelines]
file = "docs/review-guidelines.md"
challenge_focus = ""
review_focus = ""
`
  // 1) A lane provisioned with a per-issue full-gate budget and concurrency ceiling
  //    produces a brief that passes brief.envelope.schema.json validation and carries
  //    only the per-issue budget (no per-slate concurrency line).
  const cappedResolved = resolvePolicy(parseToml(gateFixtureToml), {
    rigor: 'thorough', rigorSource: 'operator', tierOverrides: { implementer: 'frontier' },
    fullGateRuns: 1, maxConcurrentFullGates: 1,
  })
  const cappedProjected = planPolicy(cappedResolved)
  assert.equal(cappedProjected.caps.full_gate_runs, 1)
  assert.equal(cappedProjected.gates.max_concurrent_full_gates, 1)
  assert.equal(cappedProjected.gates.round_code, 'verify')
  {
    // The plan names no repository: the issue's address on GitHub does.
    const f = fixture(undefined, 4, undefined, [], undefined, 'https://github.com/owner/repo/issues/1')
    f.plan.policy = cappedProjected
    f.plan.lane_profiles = [{ lane: f.lane.lane, policy: structuredClone(cappedProjected) }]
    f.plan.dispatcher.parallel_cap = cappedProjected.breadth.max_parallel_agents
    f.plan.lanes[0].expansions = []
    const capRevisions = []
    const capContent = { seq: 0, at, reason: 'capped genesis', plan: structuredClone(f.plan) }
    capRevisions.push({ ...capContent, prev_digest: 'genesis', digest: chainDigest(capContent, 'genesis') })
    writeFileSync(f.planFile, JSON.stringify({ schema: 1, slate_id: 's', revisions: capRevisions }))
    execFileSync(process.execPath, [validator, 'plan', f.planFile], { cwd: f.repo, stdio: 'inherit' })
    writeFileSync(f.policyFile, JSON.stringify(cappedResolved))
    const provResult = JSON.parse(node(f.repo, command, [
      '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--lane', f.lane.lane,
      '--facts', f.factsFile, '--policy', f.policyFile, '--nonce', 'b1', '--at', at,
    ]))
    execFileSync(process.execPath, [validator, 'brief', provResult.brief_path], { cwd: f.repo, stdio: 'inherit' })
    const provBrief = readFileSync(provResult.brief_path, 'utf8')
    assert.ok(provBrief.includes('1 full gate run(s) per issue (task verify)'))
    assert.ok(provBrief.includes('task check + targeted tests for touched files + task security:secrets (PR CI remains authoritative)'))
    assert.ok(!provBrief.includes('concurrent full gate'))
    // harmon-devkit#2541: the brief gives the lane the finished command for its
    // own full gate, and it runs as printed. Here it runs against a stand-in
    // `task`, on a machine with room. The runner is told the record that
    // provisioning wrote and reads the rest: the gate, the budget and the
    // branch from the record, the issue from the slate's plan. So it is
    // refused in the conductor's checkout, on another branch, and in the
    // lane's worktree it counts the attempt and ends green.
    const gateLine = provBrief.split('```sh\n').map(block => block.split('\n```')[0]).find(block => block.includes('gate-runner.mjs'))
    assert.ok(gateLine.startsWith(provResult.launcher + ' '))
    assert.match(gateLine.slice(provResult.launcher.length + 1), /^node '[^']+\/dev-flow-support\/assets\/gate-runner\.mjs' run verify --record '[^']+\/runs\/[^'/]+'$/)
    assert.ok(!provBrief.includes('<support-dir>/gate-runner.mjs'), 'the command of the brief has no placeholder')
    if (spawnSync('flock', ['--version']).status === 0) {
      const gate = join(temporary, 'brief-gate')
      for (const [file, text] of [['machine/proc/meminfo', 'MemTotal:       268435456 kB\nMemFree:           1 kB\nMemAvailable:   209715200 kB\n'],
        ['machine/proc/loadavg', '0.00 0.00 0.00 1/100 1\n'], ['machine/sys/devices/system/cpu/online', '0-63\n'],
        ['bin/task', '#!/bin/sh\necho "task $*" >>"$BRIEF_GATE_CALLS"\necho "$DEVFLOW_PORT_START $DEVFLOW_PORT_END $DEVFLOW_SANDBOX" >"$BRIEF_GATE_CALLS.env"\n']]) {
        mkdirSync(dirname(join(gate, file)), { recursive: true })
        writeFileSync(join(gate, file), text)
      }
      chmodSync(join(gate, 'bin/task'), 0o755)
      mkdirSync(join(gate, 'slots/slots'), { recursive: true })
      const env = { ...process.env, PATH: `${join(gate, 'bin')}:${process.env.PATH}`, BRIEF_GATE_CALLS: join(gate, 'calls'),
        DEVFLOW_GATE_PROBE_ROOT: join(gate, 'machine'), DEVFLOW_GATE_DIR: pool }
      for (const name of ['DEVFLOW_GATE_SLOT', 'DEVFLOW_GATE_KEEP_FREE']) delete env[name]
      // The conductor's checkout: another worktree of the clone, on its own branch.
      const conductor = join(gate, 'conductor')
      git(f.repo, 'worktree', 'add', '-q', conductor, '-b', 'conductor')
      const elsewhere = spawnSync('bash', ['-c', gateLine], { cwd: conductor, encoding: 'utf8', env })
      assert.notEqual(elsewhere.status, 0)
      assert.match(elsewhere.stderr, /lease/i)
      const lost = join(gate, 'slots')
      const replay = () => spawnSync('bash', ['-c', gateLine], { cwd: f.repo, encoding: 'utf8', env: { ...env, DEVFLOW_GATE_DIR: lost } })
      assert.notEqual(replay().status, 0, 'replayed saved command after losing the pool')
      const saved = JSON.parse(readFileSync(provResult.lease_file))
      const slot = 'lane-' + saved.slot + '.json'
      const original = readFileSync(join(pool, slot))
      writeFileSync(join(pool, slot), JSON.stringify({ ...JSON.parse(original), id: 'reassigned' }))
      const reassigned = spawnSync('bash', ['-c', gateLine], { cwd: f.repo, encoding: 'utf8', env })
      assert.notEqual(reassigned.status, 0, 'replayed saved command on a reassigned slot in the original pool')
      assert.match(reassigned.stderr, /lease/)
      writeFileSync(join(pool, slot), original)
      assert.ok(!existsSync(join(gate, 'calls')), 'the gate ran in the conductor\'s checkout')
      // The lane's worktree, clean but for the two files this fixture keeps beside the code.
      appendFileSync(join(f.repo, '.git/info/exclude'), 'facts.json\nresolved-policy.json\n')
      assert.equal(git(f.repo, 'status', '--porcelain', '--untracked-files=all'), '', 'the lane\'s worktree is clean before its gate')
      const ran = spawnSync('bash', ['-c', gateLine], { cwd: f.repo, encoding: 'utf8', env })
      assert.equal(ran.status, 0, ran.stdout + ran.stderr)
      const { DEVFLOW_PORT_START, DEVFLOW_PORT_END, DEVFLOW_SANDBOX } = provResult.environment
      assert.equal(readFileSync(join(gate, 'calls.env'), 'utf8'), `${DEVFLOW_PORT_START} ${DEVFLOW_PORT_END} ${DEVFLOW_SANDBOX}\n`)
      assert.equal(readFileSync(join(gate, 'calls'), 'utf8'), 'task verify\n')
      assert.match(ran.stderr, /gate-runner: attempt 1 of verify is green: exit 0 on [0-9a-f]{40}\n$/)
      assert.ok(existsSync(join(f.repo, '.git/dev-flow-v2/gate-attempts/owner/repo/1/1.result.json')), 'the attempt is counted for the issue the plan names')
      // The record's budget is 1: the same command again is refused, and nothing runs.
      const again = spawnSync('bash', ['-c', gateLine], { cwd: f.repo, encoding: 'utf8', env })
      assert.equal(again.status, 125, again.stdout + again.stderr)
      assert.match(again.stderr, /owner\/repo#1: the budget is spent \(1 of 1\)/)
      assert.equal(readFileSync(join(gate, 'calls'), 'utf8'), 'task verify\n')
    }
    console.log('PASS: provisioning a lane with full_gate_runs and max_concurrent_full_gates validates against brief.envelope.schema.json')
  }

  // harmon-devkit#2541, constraint 10: the command in the brief is complete.
  // It names the runner of the checkout that provisions the lane and the
  // record of the run, and nothing a lane would have to fill in. A profile
  // that names no full gate gets a sentence, never a placeholder.
  {
    const f = fixture()
    const commandFor = (edit, facts = f.facts) => {
      const plan = structuredClone(f.plan)
      plan.lane_profiles = [{ lane: f.lane.lane, policy: structuredClone(cappedProjected) }]
      edit?.(plan.lane_profiles[0].policy)
      return buildBriefValues({ plan, lane: f.lane, facts, nonce: 'gate', at, generation: 1,
        active: '/tmp/active.json', runDir: "/tmp/it's/run", defaultBranch: 'main' }).values['full-gate-command']
    }
    const runner = join(support, 'gate-runner.mjs')
    const complete = `node '${runner}' run verify --record '/tmp/it'\\''s/run'`
    assert.equal(commandFor(), complete)
    // The limits are no part of the command: the runner reads them from the record.
    assert.equal(commandFor((policy) => { delete policy.caps.full_gate_runs; policy.gates.max_concurrent_full_gates = null }), complete)
    assert.equal(commandFor((policy) => { policy.gates.round_code = 'verify:custom' }), complete.replace(' run verify ', ' run verify:custom '))
    const none = commandFor((policy) => { delete policy.gates })
    assert.match(none, /^No command can be given here: /)
    assert.ok(!/[<>{}]/.test(none + complete), 'the brief leaves no placeholder in the place of the command')
    // The brief renders that command itself: a gate_commands fact that names
    // the full gate, in any form, is refused. Another target is not that gate.
    for (const commands of ['task check; task verify', 'node x/gate-runner.mjs run verify', 'verify']) {
      assert.throws(() => commandFor(undefined, { ...f.facts, gate_commands: commands }), /facts\.gate_commands names the full gate \(verify\): leave it out, the brief renders the command for that gate itself/)
    }
    assert.equal(commandFor(undefined, { ...f.facts, gate_commands: 'task check; task verify:skills' }), complete)
    assert.equal(commandFor((policy) => { delete policy.gates }, { ...f.facts, gate_commands: 'task verify' }), none)
    console.log('PASS: the brief gives the lane a complete command for its full gate, or says that none can be given')
  }

  // 2) Challenge r1 finding 6: planPolicy keeps the repository's resolved gate target names
  //    even when no ceiling is set, and a provisioned brief prints those custom targets.
  const customDoc = parseToml(gateFixtureToml)
  customDoc.gates.round_code = 'verify:custom'
  customDoc.gates.round_docs = 'check:custom'
  customDoc.gates.secret_scan = 'secrets:custom'
  const customResolved = resolvePolicy(customDoc, {
    rigor: 'thorough', rigorSource: 'operator', tierOverrides: { implementer: 'frontier' },
  })
  assert.equal(customResolved.rounds.full_gate_runs, null)
  assert.equal(customResolved.gates.max_concurrent_full_gates, null)
  const customProjected = planPolicy(customResolved)
  assert.deepEqual(customProjected.gates, {
    round_code: 'verify:custom',
    round_docs: 'check:custom',
    secret_scan: 'secrets:custom',
    max_concurrent_full_gates: null,
  })
  {
    const f = fixture()
    f.plan.policy = customProjected
    f.plan.lane_profiles = [{ lane: f.lane.lane, policy: structuredClone(customProjected) }]
    f.plan.dispatcher.parallel_cap = customProjected.breadth.max_parallel_agents
    f.plan.lanes[0].expansions = []
    const customRevisions = []
    const customContent = { seq: 0, at, reason: 'custom gate targets without ceilings', plan: structuredClone(f.plan) }
    customRevisions.push({ ...customContent, prev_digest: 'genesis', digest: chainDigest(customContent, 'genesis') })
    writeFileSync(f.planFile, JSON.stringify({ schema: 1, slate_id: 's', revisions: customRevisions }))
    execFileSync(process.execPath, [validator, 'plan', f.planFile], { cwd: f.repo, stdio: 'inherit' })
    writeFileSync(f.policyFile, JSON.stringify(customResolved))
    const customResult = JSON.parse(node(f.repo, command, [
      '--slate', 's', '--session', 'owner', '--owner-token', f.token, '--lane', f.lane.lane,
      '--facts', f.factsFile, '--policy', f.policyFile, '--nonce', 'c1', '--at', at,
    ]))
    execFileSync(process.execPath, [validator, 'brief', customResult.brief_path], { cwd: f.repo, stdio: 'inherit' })
    const customBrief = readFileSync(customResult.brief_path, 'utf8')
    assert.ok(customBrief.includes('unbounded (every code round runs task verify:custom)'))
    assert.ok(customBrief.includes('task check:custom + targeted tests for touched files + task secrets:custom (PR CI remains authoritative)'))
    assert.ok(!customBrief.includes('every code round runs task verify)'))
    console.log('PASS: custom round_code without ceilings is preserved in planPolicy and rendered in the provisioned brief')
  }

  // 3) Challenge r2 finding 4: a profile with no gates object (plan written before this
  //    change) names the policy keys and never falls back to default task names.
  {
    const f = fixture()
    const legacyPlan = structuredClone(f.plan)
    delete legacyPlan.policy.gates
    delete legacyPlan.lane_profiles[0].policy.gates
    const { values } = buildBriefValues({
      plan: legacyPlan, lane: f.lane, facts: f.facts,
      nonce: 'legacy-gates', at, generation: 1, active: '/tmp/active.json', runDir: '/tmp/run', defaultBranch: 'main',
    })
    assert.equal(values['full-gate-budget'], 'unbounded (every code round runs [gates].round_code)')
    assert.equal(values['post-budget-fix-gate'], '[gates].round_docs + targeted tests for touched files + [gates].secret_scan (PR CI remains authoritative)')
    assert.ok(!values['full-gate-budget'].includes('task verify'))
    assert.ok(!values['post-budget-fix-gate'].includes('task check'))
    assert.ok(!values['post-budget-fix-gate'].includes('task security:secrets'))
    assert.equal(Object.hasOwn(values, 'max-concurrent-full-gates'), false)
    console.log('PASS: profile without gates names policy keys and never falls back to default task names')
  }
}
NODE
