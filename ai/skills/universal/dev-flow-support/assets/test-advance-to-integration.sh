#!/usr/bin/env bash
# Behavioral test for advance-to-integration.sh: the real run-record writer,
# recorder, exit engine and validators in offline fixture repositories, with
# `gh` and `task` replaced by stubs on PATH. No network, no model calls.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT
node --input-type=module - "$asset_dir" "$test_tmp" <<'JS'
import assert from 'node:assert/strict'
import { readFileSync, writeFileSync, mkdirSync, cpSync, chmodSync, rmSync, existsSync, symlinkSync, renameSync } from 'node:fs'
import { join } from 'node:path'
import { createHash } from 'node:crypto'
import { execFileSync, spawnSync } from 'node:child_process'
const [assets, tmp] = process.argv.slice(2)
const source = join(assets, '../../../../..')
const skills = join(tmp, 'skills')
for (const name of ['dev-flow-support', 'orchestrate', 'review', 'integrate']) cpSync(join(assets, '../..', name), join(skills, name), { recursive: true })
const support = join(skills, 'dev-flow-support/assets')
const command = join(support, 'advance-to-integration.sh')
const writer = join(support, 'run-record.mjs')
const recorder = join(skills, 'review/assets/record-pass.sh')
const validator = join(support, 'validate-result-schemas.mjs')

// Projection is an independent best-effort observer, covered by the real-path
// regressions in test-stage-labels.sh and test-run-record.sh. Isolate only that
// adapter here so the unchanged trace assertions measure publication control.
writeFileSync(join(support, 'stage-labels.mjs'), 'export function projectRecordBestEffort() { return null }\n')

// Stubs: `task` runs the named gate per STUB_<TARGET>; `gh` serves PRs from a JSON file.
const bin = join(tmp, 'bin'), stub = join(tmp, 'stub')
mkdirSync(bin); mkdirSync(stub)
writeFileSync(join(bin, 'task'), `#!/usr/bin/env bash
echo "task $*" >>"${stub}/calls.log"
if [ "$1" = security ] && [ -n "\${STUB_LEASE:-}" ]; then
    printf '%s %s %s\\n' "$DEVFLOW_PORT_START" "$DEVFLOW_PORT_END" "$DEVFLOW_SANDBOX" >"$STUB_LEASE"
    perl -MFcntl=:flock -e 'open(my $d, "<", shift) or die; exit(flock($d, LOCK_EX | LOCK_NB) ? 1 : 0)' "$(git rev-parse --absolute-git-dir)" &&
        echo locked >>"$STUB_LEASE"
    case "$STUB_SECURITY" in
        kill-owner)
            exec perl -MFcntl=:flock -e '
                alarm 10;
                my $owner = getppid;
                $owner > 1 && kill("KILL", $owner) or die "no owner";
                select undef, undef, undef, 0.02 while getppid == $owner;
                for (@ARGV) {
                    open my $fd, "<", $_ or die $!;
                    die "unlocked $_" if flock($fd, LOCK_EX | LOCK_NB);
                }
                print "both locks held after owner death";
            ' .git "$DEVFLOW_GATE_DIR/lane-0.json" ;;
        leader-killed|leader-error|leader-success|stop-owner)
            (sleep 2; echo "$STUB_SECURITY" >>"$STUB_LEASE.late") &
            echo "started child $!"
            case "$STUB_SECURITY" in
                leader-killed) kill -KILL "$$" ;;
                leader-error) exit 9 ;;
                leader-success) exit 0 ;;
                stop-owner) kill -TERM "$PPID"; wait; exit 1 ;;
            esac
            ;;
    esac
fi
if [ "$STUB_SECURITY" = descendant ]; then
    (echo "$1 child-started"; echo child-stderr >&2; sleep 2; echo "$1" >>"$STUB_LEASE.late") &
    if [ "$1" = security ]; then
        DEVFLOW_GATE_SLOT= DEVFLOW_GATE_PROBE_ROOT="${stub}" node "${support}/gate-runner.mjs" run verify --wait-max 0
    fi
    wait
    exit 0
fi
case "$1" in security) mode="\${STUB_SECURITY:-0}" ;; guard:closing-keywords) mode="\${STUB_GUARD:-0}"; [ -n "\${PR_BODY:-}" ] || exit 7 ;; *) mode=missing ;; esac
case "$mode" in missing) echo "task: Task \\"$1\\" does not exist" >&2; exit 200 ;; sleep) sleep 30 ;; kill) kill -9 $$ ;; commit) git commit -q --allow-empty -m gate ;; *) exit "$mode" ;; esac
`)
writeFileSync(join(bin, 'gh'), `#!/usr/bin/env node
const fs = require('node:fs'), file = '${stub}/prs.json', args = process.argv.slice(2)
fs.appendFileSync('${stub}/calls.log', 'gh ' + args.join(' ') + '\\n')
const prs = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : []
if (args[1] === 'list') { console.log(JSON.stringify(prs.filter((p) => p.state === 'OPEN'))); process.exit(0) }
if (args[1] === 'create') {
  if (!args.includes('--draft')) process.exit(9)
  const pr = { number: 7, url: 'https://github.com/example/repo/pull/7', state: 'OPEN', isDraft: process.env.STUB_CREATE_DRAFT !== 'false', headRefOid: process.env.STUB_HEAD,
    headRepository: { name: 'repo' }, headRepositoryOwner: { login: 'example' } }
  fs.writeFileSync(file, JSON.stringify([pr]))
  if (process.env.STUB_CRASH_AFTER_CREATE) fs.writeFileSync('${stub}/crash', '')
  console.log(pr.url); process.exit(0)
}
if (args[1] === 'view') {
  if (fs.existsSync('${stub}/crash')) { fs.rmSync('${stub}/crash'); process.exit(1) }
  const ref = args[2], pr = prs.find((p) => String(p.number) === ref || p.url === ref)
  if (!pr) process.exit(1)
  console.log(JSON.stringify(pr)); process.exit(0)
}
process.exit(3)
`)
chmodSync(join(bin, 'task'), 0o755); chmodSync(join(bin, 'gh'), 0o755)
const baseEnv = { ...process.env, PATH: `${bin}:${process.env.PATH}`, GIT_CONFIG_GLOBAL: join(tmp, 'gitconfig'), GIT_CONFIG_NOSYSTEM: '1' }
delete baseEnv.DEVFLOW_LEASED_PRE_PR // Only the fixture's owner can place its task in a leased group.
delete baseEnv.DEVFLOW_LEASED_COMMAND
for (const k of Object.keys(baseEnv)) if (/^(STUB_|RUN_RECORD_OWNER_TOKEN$)/.test(k)) delete baseEnv[k]
const read = (p) => JSON.parse(readFileSync(p, 'utf8'))
const put = (p, v) => writeFileSync(p, `${JSON.stringify(v, null, 2)}\n`)
const calls = () => existsSync(join(stub, 'calls.log')) ? readFileSync(join(stub, 'calls.log'), 'utf8') : ''
const resetStubs = (prs = []) => { put(join(stub, 'prs.json'), prs); rmSync(join(stub, 'calls.log'), { force: true }) }
const creates = () => calls().split('\n').filter((line) => line.startsWith('gh pr create ')).length
const vendored = 'ai/skills/universal/dev-flow-support/assets'
const prFor = (number, headRefOid, { isDraft = true, owner = 'example' } = {}) => ({ number, url: `https://github.com/${owner}/repo/pull/${number}`, state: 'OPEN', isDraft, headRefOid,
  headRepository: { name: 'repo' }, headRepositoryOwner: { login: owner } })

// A fixture: its own repo and policy, walked to verify, then through each
// confidence stage the caller names, each converged on one empty round.
// `edit` changes the policy on main and the branch alike; `branchEdit` only on
// the branch, so the merge base keeps the original. `engineEdit` vendors the
// tools on main and changes them on the branch.
let counter = 0
function fixture({ edit = (toml) => toml, branchEdit, engineEdit, converge = [], rigor = 'thorough' }) {
  const n = ++counter, repo = join(tmp, `repo${n}`), remote = join(tmp, `remote${n}.git`), branch = `${n}-advance`
  mkdirSync(repo)
  const sh = (cmd, argv) => execFileSync(cmd, argv, { cwd: repo, env: baseEnv, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
  sh('git', ['init', '-q', '-b', 'main'])
  for (const [k, v] of [['user.name', 'Test'], ['user.email', 'test@example.invalid'], ['commit.gpgsign', 'false']]) sh('git', ['config', k, v])
  const toml = edit(readFileSync(join(source, '.devflow.toml'), 'utf8'))
  writeFileSync(join(repo, '.devflow.toml'), toml)
  // A case may make one of these the merge base: `root` has the policy and no
  // registry, `broken` has one that is not JSON.
  sh('git', ['add', '.']); sh('git', ['commit', '-qm', 'policy alone'])
  const root = sh('git', ['rev-parse', 'HEAD'])
  writeFileSync(join(repo, 'agent-registry.json'), 'not JSON\n')
  sh('git', ['add', '.']); sh('git', ['commit', '-qm', 'broken registry'])
  const broken = sh('git', ['rev-parse', 'HEAD'])
  const registry = read(join(source, 'agent-registry.json'))
  registry.trusted_orchestrator_actor_ids = [12345]
  put(join(repo, 'agent-registry.json'), registry)
  if (engineEdit) cpSync(support, join(repo, vendored), { recursive: true, filter: (path) => !/\/test-[^/]+$/.test(path) })
  sh('git', ['add', '.']); sh('git', ['commit', '-qm', 'initial'])
  const base = sh('git', ['rev-parse', 'HEAD'])
  sh('git', ['remote', 'add', 'origin', 'https://github.com/example/repo'])
  sh('git', ['update-ref', 'refs/remotes/origin/main', base])
  sh('git', ['symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main'])
  execFileSync('git', ['init', '-q', '--bare', remote], { env: baseEnv })
  sh('git', ['switch', '-qc', branch])
  writeFileSync(join(repo, 'change.txt'), 'change\n')
  if (branchEdit) writeFileSync(join(repo, '.devflow.toml'), branchEdit(toml))
  if (engineEdit) engineEdit(join(repo, vendored))
  sh('git', ['add', '.']); sh('git', ['commit', '-qm', 'feat: fixture'])
  const head = sh('git', ['rev-parse', 'HEAD'])
  const publish = (sha) => sh('git', ['push', '-qf', remote, `${sha}:refs/heads/${branch}`])
  // Only the command's own git calls reach origin through the bare remote.
  const originEnv = { GIT_CONFIG_COUNT: '1', GIT_CONFIG_KEY_0: `url.${remote}.insteadOf`, GIT_CONFIG_VALUE_0: 'https://github.com/example/repo' }
  publish(head)
  // The retained projection is the merge base's resolution, as the owner
  // resolves it for a branch that edits its own policy.
  const mainToml = join(tmp, `main${n}.toml`)
  writeFileSync(mainToml, toml)
  const resolved = spawnSync(process.execPath, [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', mainToml, '--registry', 'agent-registry.json', '--json', '--rigor', rigor], { cwd: repo, env: baseEnv, encoding: 'utf8' })
  assert.ok([0, 3].includes(resolved.status) && resolved.stdout.trim(), resolved.stderr)
  const policyFile = join(tmp, `policy${n}.json`)
  writeFileSync(policyFile, resolved.stdout)
  const policy = read(policyFile)
  const runId = `run-${n}-advance`, slate = `solo-${runId}`
  const token = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', slate, '--session', 'fixture', '--issues', String(n)])
  const identity = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', token, '--session', 'fixture', '--run-id', runId, '--issue', String(n), '--title', 'fixture', '--url', `https://github.com/example/repo/issues/${n}`, '--branch', branch, '--base', base, '--policy', policyFile, '--actor-id', '12345', '--strategy-source', 'default_strategy']))
  const dir = identity.record_directory
  // The branch's policy differs and main holds no package: first adoption, so
  // the operator names the engine of the pinned tool that runs.
  const pin = branchEdit ? ['--exit-engine', join(support, 'dev-flow-exit.mjs')] : []
  const write = (cmd, ...a) => sh(process.execPath, [writer, cmd, '--owner-token', token, '--slate', slate, '--session', 'fixture', '--run-id', runId, ...a])
  // The advance binding out of an open confidence stage (harmon-devkit#958).
  const bound = (from) => ['--from-stage', from, '--record-digest', `sha256:${createHash('sha256').update(readFileSync(join(dir, 'run.json'))).digest('hex')}`, '--generation', String(identity.generation)]
  write('transition', '--stage', 'claim')
  for (const stage of ['implement', 'verify']) write('transition', '--stage', stage, '--exit', 'fixture done')
  const passFile = join(tmp, `pass${n}.json`), adjFile = join(tmp, `adj${n}.json`)
  const recordRound = (stage, { p1 = false, p2 = p1, status = 20, round = 1, manual = false, beforeReceipt, adjudicate = true, extra = [] } = {}) => {
    const priority = p1 ? 'P1' : 'P2', disposition = p1 ? 'fix' : 'defer'
    const finder = policy.stages[stage].finders[0]
    const findings = p2 ? [{ id: `${stage}-r${round}-${finder}-1`, path: 'change.txt', line: 1, class: 'hardening', provenance: 'original', fingerprint: 'new', priority, recommended_disposition: disposition, evidence: 'fixture finding' }] : []
    put(passFile, { schema: 2, role: stage === 'challenge' ? 'challenger' : 'reviewer', status: 'completed', head,
      produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'), producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: runId, initiated_by: 'human' },
      payload: { stage, round, reviewed_head: head, finder, slot: finder, findings, counts: { P0: 0, P1: 0, P2: 0, P3: 0, [priority]: findings.length },
        ...(stage === 'challenge' ? { attack_scenarios: [{ id: 'attack-1', description: 'tried to break fixture', outcome: 'held', finding_id: null }] } : {}) } })
    put(adjFile, { schema: 2, run_id: runId, stage, round, reviewed_head: head, adjudications: findings.map((f) => ({ finding_id: f.id, reviewer_priority: priority, adjudicated_priority: priority, disposition, reason: 'follow-up hardening', evidence: 'fixture proof', override: null })) })
    if (manual) {
      write('receipt', '--pass', passFile)
      write('adjudicate', '--file', adjFile)
      return
    }
    beforeReceipt?.()
    const r = spawnSync('bash', [recorder, '--repo-root', repo, '--slate', slate, '--session', 'fixture', '--run-id', runId, '--pass', passFile, '--head', head, '--policy', join(repo, '.devflow.toml'), ...(adjudicate ? ['--adjudication', adjFile] : []), ...pin, ...extra], { cwd: repo, env: { ...baseEnv, RUN_RECORD_OWNER_TOKEN: token }, encoding: 'utf8' })
    assert.equal(r.status, status, `fixture ${stage} round ${round} exit: ${r.stdout}${r.stderr}`)
    return r
  }
  for (const [i, stage] of converge.entries()) { write('transition', '--stage', stage, '--exit', 'fixture done', ...(i ? bound(converge[i - 1]) : [])); recordRound(stage) }
  const body = join(tmp, `body${n}.md`)
  writeFileSync(body, `Refs #${n}\n`)
  const advance = (env = {}, extra = [], { as = slate, tool = command, cwd = repo } = {}) => {
    const captured = sh('git', ['rev-parse', branch])
    const r = spawnSync('bash', [tool, '--repo', 'example/repo', '--slate', as, '--session', 'fixture', '--run-id', runId, '--title', 'feat: fixture', '--body-file', body, ...pin, ...extra],
      { cwd, env: { ...baseEnv, ...originEnv, RUN_RECORD_OWNER_TOKEN: token, STUB_HEAD: head, ...env }, encoding: 'utf8' })
    if (r.stdout.trim()) {
      const outcome = JSON.parse(r.stdout)
      assert.deepEqual([outcome.run, outcome.head], [{ run_id: runId, generation: 1 }, captured], 'outcome binds the run, generation and captured head')
      const file = join(tmp, `outcome-${n}.json`)
      writeFileSync(file, r.stdout)
      const valid = spawnSync(process.execPath, [validator, 'stage-outcome', file], { encoding: 'utf8' })
      assert.equal(valid.status, 0, `stage outcome invalid: ${valid.stderr}`)
      r.outcome = outcome
    }
    return r
  }
  const record = () => read(join(dir, 'run.json'))
  const stages = () => record().stage_transitions.map((t) => t.stage)
  return { repo, dir, head, base, root, broken, sh, write, bound, publish, advance, stages, recordRound, record }
}
// The run.json selection of a run that added SLUG to its challenge stage.
const addedFinder = ({ dir }, slug) => {
  const configured = read(join(dir, 'policy.json')).stages.challenge.finders
  return [{ stage: 'challenge', configured, requested: [slug], effective: [...configured, slug] }]
}
const expect = (r, code, outcome, label) => {
  assert.equal(r.status, code, `${label}: ${r.stdout}${r.stderr}`)
  assert.equal(r.outcome?.outcome, outcome, `${label}: outcome`)
}

// 1. Default policy: challenge, then review, each capped at 4; review_trigger after-ci.
const f = fixture({ converge: ['challenge'] })
const runBytes = () => readFileSync(join(f.dir, 'run.json'), 'utf8')
const unchanged = (label, fn) => { const before = runBytes(); fn(); assert.equal(runBytes(), before, `${label}: run.json changed`) }
resetStubs()
unchanged('review owed', () => expect(f.advance(), 4, 'judgment-needed', 'challenge advance while review is owed'))
f.write('transition', '--stage', 'review', '--exit', 'converged: fixture', ...f.bound('challenge'))
unchanged('not converged', () => expect(f.advance(), 4, 'judgment-needed', 'review has no advance verdict'))
f.recordRound('review')
writeFileSync(join(f.repo, 'later.txt'), 'later\n')
f.sh('git', ['add', '.']); f.sh('git', ['commit', '-qm', 'fix: later'])
unchanged('head moved', () => expect(f.advance(), 4, 'judgment-needed', 'head moved past the converged round'))
const grant = ['--stage', 'review', '--round', '2', '--actor', 'maintainer']
const overridePolicy = ['--policy', '.devflow.toml', '--merge-base-policy', '.devflow.toml']
const request = ['upward-override', ...overridePolicy, ...grant, '--instruction']
unchanged('stale override', () => assert.throws(() => f.write(...request, 'old head'), /current head/))
f.sh('git', ['reset', '-q', '--hard', f.head])
// The shipped engine never advances past a moved head, but a supplied
// (merge-base) engine is not this one: an advance whose last round reviewed
// another head is refused by the command's own reviewed-head guard.
mkdirSync(join(tmp, 'stale/lib'), { recursive: true })
cpSync(join(support, 'lib/merge-base-policy.sh'), join(tmp, 'stale/lib/merge-base-policy.sh'))
const staleEngine = join(tmp, 'stale/stale-engine.mjs')
const { challenge, review, integration, remediation, min_rounds } = read(join(f.dir, 'policy.json')).rounds
const resolvedRounds = JSON.stringify({ challenge, review, integration, remediation, min_rounds })
writeFileSync(staleEngine, `const verification = process.argv.includes('--verification-only')
console.log(JSON.stringify({ stage: 'review', outcome: 'converged', reason: 'empty_round', action: 'advance', diagnostics: [], ...(verification ? { rounds: [{ round: 1, reviewed_head: '${f.base}' }], resolved_rounds: ${resolvedRounds} } : {}) }))
process.exitCode = 20
`)
unchanged('reviewed head differs', () => {
  const stale = f.advance({}, ['--exit-engine', staleEngine])
  expect(stale, 4, 'judgment-needed', 'last round reviewed another head')
  assert.match(stale.stderr, new RegExp(`review round 1 reviewed ${f.base}, but the branch head is ${f.head}`), 'the reviewed-head guard refuses it')
})
// With an added finder in run.json, an engine that ignores the registry is
// refused before it runs: this one would answer converged/advance.
{
  const before = runBytes()
  put(join(f.dir, 'run.json'), { ...f.record(), finder_selection: addedFinder(f, 'copilot-adversarial') })
  const unaware = f.advance({}, ['--exit-engine', staleEngine])
  writeFileSync(join(f.dir, 'run.json'), before)
  expect(unaware, 2, 'terminal-blocker', 'an engine that does not check added finders')
  assert.match(unaware.stderr, /does not check added finders against the registry/)
}
writeFileSync(join(f.repo, '.devflow.toml'), `${readFileSync(join(f.repo, '.devflow.toml'), 'utf8')}# uncommitted\n`)
unchanged('dirty policy', () => expect(f.advance(), 3, 'terminal-blocker', 'uncommitted policy edit before the verdict'))
f.sh('git', ['checkout', '--', '.devflow.toml'])
assert.equal(calls(), '', 'no gate or GitHub call before an advance verdict')
console.log('PASS: only an advance verdict on the captured head starts the chain')

// The trusted stage owner comes from outside the checkout. Schema support
// and cancellation of the leased task are separate preconditions.
{
  const lane = fixture({ converge: ['challenge', 'review'] })
  const pool = join(tmp, 'gate pool'), trace = join(tmp, 'gate-lease')
  mkdirSync(pool)
  const env = { DEVFLOW_GATE_DIR: pool, DEVFLOW_PORT_START: 'ambient', DEVFLOW_PORT_END: 'ambient',
    DEVFLOW_SANDBOX: 'ambient', STUB_LEASE: trace, STUB_SECURITY: '1' }
  const advance = (mode = '1', root = lane.repo, selectors = {}) => lane.advance({ ...env, ...selectors, STUB_SECURITY: mode },
    ['--repo-root', root, '--security-timeout-sec', '1'], { cwd: tmp })
  resetStubs()
  expect(advance(), 3, 'terminal-blocker', 'legacy unleased task')
  assert.equal(readFileSync(trace, 'utf8'), 'ambient ambient ambient\n')
  const launcher = join(skills, 'orchestrate/assets/provision-lane.mjs')
  const marker = join(lane.repo, '.git/dev-flow-lease-main.json')
  assert.ok(!existsSync(marker), 'legacy gate allocated a grant')
  execFileSync(process.execPath, [launcher, 'lease', lane.repo], { cwd: tmp, env: { ...baseEnv, ...env } })
  const { id, environment } = read(marker)
  const binding = join(lane.dir, 'lane-lease.json')
  const lease = { run_id: lane.record().run_id, generation: 1, id }
  assert.ok(!existsSync(binding), 'solo run unexpectedly bound a lease')
  // Model a pre-lease package outside the lane. Keep the real writer and
  // validator, narrowing only the fixture schema to its older vocabulary.
  const older = join(tmp, 'older support')
  cpSync(support, older, { recursive: true })
  const schemaFile = join(older, 'schemas/run.schema.json')
  const schema = read(schemaFile)
  delete schema.properties.receipts.items.oneOf.find(rule => rule.properties.kind.const === 'pass').properties.digest
  delete schema.properties.escaped_defects
  put(schemaFile, schema)
  const runFile = join(tmp, 'governing-run.json')
  const legacy = read(join(source, 'ai/schemas/fixtures/run.schema/valid/receipts-transition-pass.json'))
  const { chainDigest, validateFile } = await import(writer)
  const defect = { introducing_pr: 1, missed_stage: 'review', finder: 'codex', class: 'race', at: legacy.started_at }
  const digested = structuredClone(legacy)
  digested.receipts.find(r => r.kind === 'pass').digest = 'sha256:' + 'a'.repeat(64)
  const attributed = { ...legacy, escaped_defects: [{ ...defect, seq: 0, prev_digest: 'genesis', digest: chainDigest(defect, 'genesis') }] }
  const { validateFile: validateOlder } = await import(join(older, 'run-record.mjs'))
  put(runFile, legacy)
  validateOlder('run', runFile, 'older package')
  for (const [record, field] of [[digested, 'digest'], [attributed, 'escaped_defects']]) {
    put(runFile, record)
    validateFile('run', runFile, 'supported package')
    assert.throws(() => validateOlder('run', runFile, 'older package'), new RegExp('unexpected property ' + field))
    assert.deepEqual(read(runFile), record)
  }
  resetStubs()
  const locked = [environment.DEVFLOW_PORT_START, environment.DEVFLOW_PORT_END, environment.DEVFLOW_SANDBOX].join(' ') + '\nlocked\n'
  rmSync(trace)
  expect(advance(), 3, 'terminal-blocker', 'standalone leased task')
  assert.equal(readFileSync(trace, 'utf8'), locked, 'solo gate ignored its checkout lease')
  resetStubs()
  renameSync(join(pool, 'lane-0.json'), join(pool, 'lost'))
  expect(advance(), 3, 'terminal-blocker', 'lost standalone grant')
  assert.equal(calls(), '', 'lost standalone lease reached the gate')
  renameSync(join(pool, 'lost'), join(pool, 'lane-0.json'))
  const instructions = readFileSync(join(support, '../SKILL.md'), 'utf8').split('## Starting a gate')[1].split('\n## ')[0]
  assert.match(instructions.replace(/\s+/g, ' '), /Before creating a run.*recorder.*writer.*schema.*digest.*escaped_defects/,
    'missing governing package compatibility check')
  console.log('PASS: the governing schema must accept planned fields and the owner must verify the standalone lease')

  const sibling = join(tmp, 'reused')
  const subdir = join(lane.repo, 'subdir')
  mkdirSync(subdir)
  const attach = () => lane.sh('git', ['worktree', 'add', '-q', '--detach', sibling, lane.head])
  attach()
  const selectors = { GIT_DIR: lane.sh('git', ['-C', sibling, 'rev-parse', '--absolute-git-dir']), GIT_WORK_TREE: sibling }
  for (const root of [lane.repo, subdir]) {
    const conflict = advance('1', root, selectors)
    assert.equal(calls(), '', 'same-head sibling redirected the gate')
    assert.equal(conflict.status, 2)
    assert.match(conflict.stderr, /inherited Git selectors conflict/)
  }
  expect(advance('1', lane.repo, { GIT_DIR: join(lane.repo, '.git'), GIT_WORK_TREE: lane.repo }),
    3, 'terminal-blocker', 'matching selectors')
  assert.equal(calls(), 'task security\n')
  assert.match(readFileSync(trace, 'utf8'), /locked\n$/)

  // A missing anchor is ambiguous. Only a proven replacement can run
  // without the predecessor's lease, and a run binding still wins.
  execFileSync(process.execPath, [launcher, 'lease', sibling], { cwd: tmp, env: { ...baseEnv, ...env } })
  const linked = join(lane.repo, '.git/dev-flow-lease-linked-reused.json')
  const anchor = linked + '.anchor'
  resetStubs()
  renameSync(anchor, anchor + '.saved')
  expect(advance('1', sibling), 3, 'terminal-blocker', 'missing anchor')
  assert.equal(calls(), '')
  renameSync(anchor + '.saved', anchor)
  lane.sh('git', ['worktree', 'remove', sibling])
  attach()
  put(binding, { ...lease, id: read(linked).id })
  expect(advance('1', sibling), 3, 'terminal-blocker', 'bound predecessor')
  assert.equal(calls(), '')
  rmSync(binding)
  renameSync(launcher, launcher + '.trusted')
  expect(advance('1', sibling), 3, 'terminal-blocker', 'unleased replacement')
  renameSync(launcher + '.trusted', launcher)
  assert.equal(calls(), 'task security\n', 'stale marker blocked an ordinary replacement')
  assert.equal(readFileSync(trace, 'utf8'), 'ambient ambient ambient\n')
  put(binding, lease)
  expect(advance(), 3, 'terminal-blocker', 'leased task fails')
  assert.equal(readFileSync(trace, 'utf8'), [environment.DEVFLOW_PORT_START, environment.DEVFLOW_PORT_END,
    environment.DEVFLOW_SANDBOX].join(' ') + '\nlocked\n')
  resetStubs()
  const beforeTimeout = lane.record()
  const lostOwner = advance('kill-owner')
  assert.equal(lostOwner.signal, 'SIGKILL')
  assert.match(lostOwner.stderr, /both locks held after owner death/)
  assert.equal(calls(), 'task security\n')
  assert.deepEqual(lane.record(), beforeTimeout)
  execFileSync('perl', ['-MFcntl=:flock', '-e', 'for (@ARGV) { open my $fd, "<", $_ or die $!; flock($fd, LOCK_EX | LOCK_NB) or die "still locked $_" }',
    join(lane.repo, '.git'), join(pool, 'lane-0.json')])
  resetStubs()
  // Both children inherit the captured streams, so a survivor writes its
  // sentinel before spawnSync can see EOF. No timing guess or PID probe.
  const timeout = advance('descendant')
  expect(timeout, 3, 'terminal-blocker', 'leased task timeout')
  assert.match(timeout.stderr, /ETIMEDOUT/)
  assert.match(timeout.stderr, /security child-started/)
  assert.match(timeout.stderr, /verify child-started/)
  assert.match(timeout.stderr, /child-stderr/)
  expect(advance(), 3, 'terminal-blocker', 'immediate leased retry')
  assert.equal(calls(), 'task security\ntask verify\ntask security\n')
  assert.match(readFileSync(trace, 'utf8'), /locked\n$/)
  assert.deepEqual(lane.record(), beforeTimeout)
  assert.ok(!existsSync(trace + '.late'), 'a direct or nested gate child survived the leased timeout')
  for (const [mode, diagnostic] of [['leader-killed', /signal SIGKILL/], ['leader-error', /exit 9/], ['stop-owner', /SIGTERM/]]) {
    resetStubs()
    const ended = advance(mode)
    expect(ended, 3, 'terminal-blocker', mode)
    assert.match(ended.stderr, /started child [1-9]/)
    assert.match(ended.stderr, diagnostic)
    assert.equal(readFileSync(trace, 'utf8'), locked)
    expect(advance(), 3, 'terminal-blocker', 'immediate retry after ' + mode)
    assert.equal(readFileSync(trace, 'utf8'), locked)
    assert.equal(calls(), 'task security\ntask security\n')
    assert.deepEqual(lane.record(), beforeTimeout)
    assert.ok(!existsSync(trace + '.late'), mode + ' left a gate child running')
  }
  // A zero exit cannot authorize publication when group cleanup fails.
  const denied = join(tmp, 'deny-group-kill.mjs')
  writeFileSync(denied, `
const kill = process.kill
process.kill = (pid, signal) => {
  if (pid < 0 && signal === 'SIGKILL') throw Object.assign(new Error('fixture denial'), { code: 'EPERM' })
  return kill(pid, signal)
}`)
  resetStubs()
  const refused = advance('0', lane.repo, { NODE_OPTIONS: '--import="' + denied + '"' })
  expect(refused, 3, 'terminal-blocker', 'group cleanup denied')
  assert.match(refused.stderr, /cannot stop gate group: fixture denial/)
  assert.equal(calls(), 'task security\n')
  assert.deepEqual(lane.record(), beforeTimeout)
  for (const change of [{ generation: 2 }, { run_id: 'other' }, { id: undefined }, { id: '00000000-0000-4000-8000-000000000000' }]) {
    resetStubs()
    put(binding, { ...lease, ...change })
    expect(advance(), 3, 'terminal-blocker', 'stale lease')
    assert.equal(calls(), '', 'invalid lease reached a gate or PR operation')
  }
  put(binding, lease)
  // A Git failure during the locked second checkout check keeps its own
  // blocked outcome. Only the owner runs this check with the admin lock.
  const gitStub = join(bin, 'git')
  writeFileSync(gitStub, `#!/usr/bin/env bash
if [ "$*" = 'status --porcelain' ] && ! perl -MFcntl=:flock -e 'open(my $d, "<", shift) or die; exit(flock($d, LOCK_EX | LOCK_NB) ? 0 : 1)' "${lane.repo}/.git"; then
  exit 77
fi
exec "${execFileSync('which', ['git'], { encoding: 'utf8' }).trim()}" "$@"
`)
  chmodSync(gitStub, 0o755)
  const gitError = advance()
  rmSync(gitStub)
  expect(gitError, 2, 'terminal-blocker', 'locked checkout Git failure')
  assert.match(gitError.stderr, /git status failed \(exit 77\)/)
  assert.doesNotMatch(gitError.stderr, /could not verify lane lease/)
  const feature = join(lane.repo, '.git/feature.mjs')
  writeFileSync(feature, `import { writeFileSync } from 'node:fs'; writeFileSync(process.env.STUB_LEASE, 'feature')`)
  rmSync(trace)
  renameSync(launcher, launcher + '.trusted')
  symlinkSync(feature, launcher)
  expect(advance(), 3, 'terminal-blocker', 'feature launcher')
  const nested = advance('1', subdir)
  expect(nested, 3, 'terminal-blocker', 'feature launcher outside caller subdirectory')
  assert.match(nested.stderr, /cannot load a lane launcher from the feature worktree/)
  assert.ok(!existsSync(trace), 'executed the feature launcher or the gate')
  rmSync(launcher)
  renameSync(launcher + '.trusted', launcher)
  resetStubs([prFor(71, lane.head)])
  expect(advance('leader-success'), 0, 'progress', 'leased task succeeds on the captured head')
  assert.ok(!existsSync(trace + '.late'), 'successful leader left a gate child running')
  assert.equal(lane.record().pr.number, 71)
  console.log('PASS: external pre_pr owner verifies the generation and holds the checkout lease through the gate')
}

for (const [label, env, extra = []] of [
  ['gate exits non-zero', { STUB_SECURITY: '1' }],
  ['gate target missing', { STUB_SECURITY: 'missing' }],
  ['gate times out', { STUB_SECURITY: 'sleep' }, ['--security-timeout-sec', '1']],
  ['gate is killed', { STUB_SECURITY: 'kill' }],
  ['gate commits during the run', { STUB_SECURITY: 'commit' }],
]) {
  resetStubs()
  expect(f.advance(env, extra), 3, 'terminal-blocker', label)
  f.sh('git', ['reset', '-q', '--hard', f.head])
  assert.equal(f.stages().at(-1), 'security', `${label}: run stays in security`)
  assert.ok(!calls().includes('gh '), `${label}: no PR work after a failed gate`)
}
writeFileSync(join(f.repo, 'stray.txt'), 'untracked\n')
resetStubs()
expect(f.advance(), 3, 'terminal-blocker', 'dirty worktree')
assert.ok(!calls().includes('task security'), 'a dirty worktree never runs the gate')
rmSync(join(f.repo, 'stray.txt'))
resetStubs()
expect(f.advance({ RUN_RECORD_OWNER_TOKEN: 'not-the-owner-token' }), 2, 'terminal-blocker', 'invalid owner token on a security rerun')
assert.equal(calls(), '', 'an unproven owner runs no gate and publishes nothing')
const otherToken = f.sh(process.execPath, [writer, 'lock', 'acquire', '--slate', 'other-slate', '--session', 'fixture', '--issues', '99'])
expect(f.advance({ RUN_RECORD_OWNER_TOKEN: otherToken }, [], { as: 'other-slate' }), 2, 'terminal-blocker', 'valid token for a slate that does not own the run')
assert.equal(calls(), '', 'another slate runs no gate and publishes nothing')
assert.equal(f.stages().filter((s) => s === 'security').length, 1, 'resume never re-enters security')
assert.match(f.record().stage_transitions.at(-2).exit, new RegExp(`^converged: [a-z_]+, round 1 at ${f.head}$`))
console.log('PASS: a failed or indeterminate pre_pr gate blocks the transition')

const otherHead = prFor(3, f.base)
const notDraft = prFor(4, f.head, { isDraft: false })
for (const [label, env, prs = [], setup = () => {}, teardown = () => {}] of [
  ['closing-keywords preflight fails', { STUB_GUARD: '1' }],
  ['remote branch is not at the head', {}, [], () => f.publish(f.base), () => f.publish(f.head)],
  ['open PR at another head', {}, [otherHead]],
  ['open PR that is not a draft', {}, [notDraft]],
  ['created PR is not a draft', { STUB_CREATE_DRAFT: 'false' }],
]) {
  resetStubs(prs); setup()
  expect(f.advance(env), 5, 'terminal-blocker', label)
  teardown()
  assert.equal(f.record().pr, null, `${label}: nothing bound`)
  assert.equal(f.stages().at(-1), 'security', `${label}: integration not entered`)
}
console.log('PASS: the draft is published, adopted and verified, or the chain stops')

resetStubs()
expect(f.advance({ STUB_CRASH_AFTER_CREATE: '1' }), 5, 'terminal-blocker', 'crash after the PR exists')
assert.equal(f.record().pr, null)
const resumed = f.advance()
expect(resumed, 0, 'progress', 'restart adopts the PR')
assert.equal(creates(), 1, 'no second PR is opened')
assert.match(calls(), /gh pr create --draft /)
assert.deepEqual(f.record().pr, { number: 7, url: 'https://github.com/example/repo/pull/7' })
assert.deepEqual(f.stages().slice(-3), ['review', 'security', 'integration'])
assert.equal(resumed.outcome.next_action.stage, 'integration')
assert.match(resumed.outcome.detail, /drive-codex-cycle\.sh, which waits for CI/)
expect(f.advance(), 0, 'progress', 'rerun after integration entry')
assert.equal(f.stages().filter((s) => s === 'integration').length, 1, 'a rerun enters integration once')
assert.equal(creates(), 1)
console.log('PASS: a crash after the PR exists adopts it on restart; reruns are idempotent')

// 2. Review cap 0 lets challenge advance; a with-push trigger names the driver now.
const g = fixture({
  edit: (toml) => toml.replace(/(\[rounds\.thorough\][^[]*?review\s*=\s*)4/, '$10').replace(/^review_trigger = "after-ci"$/m, 'review_trigger = "with-push"'),
  converge: ['challenge'],
})
// A same-named fork PR is never adopted, and a missing trigger-timing checker
// blocks before integration is entered.
const checker = join(skills, 'integrate/assets/check-codex-cloud-review.sh')
resetStubs([prFor(5, g.head, { owner: 'someone' })])
cpSync(checker, `${checker}.saved`); rmSync(checker)
expect(g.advance(), 2, 'terminal-blocker', 'trigger-timing checker missing')
cpSync(`${checker}.saved`, checker); rmSync(`${checker}.saved`)
assert.equal(creates(), 1, 'the fork PR was ignored and the lane opened its own')
assert.equal(g.stages().at(-1), 'security', 'a missing checker blocks before integration')
assert.equal(g.record().pr, null)
const pushed = g.advance()
expect(pushed, 10, 'progress', 'challenge advance under review cap 0')
assert.deepEqual(g.stages().slice(-3), ['challenge', 'security', 'integration'])
assert.match(pushed.outcome.detail, /drive-codex-cycle\.sh now/)
assert.equal(creates(), 1)
assert.deepEqual(g.record().pr, { number: 7, url: 'https://github.com/example/repo/pull/7' })
console.log('PASS: review cap 0 advances from challenge; with-push names the driver now; fork PRs and a missing checker never enter integration')

// A crash between the integration transition and bind-pr: the rerun binds the
// verified draft without opening another one; a non-draft is never bound, and a
// branch that moved after the gates is never bound either.
const k = fixture({ converge: ['challenge', 'review'] })
k.write('transition', '--stage', 'security', '--exit', 'converged: fixture', ...k.bound('review'))
k.write('transition', '--stage', 'integration', '--exit', `security: security exit 0 at ${k.head}; draft PR #9`)
writeFileSync(join(k.repo, 'later.txt'), 'later\n')
k.sh('git', ['add', '.']); k.sh('git', ['commit', '-qm', 'fix: later'])
resetStubs([prFor(9, k.sh('git', ['rev-parse', 'HEAD']))])
expect(k.advance(), 4, 'judgment-needed', 'branch moved after integration entry')
assert.equal(k.record().pr, null, 'a moved head binds nothing')
k.sh('git', ['reset', '-q', '--hard', k.head])
resetStubs([{ ...notDraft, headRefOid: k.head }])
expect(k.advance(), 5, 'terminal-blocker', 'unbound integration entry with a non-draft PR')
assert.equal(k.record().pr, null)
resetStubs([prFor(9, k.head)])
expect(k.advance(), 0, 'progress', 'unbound integration entry')
assert.deepEqual(k.record().pr, { number: 9, url: 'https://github.com/example/repo/pull/9' })
assert.equal(creates(), 0, 'binding after integration entry opens no PR')
assert.ok(!calls().includes('task security'), 'an entered integration does not re-run the gate')
console.log('PASS: a crash before bind-pr binds the existing draft on restart')

// A branch that lowers its own review cap cannot advance on it: with no
// merge-base flag the merge base's cap of 4 governs, and one P2-only round is
// not convergence there, although the branch's cap of 1 calls it a clean cap.
const m = fixture({ branchEdit: (toml) => toml.replace(/(\[rounds\.thorough\][^[]*?review\s*=\s*)4/, '$11'), converge: ['challenge'] })
m.write('transition', '--stage', 'review', '--exit', 'converged: fixture', ...m.bound('challenge'))
m.recordRound('review', { p2: true, status: 25 })
resetStubs()
expect(m.advance(), 4, 'judgment-needed', 'self-lowered review cap')
assert.equal(m.stages().at(-1), 'review', 'the branch policy never advances its own run')
assert.equal(calls(), '')
console.log('PASS: the merge-base policy governs when no merge-base flag is passed')

// A retained policy.json that drifted from the policy the engine resolves
// (review 0 retained, 4 resolved) would pick challenge as the stage to leave:
// the drift blocks before any gate, PR or record write.
const d = fixture({ converge: ['challenge'] })
const retained = read(join(d.dir, 'policy.json'))
retained.rounds.review = 0
put(join(d.dir, 'policy.json'), retained)
const driftBefore = readFileSync(join(d.dir, 'run.json'), 'utf8')
resetStubs()
assert.throws(() => d.write('upward-override', ...overridePolicy, '--stage', 'challenge', '--round', '2',
  '--actor', 'maintainer', '--instruction', 'extra pass'), /retained policy rounds differ.*review/)
expect(d.advance(), 2, 'terminal-blocker', 'retained rounds drift from the resolved policy')
assert.equal(readFileSync(join(d.dir, 'run.json'), 'utf8'), driftBefore, 'drift writes no record')
assert.equal(calls(), '', 'drift runs no gate and publishes nothing')
console.log('PASS: retained-policy drift from the engine resolution blocks')

// 3. Both confidence caps 0 and no integration cycle: the cap-0 verdict advances verify.
const h = fixture({
  edit: (toml) => toml.replace(/(\[rounds\.thorough\][^[]*?)challenge\s*=\s*4([^[]*?)review\s*=\s*4([^[]*?)integration\s*=\s*5([^[]*?)min_rounds\s*=\s*1/, '$1challenge = 0$2review = 0$3integration = 0$4min_rounds = 0'),
})
resetStubs()
const capped = h.advance()
expect(capped, 11, 'progress', 'cap-0 advance from verify')
assert.deepEqual(h.stages().slice(-3), ['verify', 'security', 'integration'])
assert.match(h.record().stage_transitions.at(-3).exit, new RegExp(`^capped: disabled at ${h.head}$`))
assert.match(h.record().stage_transitions.at(-2).exit, new RegExp(`^security: security exit 0 at ${h.head}; draft PR #7$`))
console.log('PASS: a cap-0 stage advances; integration cap 0 owes no cycle')

// An integration cap above 0 with codex-cloud not gating owes no Codex cycle
// either: the command agrees with the shared codexRequired.
const ungated = (toml) => {
  const edited = toml.replace(/(\{ id = "codex-cloud",.*?gates = )true/, '$1false')
  assert.notEqual(edited, toml, 'fixture disables codex-cloud gating')
  return edited
}
const q = fixture({ edit: ungated, converge: ['challenge', 'review'] })
assert.ok(read(join(q.dir, 'policy.json')).rounds.integration > 0)
resetStubs()
expect(q.advance(), 11, 'progress', 'Codex not required under a positive integration cap')
assert.equal(q.stages().at(-1), 'integration')
console.log('PASS: Codex not required owes no cycle under a positive integration cap')

// An upward override of a converged review (harmon-devkit#2437) is owed its
// pass: the chain stops while that round is unadjudicated, and the override is
// spent once the round is adjudicated.
const o = fixture({ converge: ['challenge', 'review'] })
o.write(...request, 'one more review pass')
resetStubs()
const overridden = readFileSync(join(o.dir, 'run.json'), 'utf8')
const owed = o.advance()
expect(owed, 4, 'judgment-needed', 'outstanding upward override')
assert.match(owed.stderr, /upward override of review round 2 \(maintainer\) is outstanding/)
assert.equal(readFileSync(join(o.dir, 'run.json'), 'utf8'), overridden, 'an owed override leaves run.json unchanged')
assert.equal(calls(), '', 'no gate or GitHub call while an override is owed')
o.recordRound('review', { round: 2 })
const withdraw = (run) => run.write('revoke-upward-override', ...grant, '--grant-at', run.record().upward_overrides[0].at, '--instruction', 'withdraw request')
assert.throws(() => withdraw(o), /no outstanding/)
expect(o.advance(), 0, 'progress', 'spent upward override')
assert.equal(o.stages().at(-1), 'integration')
console.log('PASS: an outstanding upward override stops the chain; adjudicating its round spends it')

// A pending destination (harmon-devkit#1008) is honored before any gate, PR or
// record write: on the way (security) the chain advances; away from the stage
// the command enters next (implement) it stops at entry and on resume alike.
const redirect = (run, to, instruction) => run.write('directive', '--kind', 'move-to-stage', '--to-stage', to, '--actor', 'maintainer',
  '--source', 'operator session', '--instruction', instruction, '--head', run.head)
const routed = fixture({ converge: ['challenge', 'review'] })
redirect(routed, 'security', 'Go to security next.')
resetStubs()
expect(routed.advance(), 0, 'progress', 'a pending destination on the way')
assert.equal(routed.stages().at(-1), 'integration')
redirect(routed, 'implement', 'Go back and fix it first.')
const resumeBefore = readFileSync(join(routed.dir, 'run.json'), 'utf8')
resetStubs([prFor(7, routed.head)])
const held = routed.advance()
expect(held, 2, 'terminal-blocker', 'resume while implement is pending')
assert.match(held.stderr, /directs the run to implement; no further integration work is dispatched/)
assert.equal(readFileSync(join(routed.dir, 'run.json'), 'utf8'), resumeBefore, 'a held resume writes no record')
assert.equal(calls(), '', 'a held resume makes no GitHub call')
const away = fixture({ converge: ['challenge', 'review'] })
redirect(away, 'implement', 'Go back and fix it first.')
const entryBefore = readFileSync(join(away.dir, 'run.json'), 'utf8')
resetStubs()
const stopped = away.advance()
expect(stopped, 2, 'terminal-blocker', 'entry while implement is pending')
assert.match(stopped.stderr, /directs the run to implement; no further security work is dispatched/)
assert.equal(readFileSync(join(away.dir, 'run.json'), 'utf8'), entryBefore, 'a held entry writes no record')
assert.equal(calls(), '', 'a held entry runs no gate and publishes nothing')
console.log('PASS: a pending destination away from integration stops the advance and its resume before any side effect')

const skipped = fixture({})
skipped.write('transition', '--stage', 'review', '--exit', 'skipped challenge')
skipped.recordRound('review', { manual: true })
assert.throws(() => skipped.write(...request, 'premature'), /stage-skipping is legal only under a cap-0 policy/)
assert.equal(skipped.record().upward_overrides, undefined)
console.log('PASS: a manually adjudicated review cannot override a skipped mandatory challenge')

const revoked = fixture({ converge: ['challenge', 'review'] })
revoked.write(...request, 'one more pass')
withdraw(revoked)
resetStubs()
expect(revoked.advance(), 0, 'progress', 'revoked override')
assert.equal(revoked.stages().at(-1), 'integration')
console.log('PASS: revocation releases the hold on advancement')

const late = fixture({ converge: ['challenge', 'review'] })
late.write(...request, 'one more pass')
late.recordRound('review', { round: 2, beforeReceipt: () => withdraw(late), adjudicate: false, status: 23 })
assert.ok(late.record().receipts.some((r) => r.kind === 'pass' && r.file.startsWith('review-r2-')))
assert.equal(read(join(late.dir, 'verdict.json')).action, 'adjudicate')
assert.ok(!existsSync(join(late.dir, 'adjudications/review-r2.json')))
console.log('PASS: a late pass after withdrawal is admitted and still needs adjudication')

const forensic = fixture({ rigor: 'forensic' })
forensic.write('transition', '--stage', 'challenge', '--exit', 'fixture')
forensic.recordRound('challenge', { status: 0 })
assert.throws(() => forensic.write('upward-override', '--stage', 'challenge', '--round', '2', '--actor', 'maintainer',
  '--instruction', 'extra pass', ...overridePolicy, '--rigor', 'thorough'), /continue\/below_threshold/)
assert.equal(forensic.record().upward_overrides, undefined)
console.log('PASS: a forensic run cannot use thorough to make its mandatory second round optional')

const pending = fixture({ converge: ['challenge'] })
pending.write('transition', '--stage', 'review', '--exit', 'fixture', ...pending.bound('challenge'))
pending.recordRound('review', { p2: true, status: 0 })
put(join(pending.dir, 'verdict.json'), { stage: 'review', outcome: 'converged', action: 'advance', rounds_counted: 1 })
assert.throws(() => pending.write(...request, 'premature'), /continue\/below_threshold/)
assert.equal(read(join(pending.dir, 'run.json')).upward_overrides, undefined)
console.log('PASS: a nonconverged adjudication cannot be overridden using a stale verdict')
pending.recordRound('review', { round: 2 })
rmSync(join(pending.dir, 'adjudications/review-r1.json'))
assert.throws(() => pending.write('upward-override', '--stage', 'review', '--round', '3', '--actor', 'maintainer',
  '--instruction', 'extra pass', ...overridePolicy), /missing adjudication/)
assert.equal(pending.record().upward_overrides, undefined)
console.log('PASS: a lost earlier adjudication prevents a grant even after a clean last round')

// Only the merge base's own copy judges a change to the engine
// (harmon-devkit#793). `rogue` answers converged/advance to everything.
const rogueLog = join(tmp, 'rogue.log')
const rogue = (dir) => {
  const file = join(dir, 'dev-flow-exit.mjs'), anchor = 'const HERE = ', text = readFileSync(file, 'utf8')
  assert.equal(text.split(anchor).length, 2, 'fixture needs one anchor in the engine')
  writeFileSync(file, text.replace(anchor, () => `if (process.argv[1]?.endsWith('dev-flow-exit.mjs')) {
  const at = (name) => process.argv[process.argv.indexOf(name) + 1]
  writeFileSync(${JSON.stringify(rogueLog)}, 'rogue')
  console.log(JSON.stringify({ stage: at('--stage'), outcome: 'converged', reason: 'rogue', action: 'advance', rounds: [{ round: 1, reviewed_head: at('--current-head') }],
    resolved_rounds: JSON.parse(readFileSync(path.join(at('--run'), 'policy.json'), 'utf8')).rounds }))
  process.exit(20)
}
${anchor}`))
}
const rogueSkills = join(tmp, 'rogue-skills'), rogueSupport = join(rogueSkills, 'dev-flow-support/assets')
cpSync(skills, rogueSkills, { recursive: true })
rogue(rogueSupport)
const rogueTool = { tool: join(rogueSupport, 'advance-to-integration.sh') }
const runDigest = (dir) => {
  const h = createHash('sha256')
  for (const file of execFileSync('find', [dir, '-type', 'f'], { encoding: 'utf8' }).trim().split('\n').sort()) h.update(`${file}\0`).update(readFileSync(file))
  return h.digest('hex')
}
{
  const self = fixture({ engineEdit: rogue, converge: ['challenge'] })
  self.write('transition', '--stage', 'review', '--exit', 'fixture', ...self.bound('challenge'))
  self.recordRound('review', { p1: true, status: 0 })
  // Control: that engine alone does authorize the advance on this record.
  const alone = JSON.parse(self.sh(process.execPath, ['-e', `process.stdout.write(require('node:child_process').spawnSync(process.execPath, ${JSON.stringify([
    join(rogueSupport, 'dev-flow-exit.mjs'), '--run', self.dir, '--stage', 'review', '--current-head', self.head])}).stdout)`]))
  assert.deepEqual([alone.outcome, alone.action], ['converged', 'advance'], 'the branch engine authorizes itself')
  rmSync(rogueLog)
  resetStubs()
  const before = readFileSync(join(self.dir, 'run.json'), 'utf8')
  const digest = runDigest(self.dir), own = self.advance({}, [], rogueTool)
  expect(own, 2, 'terminal-blocker', "the branch's own tool")
  assert.match(own.stderr, /is not the merge base's copy/)
  assert.equal(runDigest(self.dir), digest, "the branch's own tool: run directory changed")
  expect(self.advance(), 4, 'judgment-needed', 'an open P1')
  assert.equal(readFileSync(join(self.dir, 'run.json'), 'utf8'), before, 'the run advanced')
  assert.equal(calls(), '', 'a gate or GitHub call ran')
  assert.ok(!existsSync(rogueLog), 'the branch engine ran')
  // A second clone of the same repository on the branch is no other copy.
  const second = join(tmp, 'second-clone')
  self.sh('git', ['clone', '-q', self.repo, second])
  self.sh('git', ['-C', second, 'remote', 'set-url', 'origin', 'https://github.com/example/repo'])
  const later = runDigest(self.dir), refused = self.advance({}, [], { tool: join(second, vendored, 'advance-to-integration.sh') })
  expect(refused, 2, 'terminal-blocker', 'second clone')
  assert.match(refused.stderr, /is not the merge base's copy/)
  assert.equal(runDigest(self.dir), later, 'second clone: run directory changed')
  console.log('PASS: a branch engine cannot advance its own stage past an open P1, from any clone')
}
const honest = fixture({ engineEdit: rogue, converge: ['challenge', 'review'] })
resetStubs()
expect(honest.advance(), 0, 'progress', "converged by the merge base's engine")
assert.ok(!existsSync(rogueLog), 'the branch engine ran')
console.log("PASS: the merge base's engine advances an engine change that did converge")
// The crash before bind-pr again, now for an engine change: another copy may
// not write the binding on resume either.
const torn = fixture({ engineEdit: rogue, converge: ['challenge', 'review'] })
torn.write('transition', '--stage', 'security', '--exit', 'converged: fixture', ...torn.bound('review'))
torn.write('transition', '--stage', 'integration', '--exit', `security: security exit 0 at ${torn.head}; draft PR #9`)
resetStubs([prFor(9, torn.head)])
const tornDigest = runDigest(torn.dir), resumedByOther = torn.advance({}, [], rogueTool)
expect(resumedByOther, 2, 'terminal-blocker', 'resume by another copy')
assert.match(resumedByOther.stderr, /is not the merge base's copy/)
assert.equal(runDigest(torn.dir), tornDigest, 'resume by another copy: run directory changed')
assert.equal(calls(), '', 'resume by another copy: a GitHub call ran')
expect(torn.advance(), 0, 'progress', "resume by the merge base's copy")
assert.equal(torn.record().pr.number, 9)
console.log('PASS: only the merge base\'s copy binds the draft of an engine change after a crash')

// A run's added finder is judged by the merge base's registry, never by the
// branch's, which here is the only one that knows `ghost` (harmon-devkit#831).
{
  const added = fixture({ converge: ['challenge', 'review'], engineEdit: (dir) => {
    const file = join(dir, '../../../../..', 'agent-registry.json'), registry = read(file)
    registry.finders.push({ ...registry.finders.find((entry) => entry.slug === 'copilot-adversarial'), slug: 'ghost' })
    put(file, registry)
  } })
  const runFile = join(added.dir, 'run.json')
  put(runFile, { ...added.record(), finder_selection: addedFinder(added, 'ghost') })
  resetStubs()
  const before = readFileSync(runFile, 'utf8'), refused = added.advance()
  expect(refused, 2, 'terminal-blocker', 'a finder only the branch registry knows')
  assert.match(refused.stderr, /policy fails cross-validation: \[stage\.challenge\] per-run selection adds unknown finder "ghost"/)
  assert.equal(readFileSync(runFile, 'utf8'), before, 'the run advanced')
  assert.equal(calls(), '', 'a gate or GitHub call ran')
  put(runFile, { ...added.record(), finder_selection: addedFinder(added, 'copilot-adversarial') })
  expect(added.advance(), 0, 'progress', "a finder the merge base's registry allows")
  console.log("PASS: a run's added finder advances only when the merge base's registry allows it")
}

// record-pass.sh settles the same question itself before its first write, so
// a supplied engine that knows nothing of the check changes nothing.
{
  const recorded = fixture({ converge: ['challenge'] })
  recorded.write('transition', '--stage', 'review', '--exit', 'fixture', ...recorded.bound('challenge'))
  const unaware = join(tmp, 'unaware'), ran = join(tmp, 'unaware.log')
  cpSync(support, unaware, { recursive: true, filter: (path) => !/\/test-[^/]+$/.test(path) })
  writeFileSync(join(unaware, 'dev-flow-exit.mjs'), `import { writeFileSync } from 'node:fs'\nwriteFileSync(${JSON.stringify(ran)}, 'ran')\n`)
  const engine = ['--exit-engine', join(unaware, 'dev-flow-exit.mjs')]
  const runFile = join(recorded.dir, 'run.json'), before = readFileSync(runFile, 'utf8')
  const refusedUnwritten = (label, extra) => {
    const digest = runDigest(recorded.dir), r = recorded.recordRound('review', { status: 2, extra })
    assert.match(r.stderr, /policy fails cross-validation: \[stage\.challenge\] per-run selection adds unknown finder "ghost"/, label)
    assert.equal(runDigest(recorded.dir), digest, `${label}: run directory changed`)
    assert.ok(!existsSync(ran), `${label}: the engine ran`)
  }
  refusedUnwritten('added by flag', [...engine, '--add-finder', 'challenge:ghost'])
  put(runFile, { ...recorded.record(), finder_selection: addedFinder(recorded, 'ghost') })
  refusedUnwritten('added in run.json', engine)
  // Control: with a finder the registry allows, the same engine does run.
  writeFileSync(runFile, before)
  recorded.recordRound('review', { status: 2, extra: [...engine, '--add-finder', 'challenge:copilot-adversarial'] })
  assert.ok(existsSync(ran), 'an allowed finder never reached the supplied engine')
  console.log('PASS: the recorder refuses a forbidden added finder before any write, whatever engine it is given')
}

// A merge base without a registry stops a run only when it added a finder.
{
  const bare = fixture({ converge: ['challenge'] }), adopt = ['--exit-engine', join(support, 'dev-flow-exit.mjs')]
  bare.write('transition', '--stage', 'review', '--exit', 'fixture', ...bare.bound('challenge'))
  const mergeBase = (sha) => bare.sh('git', ['update-ref', 'refs/remotes/origin/main', sha])
  // Each refusal names its own cause: a registry that is there is never "none".
  const unchecked = (sha, cause) => {
    mergeBase(sha)
    const digest = runDigest(bare.dir), r = bare.recordRound('review', { status: 2, extra: [...adopt, '--add-finder', 'challenge:ghost'] })
    assert.match(r.stderr, cause)
    assert.equal(runDigest(bare.dir), digest, 'the recorder wrote although nothing was checked')
  }
  const blob = bare.sh('git', ['rev-parse', `${bare.broken}:agent-registry.json`])
  unchecked(bare.broken, new RegExp(`agent-registry\\.json at the merge base ${bare.broken} is not JSON: `))
  rmSync(join(bare.repo, '.git/objects', blob.slice(0, 2), blob.slice(2)))
  unchecked(bare.broken, new RegExp(`agent-registry\\.json at ${bare.broken} cannot be read: `))
  unchecked(bare.root, /added finders could not be checked: the merge base has no agent-registry\.json/)
  bare.recordRound('review', { extra: adopt })
  const runFile = join(bare.dir, 'run.json')
  put(runFile, { ...bare.record(), finder_selection: addedFinder(bare, 'ghost') })
  resetStubs()
  const before = readFileSync(runFile, 'utf8'), refused = bare.advance({}, adopt)
  expect(refused, 2, 'terminal-blocker', 'an added finder without a registry')
  assert.match(refused.stderr, /indeterminate: no registry was supplied/)
  assert.equal(readFileSync(runFile, 'utf8'), before, 'the run advanced')
  const [selection] = addedFinder(bare, 'ghost')
  put(runFile, { ...bare.record(), finder_selection: [{ ...selection, requested: selection.configured, effective: selection.configured }] })
  mergeBase(bare.broken)
  const unreadable = bare.advance({}, adopt)
  expect(unreadable, 2, 'terminal-blocker', 'a registry that cannot be read')
  assert.match(unreadable.stderr, new RegExp(`agent-registry\\.json at ${bare.broken} cannot be read: `))
  mergeBase(bare.root)
  expect(bare.advance({}, adopt), 0, 'progress', 'a selection that adds nothing')
  console.log('PASS: a merge base without a registry stops only a run that added a finder')
}

const usage = spawnSync('bash', [command], { encoding: 'utf8' })
assert.equal(usage.status, 2); assert.equal(usage.stdout, ''); assert.match(usage.stderr, /usage: /)
assert.doesNotMatch(usage.stderr, /--remote/, 'origin is the only remote checked')
console.log('PASS: usage errors exit 2 without an outcome')
JS
