#!/usr/bin/env bash
# test-inline-record.sh — behavioural test for the inline confidence-stage
# path's dev-flow-v2 run record (harmon-devkit#1183, the #973 decision).
#
# An interactive session with no orchestrator brief reserves a solo run with
# `run-record.mjs solo-init`, receipts each pass and adjudication through
# `run-record.mjs receipt|adjudicate`, materializes the exit engine's evidence
# with `run-record.mjs ledger`, advances with `transition`, publishes each
# round's evidence marker through review's `post-evidence.sh`, and ends the run
# with `promote` or `close` plus `lock release`. The consumers read that
# record unchanged: the exit engine, the readiness-input projection
# `/integrate`'s gate reads, and `/retro`'s retro-run-report.mjs, which must
# discover the trusted marker and render `## Run evidence`.
#
# Hermetic and offline: a scratch repository, the REAL writers, validator,
# monitor, exit engine, renderer, harvester and report, and a fake `gh` and
# `gitleaks` on PATH. The passes are what a challenger/reviewer role agent (or
# the session acting as that role) assembles from `task challenge` /
# `task review` output, so no model runs here.
# Run via `task test:inline-record`.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
command -v node >/dev/null 2>&1 || {
    echo "TEST FAIL: node is required" >&2
    exit 1
}
test_tmp="$(mktemp -d)"
trap 'chmod -R u+w "$test_tmp" 2>/dev/null || true; rm -rf "$test_tmp"' EXIT

source_root="$repo_root"
# Execute tools from a current, isolated Git root, independent of the outer branch.
tool_root="${test_tmp}/tool-root"
mkdir -p "$tool_root"
cp -R "$source_root/ai" "$tool_root/ai"
cp "$source_root/.devflow.toml" "$source_root/agent-registry.json" "$source_root/.gitleaks.toml" "$tool_root/"
git init -q -b main "$tool_root"
git -C "$tool_root" add ai .devflow.toml agent-registry.json .gitleaks.toml
git -C "$tool_root" -c user.name=test -c user.email=test@example.test commit -qm 'controlled executing tools'
git -C "$tool_root" update-ref refs/remotes/origin/main HEAD
git -C "$tool_root" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
repo_root="$tool_root"
node --input-type=module - "$repo_root" "$test_tmp" <<'JS'
import assert from 'node:assert/strict'
import { readFileSync, writeFileSync, mkdirSync, chmodSync, cpSync, existsSync, readdirSync, rmSync } from 'node:fs'
import { execFileSync, spawnSync } from 'node:child_process'
import { join } from 'node:path'
import { createHash } from 'node:crypto'
import { pathToFileURL } from 'node:url'

const [source, tmp] = process.argv.slice(2)
const support = join(source, 'ai/skills/universal/dev-flow-support/assets')
const runRecord = join(support, 'run-record.mjs')
const monitor = join(source, 'ai/skills/universal/orchestrate/assets/dev-flow-monitor.sh')
const read = (p) => JSON.parse(readFileSync(p, 'utf8'))
const put = (p, v) => writeFileSync(p, `${JSON.stringify(v, null, 2)}\n`)
const pass = (message) => console.log(`PASS: ${message}`)

const env = { ...process.env, GIT_CONFIG_GLOBAL: join(tmp, 'gitconfig'), GIT_CONFIG_NOSYSTEM: '1' }
delete env.GIT_CONFIG_COUNT
delete env.GIT_CONFIG_PARAMETERS
for (const key of Object.keys(env)) if (/^GIT_CONFIG_(KEY|VALUE)_/.test(key)) delete env[key]
const repo = join(tmp, 'repo')
const sh = (cmd, args, opts = {}) => execFileSync(cmd, args, { cwd: repo, env, encoding: 'utf8', ...opts }).trim()
const run = (cmd, args) => spawnSync(cmd, args, { cwd: repo, env, encoding: 'utf8' })
const commitAll = (message) => {
  sh('git', ['add', '.'])
  sh('git', ['commit', '-q', '-m', message])
  return sh('git', ['rev-parse', 'HEAD'])
}

// ---------------------------------------------------------------------------
// A scratch consumer: the real policy, registry and gitleaks config, a
// feature branch with one commit, and origin/HEAD pointing at main.
// ---------------------------------------------------------------------------
mkdirSync(repo)
sh('git', ['init', '-q', '-b', 'main', repo])
sh('git', ['config', 'user.name', 'Test'])
sh('git', ['config', 'user.email', 'test@example.invalid'])
sh('git', ['config', 'commit.gpgsign', 'false'])
const ACTOR = 12345
const registry = read(join(source, 'agent-registry.json'))
registry.trusted_orchestrator_actor_ids = [ACTOR]
put(join(repo, 'agent-registry.json'), registry)
cpSync(join(source, '.devflow.toml'), join(repo, '.devflow.toml'))
cpSync(join(source, '.gitleaks.toml'), join(repo, '.gitleaks.toml'))
const base = commitAll('chore: initial')
sh('git', ['remote', 'add', 'origin', 'https://github.com/example/repo'])
sh('git', ['update-ref', 'refs/remotes/origin/main', base])
sh('git', ['symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main'])
const BRANCH = '1-solo'
sh('git', ['switch', '-q', '-c', BRANCH])
writeFileSync(join(repo, 'change.txt'), 'the change under review\n')
const head = commitAll('feat: a change')
const policyFile = join(tmp, 'policy.json')
// Exit 3 is "resolved, but the gate slugs were not cross-checked": this
// scratch repository has no Taskfile, which the record does not depend on.
const resolved = spawnSync('node', [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', '.devflow.toml', '--registry', 'agent-registry.json', '--json'], { cwd: repo, env, encoding: 'utf8' })
assert.ok([0, 3].includes(resolved.status), resolved.stderr)
writeFileSync(policyFile, resolved.stdout)
const policy = read(policyFile)
const common = sh('git', ['rev-parse', '--path-format=absolute', '--git-common-dir'])
const state = join(common, 'dev-flow-v2')
const runsDir = join(state, 'runs')
const SESSION = 'solo-session'
const tokens = new Map()
const acquire = (runId, issue, session = SESSION) => {
  const slate = `solo-${runId}`
  const token = sh('node', [runRecord, 'lock', 'acquire', '--slate', slate, '--session', session, '--issues', String(issue)])
  assert.match(token, /^[0-9a-f]{64}$/)
  tokens.set(slate, token)
}
const releaseFixtureLock = (slate) => sh('node', [runRecord, 'lock', 'release', '--slate', slate, '--session', SESSION, ...ownerArgs(slate)])
const ownerArgs = (slate) => ['--owner-token', tokens.get(slate) ?? 'missing']
const PIN = 'implementer: fixture pin (operator)'
// harmon-devkit#1705: one monotonic fixture clock. Every timestamp this suite
// supplies, and the --at of every run-record mutation it makes, comes from it,
// so no stage transition can be stamped before its predecessor however the
// processes are scheduled. It follows the wall clock at whole-second precision
// (the writer still compares produced_at with its own clock) but never moves
// backwards.
let clockMs = 0
const tickMs = () => (clockMs = Math.max(clockMs, Math.floor(Date.now() / 1000) * 1000))
const now = () => new Date(tickMs()).toISOString().replace(/\.000Z$/, 'Z')

const soloArgs = ({ runId, issue, branch, session = SESSION, actor = ACTOR }) => ['solo-init', ...ownerArgs(`solo-${runId}`), '--session', session,
  '--run-id', runId, '--issue', String(issue), '--title', 'A change', '--url', `https://github.com/example/repo/issues/${issue}`,
  '--branch', branch, '--base', base, '--policy', policyFile, '--actor-id', String(actor),
  '--strategy-source', 'default_strategy', '--operator-pin', PIN, '--at', now()]
// Nothing a refused reservation could have created is left behind.
const nothingWritten = (runId) =>
  !existsSync(join(state, 'locks', `solo-${runId}.json`)) && !existsSync(join(state, 'slates', `solo-${runId}`)) &&
  !existsSync(join(runsDir, runId))

// ---------------------------------------------------------------------------
// 1. solo-init: every refusable precondition before the first write.
// ---------------------------------------------------------------------------
const RUN = 'run-1-solo'
const initArgs = soloArgs({ runId: RUN, issue: 1, branch: BRANCH })
let r = run('node', [runRecord, ...initArgs.map((a) => (a === RUN ? 'run-2-solo' : a))])
assert.equal(r.status, 2, r.stderr)
assert.match(r.stderr, /canonical run-1-<name>/)
r = run('node', [runRecord, ...initArgs.map((a) => (a === policyFile ? join(tmp, 'missing.json') : a))])
assert.equal(r.status, 1, r.stderr)
assert.match(r.stderr, /^refused: --policy not found/m)
r = run('node', [runRecord, ...soloArgs({ runId: RUN, issue: 1, branch: BRANCH, actor: 999 })])
assert.equal(r.status, 1, r.stderr)
assert.match(r.stderr, /actor 999 is not in agent-registry.json's trusted_orchestrator_actor_ids/)
sh('git', ['symbolic-ref', '--delete', 'refs/remotes/origin/HEAD'])
r = run('node', [runRecord, ...initArgs])
sh('git', ['symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main'])
assert.equal(r.status, 1, r.stderr)
assert.match(r.stderr, /refs\/remotes\/origin\/HEAD is unset/)
assert.equal(existsSync(state), false)
pass('solo-init refuses a non-canonical id, an unreadable policy, an untrusted actor or an unresolvable default branch before writing anything')

r = run('node', [runRecord, ...initArgs])
assert.equal(r.status, 1, r.stderr)
assert.match(r.stderr, /lock acquire/)
acquire(RUN, 1)
// initArgs was constructed before acquisition; refresh its token explicitly.
initArgs[2] = tokens.get(`solo-${RUN}`)
r = run('node', [runRecord, ...initArgs])
assert.equal(r.status, 0, r.stderr)
const identity = JSON.parse(r.stdout)
const record = identity.record_directory
const runJson = join(record, 'run.json')
assert.equal(identity.run_id, RUN)
assert.equal(identity.slate_id, `solo-${RUN}`)
assert.equal(identity.generation, 1)
assert.equal(identity.active_state_path, sh('bash', [join(source, 'ai/skills/universal/orchestrate/assets/dev-flow-monitor.sh'), 'active-path', '--branch', BRANCH, '--repo-root', repo]))
const pointer = read(identity.active_state_path)
assert.deepEqual([pointer.run_id, pointer.branch, pointer.generation], [RUN, BRANCH, 1])
assert.deepEqual(read(identity.policy_projection), { ...policy, rigor: { ...policy.rigor, source: 'default_rigor' } })
let runDoc = read(runJson)
assert.equal(runDoc.initiated_by, 'human')
assert.equal(runDoc.stage_transitions.length, 1)
assert.match(runDoc.stage_transitions[0].exit, /^resolved: rigor standard \(default_rigor\), strategy plan \(default_strategy\)/)
const planFile = join(state, 'slates', `solo-${RUN}`, 'plan.json')
sh('node', [join(support, 'validate-result-schemas.mjs'), 'run', runJson, '--receipts', runJson, '--no-adjudications'])
sh('node', [join(support, 'validate-result-schemas.mjs'), 'plan', planFile])
const plannedPolicy = read(planFile).revisions[0].plan.policy
assert.equal(plannedPolicy.strategy_source, 'default_strategy')
assert.deepEqual(plannedPolicy.operator_pins, [PIN])
assert.equal(read(join(state, 'locks', `solo-${RUN}.json`)).session, SESSION)
pass('solo-init uses the explicitly acquired tokenized lock and writes a schema-valid kickoff run.json, policy.json, single-lane plan and active pointer')

const before = readFileSync(runJson, 'utf8')
r = run('node', [runRecord, ...initArgs])
assert.equal(r.status, 0, r.stderr)
assert.equal(JSON.parse(r.stdout).generation, 1)
assert.equal(readFileSync(runJson, 'utf8'), before)
pass('solo-init re-arms idempotently: same generation, run.json untouched')

r = run('node', [runRecord, ...soloArgs({ runId: 'run-1-typo', issue: 1, branch: '1-sloo' })])
assert.equal(r.status, 1, r.stderr)
assert.match(r.stderr, /--branch 1-sloo names no local branch \(refs\/heads\/1-sloo\)/)
assert.ok(nothingWritten('run-1-typo'))
sh('git', ['branch', '1-elsewhere', base])
sh('git', ['branch', '5-rollback', base])
r = run('node', [runRecord, ...soloArgs({ runId: 'run-1-other', issue: 1, branch: BRANCH })])
assert.equal(r.status, 1)
assert.match(r.stderr, /already has live active run run-1-solo/)
assert.ok(nothingWritten('run-1-other'))
r = run('node', [runRecord, 'lock', 'acquire', '--slate', 'solo-run-1-elsewhere', '--session', 'another-session', '--issues', '1'])
assert.equal(r.status, 1)
assert.match(r.stderr, /issue\(s\) 1 are already locked by session solo-session/)
assert.ok(nothingWritten('run-1-elsewhere'))
pass('solo-init refuses a misspelled branch, a branch whose run is still live, and an issue another session holds, writing nothing')

if (process.getuid?.() !== 0) {
  // A failure after the writes began (here: activation, against an
  // unwritable pointer directory) undoes everything this call created.
  chmodSync(join(state, 'active'), 0o555)
  acquire('run-5-rollback', 5)
  r = run('node', [runRecord, ...soloArgs({ runId: 'run-5-rollback', issue: 5, branch: '5-rollback' })])
  chmodSync(join(state, 'active'), 0o755)
  assert.equal(r.status, 1, r.stderr)
  assert.match(r.stderr, /activation refused/)
  releaseFixtureLock('solo-run-5-rollback')
  assert.ok(nothingWritten('run-5-rollback'), readdirSync(state).join(','))
  pass('solo-init rolls back its own files on activation failure; the pre-acquired lock is explicitly released')
}

// ---------------------------------------------------------------------------
// 2. The inline stages, through the existing writer plus receipt/adjudicate.
// ---------------------------------------------------------------------------
const writer = (slateArgs) => (...args) => {
  const at = args.includes('--at') ? [] : ['--at', now()]
  const out = run('node', [runRecord, args[0], ...slateArgs, ...args.slice(1), ...at])
  assert.equal(out.status, 0, `${args.join(' ')}: ${out.stderr}`)
  return out.stdout
}
const refused = (slateArgs, args, pattern) => {
  const out = run('node', [runRecord, args[0], ...slateArgs, ...args.slice(1)])
  assert.equal(out.status, 1, `${args.join(' ')} was not refused: ${out.stdout}${out.stderr}`)
  assert.match(out.stderr, pattern)
}
const slateArgs = ['--slate', identity.slate_id, '--session', SESSION, ...ownerArgs(identity.slate_id), '--run-id', RUN]
const write = writer(slateArgs)
// The stage-advance binding (harmon-devkit#958): the open stage, the digest of
// the run.json the verdict was computed from, and the active generation.
const bound = (file, from, generation) => ['--from-stage', from,
  '--record-digest', `sha256:${createHash('sha256').update(readFileSync(file)).digest('hex')}`, '--generation', String(generation)]
write('transition', '--stage', 'claim')
write('transition', '--stage', 'implement', '--exit', 'claimed by this session')
write('transition', '--stage', 'verify', '--exit', `committed ${head}`)
write('transition', '--stage', 'challenge', '--exit', 'task verify VERIFY-EXIT=0')

const scratch = join(tmp, 'scratch')
mkdirSync(scratch)
const envelope = (role, stage, round, finder, findings, { runId = RUN, reviewed = head, ...overrides } = {}) => JSON.parse(JSON.stringify({
  schema: 2,
  role,
  status: 'completed',
  head: reviewed,
  produced_at: now(),
  producer: { harness: 'claude-code', model: 'claude-opus-5-5', tier: 'frontier' },
  run: { run_id: runId, initiated_by: 'human' },
  payload: {
    stage,
    round,
    reviewed_head: reviewed,
    finder,
    slot: finder,
    findings,
    counts: ['P0', 'P1', 'P2', 'P3'].reduce((c, p) => ({ ...c, [p]: findings.filter((f) => f.priority === p).length }), {}),
    attack_scenarios: role === 'challenger' ? [{ id: 'as-1', description: 'tried to break the change', outcome: 'held', finding_id: null }] : undefined,
  },
  ...overrides,
}))
const passFile = (name, value) => {
  const file = join(scratch, `${name}.json`)
  put(file, value)
  return file
}
const challengeFinder = policy.stages.challenge.finders[0]
const reviewFinder = policy.stages.review.finders[0]
// What a finder without a shell hands over (harmon-devkit#787): one complete
// envelope as plain text, unvalidated, with the time its dispatch supplied.
// The caller writes that text to a file unchanged.
const dispatchedAt = now()
const returned = JSON.stringify(envelope('challenger', 'challenge', 1, challengeFinder, [], { produced_at: dispatchedAt }))
const textFile = (name, text) => {
  const file = join(scratch, `${name}.json`)
  writeFileSync(file, text)
  return file
}
const challengePass = textFile('challenge-r1', returned)
const contents = (dir) => readdirSync(dir, { recursive: true, withFileTypes: true }).filter((e) => e.isFile())
  .map((e) => join(e.parentPath ?? e.path, e.name)).sort().map((file) => [file, readFileSync(file, 'base64')])
const untouched = contents(record)

// The receipt invariant: a completed pass for a configured slot of the
// active stage's next unadjudicated round, of the branch head, produced
// within the stage's span. Each refusal publishes nothing.
const inadmissible = [
  ['wrong stage', envelope('reviewer', 'review', 1, reviewFinder, []), /the run's active stage is challenge/],
  ['reviewer in a challenge slot', envelope('reviewer', 'challenge', 1, challengeFinder, []), /stage challenge is filled only by a challenger envelope, not reviewer/],
  ['tier below the role', envelope('challenger', 'challenge', 1, challengeFinder, [], { producer: { harness: 'claude-code', model: 'claude-opus-5-5', tier: 'economy' } }),
    new RegExp(`producer tier "economy" is below the run's resolved challenger tier ${policy.roles.challenger.tier}`)],
  ['blocked', envelope('challenger', 'challenge', 1, challengeFinder, [], { status: 'blocked' }), /status is "blocked"/],
  ['unconfigured slot', envelope('challenger', 'challenge', 1, 'not-a-finder', []), /slot not-a-finder is not a configured challenge finder/],
  // Receipted, each of these would block its slot for good: the exit engine
  // never counts it and the slot's own pass is then refused (harmon-devkit#787).
  ...[
    ['wrong finder', { finder: 'nobody' }],
    ['wrong finder for another slot', { finder: 'nobody', substitutes_for: reviewFinder }],
    ['own finder as a substitute', { substitutes_for: challengeFinder }],
  ].map(([name, fields]) => {
    const value = envelope('challenger', 'challenge', 1, challengeFinder, [])
    Object.assign(value.payload, fields)
    return [name, value, new RegExp(`finder ${value.payload.finder}.* does not fill slot ${challengeFinder}`)]
  }),
  ['unsafe slot', envelope('challenger', 'challenge', 1, '../escape', []), /do not form a safe file name/],
  ['skipped round', envelope('challenger', 'challenge', 2, challengeFinder, []), /next unadjudicated challenge round is 1/],
  ['foreign head', envelope('challenger', 'challenge', 1, challengeFinder, [], { reviewed: base }), /reviewed [0-9a-f]{40}, not 1-solo's head/],
  ['future', envelope('challenger', 'challenge', 1, challengeFinder, [], { produced_at: '2999-01-01T00:00:00Z' }), /outside the stage's span/],
  ['stale', envelope('challenger', 'challenge', 1, challengeFinder, [], { produced_at: '2026-01-01T00:00:00Z' }), /outside the stage's span/],
]
for (const [name, value, pattern] of inadmissible) {
  refused(slateArgs, ['receipt', '--pass', passFile(`bad-${name.replace(/ /g, '-')}`, value)], new RegExp(`is not admissible: .*${pattern.source}`))
}
refused(slateArgs, ['receipt', '--pass', passFile('foreign-run', envelope('challenger', 'challenge', 1, challengeFinder, [], { runId: 'run-9-other' }))], /failed receipt validation/)
for (const [name, text, pattern] of [
  ['malformed', returned.slice(0, -1), /pass is not valid JSON/],
  ['prose around the JSON', `Here is my result:\n${returned}\n`, /pass is not valid JSON/],
  ['payload only', JSON.stringify(JSON.parse(returned).payload), /do not form a safe file name/],
]) {
  refused(slateArgs, ['receipt', '--pass', textFile(`bad-${name.replace(/ /g, '-')}`, text)], pattern)
}
assert.deepEqual(contents(record), untouched, 'a refused pass changed the run directory')
assert.equal(existsSync(join(record, 'passes')), false)
assert.equal(existsSync(join(record, 'escape.json')), false)
assert.deepEqual(read(runJson).receipts.filter((x) => x.kind === 'pass'), [])
pass('receipt refuses a pass for another stage or role, below the resolved role tier, a blocked one, an unconfigured or unsafe slot, a finder that does not fill its slot, a skipped round, a foreign head, a future or stale one, another run, malformed or prose-wrapped JSON, or a bare payload, leaving the run directory byte-identical')

// The bottom rung has two spellings, `micro` and its deprecated alias `local`
// (harmon-devkit#2518). A producer reporting the spelling the run's ladder
// does not declare is on the bottom rung, never below it: with the role
// resolved to that rung, the only refusal left is the skipped round.
{
  const policyJson = join(record, 'policy.json')
  const original = readFileSync(policyJson, 'utf8')
  const lowered = JSON.parse(original)
  const bottom = lowered.tier_order[0]
  const otherSpelling = bottom === 'micro' ? 'local' : 'micro'
  lowered.roles.challenger.tier = bottom
  put(policyJson, lowered)
  try {
    for (const tier of [bottom, otherSpelling]) {
      refused(slateArgs, ['receipt', '--pass', passFile(`bottom-${tier}`, envelope('challenger', 'challenge', 2, challengeFinder, [], { producer: { harness: 'claude-code', model: 'claude-opus-5-5', tier } }))],
        /is not admissible: the next unadjudicated challenge round is 1/)
    }
  } finally {
    writeFileSync(policyJson, original)
  }
  assert.equal(existsSync(join(record, 'passes')), false)
  pass('receipt ranks a producer on the bottom rung in either spelling, micro or its deprecated alias local')
}

assert.match(write('receipt', '--pass', challengePass), /recorded pass receipt challenge-r1-/)
assert.equal(readFileSync(join(record, 'passes', `challenge-r1-${challengeFinder}.json`), 'utf8'), returned)
assert.match(write('receipt', '--pass', challengePass), /no change/)
refused(slateArgs, ['receipt', '--pass', passFile('altered', envelope('challenger', 'challenge', 1, challengeFinder, [], { producer: { harness: 'codex-cli', model: 'other', tier: 'frontier' } }))], /immutable/)
assert.deepEqual(read(runJson).receipts.filter((x) => x.kind === 'pass'), [{ kind: 'pass', file: `challenge-r1-${challengeFinder}`, digest: `sha256:${createHash('sha256').update(returned).digest('hex')}` }])
pass('receipt accepts the plain text of a finder without a shell unchanged, publishes it no-clobber and appends exactly one receipt; a re-receipt is a no-op, a changed one refused')

const adjudication = (stage, round, entries, { runId = RUN, reviewed = head } = {}) => ({ schema: 2, run_id: runId, stage, round, reviewed_head: reviewed, adjudications: entries })
const adjFile = (name, value) => {
  const file = join(scratch, `${name}.adj.json`)
  put(file, value)
  return file
}
refused(slateArgs, ['adjudicate', '--file', adjFile('challenge-r2-early', adjudication('challenge', 2, []))], /no receipted pass/)

// The confidence-stage exit, exactly as /review computes it: the change
// ledger and head map materialized by the writer, a verification-only call
// before adjudication, the final call after it, persisted as verdict.json.
const exitEngine = join(support, 'dev-flow-exit.sh')
// Every call takes its rigor from the reservation's recorded resolution.
const exitFor = (slate, rec, stage, current, verificationOnly, policyToml = join(repo, '.devflow.toml')) => {
  writer(slate)('ledger', '--stage', stage)
  const out = run('bash', [exitEngine, '--run', rec, '--stage', stage, '--policy', policyToml,
    '--rigor', read(join(rec, 'policy.json')).rigor.level, '--current-head', current,
    '--history', join(rec, `history.${stage}.json`), '--heads', join(rec, 'heads.json'), '--repo-root', repo, '--json',
    '--registry', join(repo, 'agent-registry.json'),
    ...(verificationOnly ? ['--verification-only'] : [])])
  const json = out.stdout ? JSON.parse(out.stdout) : null
  if (json !== null) put(join(rec, verificationOnly ? 'verification.json' : 'verdict.json'), json)
  return { status: out.status, json, stderr: out.stderr }
}
const adjudicateRound = (slate, rec, stage, round, current, doc, policyToml) => {
  const verification = exitFor(slate, rec, stage, current, true, policyToml)
  assert.equal(verification.json?.action, 'adjudicate', JSON.stringify(verification.json) + verification.stderr)
  writer(slate)('adjudicate', '--file', adjFile(`${rec.split('/').at(-1)}-${stage}-r${round}`, doc))
  const verdict = exitFor(slate, rec, stage, current, false, policyToml)
  put(join(rec, `verdict-${stage}-r${round}.json`), verdict.json)
  return { verification: verification.json, ...verdict }
}
let v = adjudicateRound(slateArgs, record, 'challenge', 1, head, adjudication('challenge', 1, []))
assert.equal(v.status, 20, JSON.stringify(v.json) + v.stderr)
assert.equal(v.json.outcome, 'converged')
assert.deepEqual(read(join(record, 'verdict.json')), v.json)
assert.deepEqual(read(join(record, 'history.challenge.json')), [])
assert.equal(existsSync(join(record, 'history.json')), false)
const challengeLedger = readFileSync(join(record, 'history.challenge.json'), 'utf8')
assert.equal(read(join(record, 'heads.json'))[head].parent, base)
assert.match(write('adjudicate', '--file', adjFile(`${RUN}-challenge-r1`, adjudication('challenge', 1, []))), /no change/)
refused(slateArgs, ['receipt', '--pass', passFile('challenge-r1-again', envelope('challenger', 'challenge', 1, challengeFinder, [], { producer: { harness: 'codex-cli', model: 'again', tier: 'frontier' } }))], /immutable/)
pass('adjudicate publishes once; ledger + verification-only + final exit converge the inline challenge stage (empty round) and persist verdict.json')

// A separate solo run proves both sides of the cap-authorization contract.
// Its policy is resolved with cap 1 before reservation; the writer never edits it.
const authToml = join(tmp, 'cap-one.toml')
writeFileSync(authToml, readFileSync(join(repo, '.devflow.toml'), 'utf8')
  .replace(/(\[rounds\.standard\][^[]*?\nchallenge\s*=\s*)[0-9]+/, (_, prefix) => `${prefix}1`))
const authProjection = join(tmp, 'cap-one.json')
const authResolved = spawnSync('node', [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', authToml,
  '--registry', 'agent-registry.json', '--json'], { cwd: repo, env, encoding: 'utf8' })
assert.ok([0, 3].includes(authResolved.status), authResolved.stderr)
writeFileSync(authProjection, authResolved.stdout)
assert.equal(read(authProjection).rounds.challenge, 1)
sh('git', ['switch', '-q', '-c', '12-cap-auth', base])
writeFileSync(join(repo, 'authorized.txt'), 'authorized test\n')
const authHead = commitAll('feat: authorization fixture')
acquire('run-12-cap-auth', 12)
const authInit = run('node', [runRecord, ...soloArgs({ runId: 'run-12-cap-auth', issue: 12, branch: '12-cap-auth' })
  .map((arg) => arg === policyFile ? authProjection : arg)])
assert.equal(authInit.status, 0, authInit.stderr)
const authIdentity = JSON.parse(authInit.stdout)
const authSlate = ['--slate', authIdentity.slate_id, '--session', SESSION, ...ownerArgs(authIdentity.slate_id), '--run-id', 'run-12-cap-auth']
const authWrite = writer(authSlate)
authWrite('transition', '--stage', 'claim')
authWrite('transition', '--stage', 'implement', '--exit', 'claimed')
authWrite('transition', '--stage', 'verify', '--exit', `committed ${authHead}`)
authWrite('transition', '--stage', 'challenge', '--exit', 'verified')
for (const round of [1, 2]) {
  authWrite('receipt', '--pass', passFile(`authorized-r${round}`, envelope('challenger', 'challenge', round, challengeFinder, [],
    { runId: 'run-12-cap-auth', reviewed: authHead })))
  authWrite('adjudicate', '--file', adjFile(`authorized-r${round}`, adjudication('challenge', round, [],
    { runId: 'run-12-cap-auth', reviewed: authHead })))
}
const unauthorized = exitFor(authSlate, authIdentity.record_directory, 'challenge', authHead, false, authToml)
assert.equal(unauthorized.json.outcome, 'indeterminate')
assert.match(unauthorized.json.reason, /exceeds.*cap/)
const retainedPolicy = readFileSync(join(authIdentity.record_directory, 'policy.json'), 'utf8')
authWrite('authorize-cap', '--stage', 'challenge', '--round', '2', '--actor', 'maintainer',
  '--instruction', 'I authorize challenge round 2 after it ran.', '--at', now())
const authorized = exitFor(authSlate, authIdentity.record_directory, 'challenge', authHead, false, authToml)
assert.equal(authorized.status, 25, JSON.stringify(authorized.json) + authorized.stderr)
assert.equal(authorized.json.outcome, 'capped')
assert.equal(authorized.json.reason, 'clean')
assert.equal(authorized.json.action, 'advance')
assert.equal(authorized.json.authorized_ceiling, 2)
assert.equal(readFileSync(join(authIdentity.record_directory, 'policy.json'), 'utf8'), retainedPolicy)
pass('solo over-cap evidence is refused until authorize-cap records a maintainer instruction, including after the round; the resolved cap is unchanged')
sh('git', ['switch', '-q', BRANCH])

// harmon-devkit#1008 challenge round 4: one round boundary for every
// consumer. Adjudicated challenge r1, then r2 exhausted its only finder (no
// pass, a recorded slot failure). An authorized stop, then an explicit reopen
// with cap to spare: the engine dispatches round 3, and the writer must admit
// exactly round 3 through a real receipt and adjudication. A stale round-2
// pass can never satisfy the new epoch, and nothing is skipped.
{
  sh('git', ['switch', '-q', '-c', '13-reopen', base])
  writeFileSync(join(repo, 'reopen.txt'), 'reopen test\n')
  const rHead = commitAll('feat: reopen fixture')
  acquire('run-13-reopen', 13)
  const rInit = run('node', [runRecord, ...soloArgs({ runId: 'run-13-reopen', issue: 13, branch: '13-reopen' })])
  assert.equal(rInit.status, 0, rInit.stderr)
  const rId = JSON.parse(rInit.stdout)
  const rDir = rId.record_directory
  const rRun = join(rDir, 'run.json')
  const rSlate = ['--slate', rId.slate_id, '--session', SESSION, ...ownerArgs(rId.slate_id), '--run-id', 'run-13-reopen']
  const rWrite = writer(rSlate)
  const rOpts = { runId: 'run-13-reopen', reviewed: rHead }
  const rFinding = { id: `challenge-r1-${challengeFinder}-1`, path: 'reopen.txt', line: 1, class: 'hardening', provenance: 'original',
    fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'reopen.txt has no test' }
  rWrite('transition', '--stage', 'claim')
  rWrite('transition', '--stage', 'implement', '--exit', 'claimed')
  rWrite('transition', '--stage', 'verify', '--exit', `committed ${rHead}`)
  rWrite('transition', '--stage', 'challenge', '--exit', 'verified')
  rWrite('receipt', '--pass', passFile('reopen-r1', envelope('challenger', 'challenge', 1, challengeFinder, [rFinding], rOpts)))
  let rv = adjudicateRound(rSlate, rDir, 'challenge', 1, rHead, adjudication('challenge', 1, [{
    finding_id: rFinding.id, reviewer_priority: 'P2', adjudicated_priority: 'P2', disposition: 'defer',
    reason: 'worth a test, not merge-blocking', evidence: 'reopen.txt:1 is a fixture', override: null }], rOpts))
  assert.equal(rv.json.next_round, 2, JSON.stringify(rv.json))
  // Round 2 exhausted its finder: no pass, one recorded slot failure.
  put(rRun, { ...read(rRun), slot_failures: [{ stage: 'challenge', round: 2, slot: challengeFinder, reason: 'finder_unavailable', head: rHead }] })
  const exhaustedVerdict = exitFor(rSlate, rDir, 'challenge', rHead, false)
  assert.deepEqual([exhaustedVerdict.json.outcome, exhaustedVerdict.json.reason], ['capped', 'finder_unavailable'])
  // Within the epoch the exhausted round is terminal: no round 2 retry, no round 3.
  for (const round of [2, 3]) {
    refused(rSlate, ['receipt', '--pass', passFile(`reopen-early-r${round}`, envelope('challenger', 'challenge', round, challengeFinder, [], rOpts))],
      /challenge round 2 exhausted a finder; no later challenge round is admitted until a directive reopens challenge/)
  }
  rWrite('directive', '--kind', 'stop-stage', '--to-stage', 'review', '--actor', 'maintainer', '--source', 'operator session',
    '--instruction', 'The finder is down; stop challenge and go to review.', '--head', rHead)
  rWrite('transition', '--stage', 'review', '--exit', 'ended by directive #0', ...bound(rRun, 'challenge', rId.generation))
  rWrite('directive', '--kind', 'move-to-stage', '--to-stage', 'challenge', '--actor', 'maintainer', '--source', 'operator session',
    '--instruction', 'The finder is back; run challenge again first.', '--head', rHead)
  rWrite('transition', '--stage', 'implement', '--exit', 'redirected by directive #1')
  rWrite('transition', '--stage', 'verify', '--exit', `committed ${rHead}`)
  rWrite('transition', '--stage', 'challenge', '--exit', 'green')
  assert.deepEqual(read(rRun).stage_transitions.at(-1).epoch, { number: 2, round: 1, invocations: 2 })
  const dispatch = exitFor(rSlate, rDir, 'challenge', rHead, false)
  assert.deepEqual([dispatch.json.outcome, dispatch.json.action, dispatch.json.next_round], ['continue', 'dispatch', 3], JSON.stringify(dispatch.json))
  // A stale round-2 pass never satisfies the new epoch; the dispatched round 3 is admitted.
  refused(rSlate, ['receipt', '--pass', passFile('reopen-stale-r2', envelope('challenger', 'challenge', 2, challengeFinder, [], rOpts))],
    /the next unadjudicated challenge round is 3/)
  rWrite('receipt', '--pass', passFile('reopen-r3', envelope('challenger', 'challenge', 3, challengeFinder, [], rOpts)))
  rv = adjudicateRound(rSlate, rDir, 'challenge', 3, rHead, adjudication('challenge', 3, [], rOpts))
  assert.equal(rv.verification.action, 'adjudicate')
  // Round 3 is the run-wide cap (standard rigor): the clean capped final round
  // advances, and rounds_counted stays cumulative across both epochs.
  assert.deepEqual([rv.status, rv.json.outcome, rv.json.reason, rv.json.action, rv.json.rounds_counted], [25, 'capped', 'clean', 'advance', 2], JSON.stringify(rv.json))
  assert.deepEqual(rv.json.epoch, { number: 2, first_round: 3 })
  // The fresh epoch's verdict is the advance authority.
  rWrite('transition', '--stage', 'review', '--exit', 'capped: clean, round 3', ...bound(rRun, 'challenge', rId.generation))
  sh('node', [join(support, 'validate-result-schemas.mjs'), 'run', rRun, '--receipts', rRun,
    ...['challenge-r1', 'challenge-r3'].flatMap((name) => ['--adjudication', join(rDir, 'adjudications', `${name}.json`)])])
  pass('after an exhausted round, an authorized stop and an explicit reopen, the writer admits exactly the dispatched round 3 through receipt and adjudication; a stale round-2 pass is refused and the fresh epoch advances')
  sh('git', ['switch', '-q', BRANCH])
}

// ---------------------------------------------------------------------------
// 3. Evidence: each adjudicated round is published through review's own
//    post-evidence.sh against a fake GitHub, and registered in run.json.
// ---------------------------------------------------------------------------
const bin = join(tmp, 'bin')
mkdirSync(bin)
const db = join(tmp, 'github.json')
env.INLINE_GH_DB = db
env.PATH = `${bin}:${env.PATH}`
const ISSUE = 1
const PR = 2
const SKIP_ISSUE = 6
const SKIP_PR = 7
const prFixture = (number, issue) => ({ number, url: `https://github.com/example/repo/pull/${number}`, title: 'feat: a change',
  state: 'OPEN', isDraft: true, body: `Closes #${issue}\n`, closingIssuesReferences: [{ number: issue }] })
put(db, {
  login: 'solo-writer',
  actor: ACTOR,
  next_id: 100,
  comments: {},
  prs: { [PR]: prFixture(PR, ISSUE), [SKIP_PR]: prFixture(SKIP_PR, SKIP_ISSUE) },
  registry: Buffer.from(JSON.stringify(registry)).toString('base64'),
  base,
})
writeFileSync(join(bin, 'gh'), `#!/usr/bin/env node
const fs = require('node:fs')
const p = process.env.INLINE_GH_DB
const d = JSON.parse(fs.readFileSync(p, 'utf8'))
const a = process.argv.slice(2)
const out = (v) => { process.stdout.write(JSON.stringify(v) + '\\n'); process.exit(0) }
const slurp = a.includes('--slurp')
const page = (v) => out(slurp ? [v] : v)
if (a[0] === 'repo' && a[1] === 'view') { process.stdout.write('https://github.com/example/repo\\n'); process.exit(0) }
if (a[0] === 'pr' && a[1] === 'view') {
  if (!d.prs[a[2]]) { process.stderr.write('HTTP 404\\n'); process.exit(1) }
  out(d.prs[a[2]])
}
if (a[0] !== 'api') { process.stderr.write('fake gh: unsupported ' + a.join(' ') + '\\n'); process.exit(1) }
if (a[1] === 'user') out({ id: d.actor, login: d.login })
const endpoint = a.find((x) => x.startsWith('repos/')) || ''
const path = endpoint.split('?')[0]
let m
if ((m = /^repos\\/example\\/repo\\/issues\\/([0-9]+)\\/comments$/.exec(path))) {
  const n = m[1]
  if (a.includes('-F')) {
    const body = fs.readFileSync(a[a.indexOf('-F') + 1].slice('body=@'.length), 'utf8')
    const comment = { id: d.next_id++, user: { id: d.actor, login: d.login }, body, created_at: new Date().toISOString(), updated_at: new Date().toISOString() }
    ;(d.comments[n] = d.comments[n] || []).push(comment)
    fs.writeFileSync(p, JSON.stringify(d))
    out(comment)
  }
  const pageNo = Number(new URLSearchParams(endpoint.split('?')[1] || '').get('page') || '1')
  page(pageNo === 1 ? (d.comments[n] || []) : [])
}
if ((m = /^repos\\/example\\/repo\\/issues\\/([0-9]+)$/.exec(path))) {
  out(d.prs[m[1]] ? { number: Number(m[1]), pull_request: {} } : { number: Number(m[1]) })
}
if (path === 'repos/example/repo') out({ default_branch: 'main' })
if (path === 'repos/example/repo/commits' && endpoint.includes('path=agent-registry.json')) page([{ sha: d.base }])
// The registry revision landed on main through a merged PR before the run,
// so the trust history governs every evidence comment the run writes.
if (/^repos\\/example\\/repo\\/commits\\/[0-9a-f]+\\/pulls$/.test(path)) page([{ number: 1000, merged_at: '2026-01-01T00:00:00Z', base: { ref: 'main', repo: { full_name: 'example/repo' } } }])
if (path === 'repos/example/repo/contents/agent-registry.json') out({ type: 'file', encoding: 'base64', sha: 'a'.repeat(40), content: d.registry })
page([])
`)
chmodSync(join(bin, 'gh'), 0o755)
// post-evidence.sh scans with `gitleaks stdin`; the renderer with `detect
// --report-format json`, which answers an empty finding list.
writeFileSync(join(bin, 'gitleaks'), '#!/usr/bin/env bash\ncat >/dev/null\n[ "$1" != detect ] || echo "[]"\nexit 0\n')
chmodSync(join(bin, 'gitleaks'), 0o755)

const render = join(support, 'render-dev-flow.sh')
const postEvidence = join(source, 'ai/skills/universal/review/assets/post-evidence.sh')
const publishFor = ({ ident, branch, issue }) => (stage, round, role, finder) => {
  const rec = ident.record_directory
  const pass = read(join(rec, 'passes', `${stage}-r${round}-${finder}.json`))
  const verdictFile = join(rec, `verdict-${stage}-r${round}.json`)
  const table = sh('bash', [render, 'round-table', '--record', rec, '--stage', stage, '--round', String(round), '--verdict', verdictFile])
  const projection = {
    run_id: ident.run_id, stage, round, reviewed_head: pass.head,
    passes: [pass],
    adjudication: read(join(rec, 'adjudications', `${stage}-r${round}.json`)).adjudications,
    exit: read(verdictFile),
  }
  const bodyFile = join(scratch, `${ident.run_id}-${stage}-r${round}.md`)
  const markerFile = join(scratch, `${ident.run_id}-${stage}-r${round}.marker.json`)
  writeFileSync(bodyFile, `**Dev flow v2 — ${stage} round ${round}** · run \`${ident.run_id}\` (solo, inline path)\n\n${table}\n\n\`\`\`json\n${JSON.stringify(projection, null, 2)}\n\`\`\`\n`)
  put(markerFile, { run_id: ident.run_id, stage, round, sequence: 1, destination: 'issue' })
  const out = run('bash', [postEvidence, '--repo', 'example/repo', '--repo-root', repo, '--run', join(rec, 'run.json'), '--branch', branch,
    '--generation', String(ident.generation), '--active-state', ident.active_state_path, '--head', pass.head,
    '--actor-id', String(ACTOR), '--role', role, '--finder', finder, '--issue', String(issue),
    '--marker-file', markerFile, '--body-file', bodyFile, '--scratch-dir', scratch])
  assert.equal(out.status, 0, out.stderr)
  return out.stdout.trim()
}
const publish = publishFor({ ident: identity, branch: BRANCH, issue: ISSUE })
const challengeComment = publish('challenge', 1, 'challenger', challengeFinder)
runDoc = read(runJson)
assert.equal(runDoc.evidence_comments.length, 1)
assert.equal(runDoc.evidence_comments[0].id, challengeComment)
assert.ok(read(db).comments[ISSUE][0].body.startsWith(`<!-- dev-flow-v2-evidence: {"run_id":"${RUN}","stage":"challenge","round":1,`))
pass('the inline challenge round is published through post-evidence.sh and registered in run.json')

// Advance exactly as /review's stage-advance write does, then run review.
write('transition', '--stage', 'review', '--exit', 'converged: empty_round after challenge round 1/' + policy.rounds.challenge,
  ...bound(runJson, 'challenge', identity.generation))
refused(slateArgs, ['adjudicate', '--file', adjFile('challenge-r2-late', adjudication('challenge', 2, []))],
  /adjudication is for stage challenge, but the run's active stage is review/)
assert.equal(existsSync(join(record, 'adjudications', 'challenge-r2.json')), false)
pass('adjudicate refuses a round of a stage the run has left')
const reviewFinding = {
  id: `review-r1-${reviewFinder}-1`, path: 'change.txt', line: 1, class: 'hardening', provenance: 'original',
  fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'the change has no test',
}
write('receipt', '--pass', passFile('review-r1', envelope('reviewer', 'review', 1, reviewFinder, [reviewFinding])))
refused(slateArgs, ['adjudicate', '--file', adjFile('review-r1-bad', adjudication('review', 1, []))], /failed receipt validation/)
assert.equal(existsSync(join(record, 'adjudications', 'review-r1.json')), false)
pass('adjudicate refuses a document that leaves a receipted finding unadjudicated, publishing nothing')
v = adjudicateRound(slateArgs, record, 'review', 1, head, adjudication('review', 1, [{
  finding_id: reviewFinding.id, reviewer_priority: 'P2', adjudicated_priority: 'P2', disposition: 'defer',
  reason: 'worth a test, not merge-blocking', evidence: 'change.txt:1 is a fixture', override: null,
}]))
assert.equal(v.json.outcome, 'continue', JSON.stringify(v.json))
const verified = v.verification.rounds.find((round) => round.round === 1).findings[0]
assert.deepEqual([verified.provenance_status, verified.fingerprint_status], ['verified', 'verified'])
publish('review', 1, 'reviewer', reviewFinder)
write('receipt', '--pass', passFile('review-r2', envelope('reviewer', 'review', 2, reviewFinder, [])))
v = adjudicateRound(slateArgs, record, 'review', 2, head, adjudication('review', 2, []))
// Capture the binding of the record the converging verdict was computed from.
const reviewVerdictBinding = bound(runJson, 'review', identity.generation)
assert.equal(v.status, 20, JSON.stringify(v.json))
publish('review', 2, 'reviewer', reviewFinder)
assert.equal(read(runJson).evidence_comments.length, 3)
assert.equal(readFileSync(join(record, 'history.challenge.json'), 'utf8'), challengeLedger)
assert.deepEqual(read(join(record, 'history.review.json')), [])
assert.equal(existsSync(join(record, 'history.json')), false)
pass('review continues on a P2-only round (its provenance and fingerprint verified against the ledger) and converges on the empty round 2; every round carries its marker; the review ledger is its own history.review.json and leaves history.challenge.json untouched')

write('intervention', '--kind', 'asked', '--note', 'maintainer confirmed deferring the P2 to integration')
// The evidence registration and intervention moved run.json after the verdict
// was computed, so an advance bound to that read is stale (harmon-devkit#958):
// it refuses without writing. As the recipe prescribes, re-read the record,
// recompute the exit, and advance from that verdict and its digest.
const beforeStaleAdvance = readFileSync(runJson)
refused(slateArgs, ['transition', '--stage', 'security', '--exit', 'converged: empty_round after review round 2/' + policy.rounds.review,
  '--at', now(), ...reviewVerdictBinding], /changed since the advance was computed/)
assert.deepEqual(readFileSync(runJson), beforeStaleAdvance, 'a stale bound advance rewrote run.json')
const recomputedBinding = bound(runJson, 'review', identity.generation)
const recomputed = exitFor(slateArgs, record, 'review', head, false)
assert.equal(recomputed.json?.action, 'advance', JSON.stringify(recomputed.json) + recomputed.stderr)
assert.notDeepEqual(recomputedBinding, reviewVerdictBinding, 'the re-read record must carry a new digest')
write('transition', '--stage', 'security', '--exit', `${recomputed.json.outcome}: ${recomputed.json.reason} after review round 2/${policy.rounds.review}`,
  ...recomputedBinding)
write('transition', '--stage', 'integration', '--exit', 'task security SECURITY-EXIT=0; draft PR opened')
write('bind-pr', '--number', String(PR), '--url', `https://github.com/example/repo/pull/${PR}`)
sh('node', [join(support, 'validate-result-schemas.mjs'), 'run', runJson, '--receipts', runJson,
  ...readdirSync(join(record, 'adjudications')).flatMap((f) => ['--adjudication', join(record, 'adjudications', f)])])
pass('the solo record reaches integration bound to its PR and validates strictly with every adjudication')

// ---------------------------------------------------------------------------
// 4. Consumers read the record unchanged.
// ---------------------------------------------------------------------------
const readiness = JSON.parse(sh('bash', [render, 'readiness-input', '--record', record, '--head', head], { stdio: ['ignore', 'pipe', 'ignore'] }))
assert.equal(readiness.head, head)
assert.deepEqual(readiness.deferred_findings.unsettled.map((f) => f.finding_id), [reviewFinding.id])
pass("the readiness gate's readiness-input projection reads the solo record: the deferred P2 is open until settled")

// /implement publishes the policy disclosure into the draft PR body
// (render-dev-flow.sh publish); the report reads its caps from there.
const disclosure = sh('bash', [render, 'policy-disclosure', '--record', record], { stdio: ['ignore', 'pipe', 'ignore'] })
const github = read(db)
github.prs[PR].body = `Closes #${ISSUE}\n\n<!-- dev-flow:begin:policy-disclosure -->\n${disclosure}\n<!-- dev-flow:end:policy-disclosure -->\n`
put(db, github)
const retro = (pr, trusted) => run('node', [join(source, 'ai/skills/universal/retro/assets/retro-run-report.mjs'), '--repo', 'example/repo',
  '--pr', String(pr), '--trusted-actor-id', String(trusted), '--record-dir', runsDir])
const report = retro(PR, ACTOR)
assert.equal(report.status, 0, `${report.stdout}\n${report.stderr}`)
const section = (name) => report.stdout.split(/^### /m).find((s) => s.startsWith(name)) ?? ''
assert.match(report.stdout, new RegExp(`^## Run evidence — run \`${RUN}\``, 'm'))
assert.match(report.stdout, new RegExp(`evidence marker on issue #${ISSUE} \\(closing reference\\)`))
assert.match(section('Stage `challenge`'), new RegExp(`Rounds spent: 1 / cap ${policy.rounds.challenge} `))
assert.match(section('Stage `challenge`'), /Findings: 0 across 1 pass\(es\)/)
assert.match(section('Stage `review`'), new RegExp(`Rounds spent: 2 / cap ${policy.rounds.review} `))
assert.match(section('Stage `review`'), /Findings: 1 across 2 pass\(es\)/)
assert.match(section('Stage `review`'), /Round 1 evidence: 1 pass\(es\), 0 blocked pass\(es\), 1 adjudication\(s\)/)
// The harvester passes the run's per-stage ledger and head map to the exit
// engine (#1444), so the review finding's provenance renders verified — the
// same verdict section 2's verification projection reached.
assert.match(section('Stage `review`'), /Findings by class and provenance:\n {2}- hardening \/ original: 1$/m)
assert.doesNotMatch(report.stdout, /provenance\/fingerprint unavailable/)
assert.match(report.stdout, /Interventions during this stage: asked at [0-9T:-]+Z \(maintainer confirmed deferring the P2 to integration\)/)
assert.match(report.stdout, /Forged-author comments: 0/)
pass('retro-run-report.mjs discovers the trusted marker on the linked issue and renders ## Run evidence (exit 0): rounds against caps, findings per stage, verified provenance, the intervention')

const untrusted = retro(PR, 999)
assert.equal(untrusted.status, 11, `${untrusted.stdout}\n${untrusted.stderr}`)
pass('the same markers under a different trust set are indeterminate (exit 11), never a clean report')

const skipped = retro(SKIP_PR, ACTOR)
assert.equal(skipped.status, 10, `${skipped.stdout}\n${skipped.stderr}`)
assert.match(skipped.stderr, /no-run-record/)
assert.deepEqual(readdirSync(runsDir).filter((name) => name.startsWith(`run-${SKIP_ISSUE}-`)), [])
pass('a PR whose session skipped the confidence stages has no record: /retro reports exit 10 no-run-record, the ordinary no-evidence outcome')

// ---------------------------------------------------------------------------
// 5. End of life: promotion, and a run stopped at a blocker.
// ---------------------------------------------------------------------------
// /integrate settles the deferred P2 through the shared validated writer
// (integrate/SKILL.md), which promotion requires.
const settle = join(scratch, 'settle.mjs')
writeFileSync(settle, `import { readFileSync } from 'node:fs'
const [writer, runJson, finding, at] = process.argv.slice(2)
const { withMutex, writeValidated } = await import(writer)
withMutex(runJson, () => {
  const record = JSON.parse(readFileSync(runJson, 'utf8'))
  record.settlements.push({ finding_id: finding, disposition: 'file', settled_at: at, reference: { type: 'issue_number', value: '4242' } })
  writeValidated('run', runJson, record)
})
`)
sh('node', [settle, pathToFileURL(runRecord).href, runJson, reviewFinding.id, now()])
write('promote', '--head', head, '--fingerprint', 'fixture-fingerprint', '--gate', (writeFileSync(join(scratch, 'readiness-pass.json'), JSON.stringify({status: 'pass', condition: 'ready', head: head, fingerprint: 'fixture-fingerprint'})), join(scratch, 'readiness-pass.json')))
assert.equal(existsSync(identity.active_state_path), false)
const releaseLock = releaseFixtureLock
assert.match(releaseLock(identity.slate_id), /released/)
assert.equal(existsSync(join(state, 'locks', `solo-${RUN}.json`)), false)
const finalRecord = readFileSync(runJson, 'utf8')
refused([], [...initArgs], /run run-1-solo has ended \(outcome ready-for-review\); reserve a fresh run id/)
assert.equal(readFileSync(runJson, 'utf8'), finalRecord)
assert.equal(existsSync(join(state, 'locks', `solo-${RUN}.json`)), false)
refused(slateArgs, ['transition', '--stage', 'implement', '--exit', 'late'], /lock acquire/)
assert.equal(read(runJson).outcome, 'ready-for-review')
assert.equal(existsSync(join(state, 'locks', `solo-${RUN}.json`)), false)
pass('a promoted solo run releases its slate lock, refuses every later write, and is never re-armed by solo-init')

// A second run whose challenge stage diverges: round 2 repeats round 1's
// finding on the very line round 1's fix added, which only the ledger can
// verify, so repeat_after_fix fires. The file's name holds a space, which the
// ledger must read from git's raw paths rather than a diff header.
const DRUN = 'run-3-diverge'
const DBRANCH = '3-diverge'
sh('git', ['switch', '-q', '-c', DBRANCH, base])
writeFileSync(join(repo, 'a b.txt'), 'one\ntwo\nthree\n')
const d1 = commitAll('feat: a')
acquire(DRUN, 3)
r = run('node', [runRecord, ...soloArgs({ runId: DRUN, issue: 3, branch: DBRANCH })])
assert.equal(r.status, 0, r.stderr)
const dIdentity = JSON.parse(r.stdout)
const dSlate = ['--slate', dIdentity.slate_id, '--session', SESSION, ...ownerArgs(dIdentity.slate_id), '--run-id', DRUN]
const dWrite = writer(dSlate)
dWrite('transition', '--stage', 'claim')
dWrite('transition', '--stage', 'implement', '--exit', 'claimed')
dWrite('transition', '--stage', 'verify', '--exit', `committed ${d1}`)
dWrite('transition', '--stage', 'challenge', '--exit', 'green')
const finding = (round, line, provenance, fingerprint) => ({
  id: `challenge-r${round}-${challengeFinder}-1`, path: 'a b.txt', line, class: 'correctness', provenance, fingerprint,
  priority: 'P1', recommended_disposition: 'fix', evidence: 'line two mishandles the edge case',
})
const p1 = (round, id, at) => ({ finding_id: id, reviewer_priority: 'P1', adjudicated_priority: 'P1', disposition: 'fix',
  reason: 'confirmed', evidence: at, override: null })
dWrite('receipt', '--pass', passFile('diverge-r1', envelope('challenger', 'challenge', 1, challengeFinder, [finding(1, 2, 'original', 'new')], { runId: DRUN, reviewed: d1 })))
v = adjudicateRound(dSlate, dIdentity.record_directory, 'challenge', 1, d1, adjudication('challenge', 1, [p1(1, finding(1, 2).id, 'a.txt:2')], { runId: DRUN, reviewed: d1 }))
assert.equal(v.json.outcome, 'continue', JSON.stringify(v.json))
const dPublish = publishFor({ ident: dIdentity, branch: DBRANCH, issue: 3 })
dPublish('challenge', 1, 'challenger', challengeFinder)
writeFileSync(join(repo, 'a b.txt'), 'one\ntwo, fixed\na new guard\nthree\n')
const d2 = commitAll('fix: a')
const repeat = finding(2, 3, 'round:1', `repeat-of:${finding(1, 2).id}`)
dWrite('receipt', '--pass', passFile('diverge-r2', envelope('challenger', 'challenge', 2, challengeFinder, [repeat], { runId: DRUN, reviewed: d2 })))
v = adjudicateRound(dSlate, dIdentity.record_directory, 'challenge', 2, d2, adjudication('challenge', 2, [p1(2, repeat.id, 'a.txt:3')], { runId: DRUN, reviewed: d2 }))
assert.deepEqual(read(join(dIdentity.record_directory, 'history.challenge.json')),
  [{ round: 1, path: 'a b.txt', added_lines: [2, 3], deleted_lines: [2], renamed_from: null }])
const repeated = v.verification.rounds.find((round) => round.round === 2).findings[0]
assert.deepEqual([repeated.provenance_status, repeated.verified_provenance, repeated.fingerprint_status],
  ['verified', 'round:1', 'verified'])
assert.equal(v.status, 21, JSON.stringify(v.json))
assert.equal(v.json.outcome, 'diverging')
dPublish('challenge', 2, 'challenger', challengeFinder)
const liveLedger = readFileSync(join(dIdentity.record_directory, 'history.challenge.json'), 'utf8')
refused(dSlate, ['ledger', '--stage', 'review'], /ledger is for stage review, but the run's active stage is challenge/)
assert.equal(readFileSync(join(dIdentity.record_directory, 'history.challenge.json'), 'utf8'), liveLedger)
assert.equal(existsSync(join(dIdentity.record_directory, 'history.review.json')), false)
pass("the writer's ledger verifies a round-2 repeat-of finding on round 1's own fix, so repeat_after_fix fires (diverging); ledger refuses a stage that is not active")

// Stopped at that blocker: close records the outcome, the lock is released,
// and the branch can take a fresh solo run, which supersedes the ended one.
dWrite('close', '--outcome', 'escalated', '--exit', 'diverging: repeat_after_fix after challenge round 2/' + policy.rounds.challenge)
releaseLock(dIdentity.slate_id)
assert.equal(read(join(dIdentity.record_directory, 'run.json')).outcome, 'escalated')
assert.equal(existsSync(dIdentity.active_state_path), false)
assert.equal(existsSync(join(state, 'locks', `solo-${DRUN}.json`)), false)
const closedLedger = readFileSync(join(dIdentity.record_directory, 'history.challenge.json'), 'utf8')
refused(dSlate, ['ledger', '--stage', 'challenge'], /lock acquire/)
assert.equal(readFileSync(join(dIdentity.record_directory, 'history.challenge.json'), 'utf8'), closedLedger)
assert.equal(existsSync(join(state, 'locks', `solo-${DRUN}.json`)), false)
acquire(`${DRUN}-r2`, 3)
r = run('node', [runRecord, ...soloArgs({ runId: `${DRUN}-r2`, issue: 3, branch: DBRANCH })])
assert.equal(r.status, 0, r.stderr)
assert.equal(JSON.parse(r.stdout).generation, 1)
pass('promote and close retire solo pointers; a fresh run on the same branch starts again at generation 1')

// A two-slot challenge stage, the second slot added per run with
// --add-finder: the reservation persists that selection in run.json, a round
// is adjudicated only once every resolved slot has a receipted pass, the
// added slot's P1 keeps the stage open, and a round's head is fixed from its
// first receipt.
const SRUN = 'run-8-slots'
const SBRANCH = '8-slots'
const twoSlotPolicy = join(tmp, 'policy-two-slots.json')
const resolvedTwo = spawnSync('node', [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', '.devflow.toml', '--registry', 'agent-registry.json',
  '--add-finder', 'challenge:copilot-adversarial', '--json'], { cwd: repo, env, encoding: 'utf8' })
assert.ok([0, 3].includes(resolvedTwo.status), resolvedTwo.stderr)
writeFileSync(twoSlotPolicy, resolvedTwo.stdout)
const [slotA, slotB] = read(twoSlotPolicy).stages.challenge.finders
assert.deepEqual([slotA, slotB], [challengeFinder, 'copilot-adversarial'])
sh('git', ['switch', '-q', '-c', SBRANCH, base])
writeFileSync(join(repo, 'slots.txt'), 'first\n')
const s1 = commitAll('feat: slots')
acquire(SRUN, 8)
r = run('node', [runRecord, ...soloArgs({ runId: SRUN, issue: 8, branch: SBRANCH }).map((a) => (a === policyFile ? twoSlotPolicy : a))])
assert.equal(r.status, 0, r.stderr)
const sIdentity = JSON.parse(r.stdout)
const sRecord = sIdentity.record_directory
assert.deepEqual(read(join(sRecord, 'run.json')).finder_selection,
  [{ stage: 'challenge', configured: [slotA], requested: [slotB], effective: [slotA, slotB] }])
pass('solo-init persists the resolved --add-finder selection as run.json finder_selection, where the exit engine restores it')

const sSlate = ['--slate', sIdentity.slate_id, '--session', SESSION, ...ownerArgs(sIdentity.slate_id), '--run-id', SRUN]
const sWrite = writer(sSlate)
sWrite('transition', '--stage', 'claim')
sWrite('transition', '--stage', 'implement', '--exit', 'claimed')
sWrite('transition', '--stage', 'verify', '--exit', `committed ${s1}`)
sWrite('transition', '--stage', 'challenge', '--exit', 'green')
sWrite('receipt', '--pass', passFile('slots-a', envelope('challenger', 'challenge', 1, slotA, [], { runId: SRUN, reviewed: s1 })))
refused(sSlate, ['adjudicate', '--file', adjFile('slots-r1-early', adjudication('challenge', 1, [], { runId: SRUN, reviewed: s1 }))],
  /round challenge-r1 is incomplete: no receipted pass for slot\(s\) copilot-adversarial/)
assert.equal(existsSync(join(sRecord, 'adjudications')), false)

// A pass produced with fractional seconds and receipted within that same
// second is not future-dated: start just after a second boundary.
while (new Date().getMilliseconds() > 100) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 5)
const addedP1 = {
  id: `challenge-r1-${slotB}-1`, path: 'slots.txt', line: 1, class: 'correctness', provenance: 'original', fingerprint: 'new',
  priority: 'P1', recommended_disposition: 'fix', evidence: 'slots.txt:1 drops the second value',
}
const fractional = envelope('challenger', 'challenge', 1, slotB, [addedP1], { runId: SRUN, reviewed: s1, produced_at: new Date(Math.max(Date.now(), tickMs())).toISOString() })
assert.match(fractional.produced_at, /\.[0-9]{3}Z$/)
sWrite('receipt', '--pass', passFile('slots-b', fractional))
pass('receipt admits a fractional-second pass in the second it was produced')

v = adjudicateRound(sSlate, sRecord, 'challenge', 1, s1, adjudication('challenge', 1, [p1(1, addedP1.id, 'slots.txt:1')], { runId: SRUN, reviewed: s1 }))
assert.equal(v.status, 0, JSON.stringify(v.json) + v.stderr)
assert.equal(v.json.outcome, 'continue')
pass("the added finder's P1 keeps the stage open: the exit engine restores the selection from run.json without --add-finder")

// Round 2: its head is fixed by its first receipt.
writeFileSync(join(repo, 'slots.txt'), 'first\nsecond\n')
const s2 = commitAll('fix: slots')
sWrite('receipt', '--pass', passFile('slots-a-r2', envelope('challenger', 'challenge', 2, slotA, [], { runId: SRUN, reviewed: s2 })))
writeFileSync(join(repo, 'slots.txt'), 'first\nsecond\nthird\n')
const s3 = commitAll('fix: slots again')
refused(sSlate, ['receipt', '--pass', passFile('slots-b-r2', envelope('challenger', 'challenge', 2, slotB, [], { runId: SRUN, reviewed: s3 }))],
  new RegExp(`challenge round 2 is fixed at head ${s2} by its receipted passes; .*harmon-devkit#1445`))
assert.equal(existsSync(join(sRecord, 'passes', `challenge-r2-${slotB}.json`)), false)
pass('a two-slot round is not adjudicated until every resolved slot has a pass, and a pass for a moved head is refused (harmon-devkit#1445)')

// A solo run enters only the confidence stages whose recorded cap is above
// 0, in order: under a policy that disables one stage, the run reserves at
// the first enabled stage and hands off from it straight to security.
const singleStage = ({ disabled, enabled, issue }) => {
  const toml = join(repo, `.devflow-${enabled}-only.toml`)
  const text = readFileSync(join(repo, '.devflow.toml'), 'utf8')
  const zeroed = text.replace(new RegExp(`(\\[rounds\\.standard\\][^[]*?\\n${disabled}\\s*=\\s*)[0-9]+`), '$10')
  assert.notEqual(zeroed, text)
  writeFileSync(toml, zeroed)
  const projectionFile = join(tmp, `policy-${enabled}-only.json`)
  const resolvedSingle = spawnSync('node', [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', toml, '--registry', 'agent-registry.json', '--json'], { cwd: repo, env, encoding: 'utf8' })
  assert.ok([0, 3].includes(resolvedSingle.status), resolvedSingle.stderr)
  writeFileSync(projectionFile, resolvedSingle.stdout)
  const projection = read(projectionFile)
  assert.deepEqual([projection.rounds[disabled], projection.rounds[enabled] > 0], [0, true])
  const runId = `run-${issue}-${enabled}-only`
  const branch = `${issue}-${enabled}-only`
  sh('git', ['switch', '-q', '-c', branch, base])
  writeFileSync(join(repo, `${enabled}.txt`), `${enabled} only\n`)
  const tip = commitAll(`feat: ${enabled} only`)
  acquire(runId, issue)
  r = run('node', [runRecord, ...soloArgs({ runId, issue, branch }).map((a) => (a === policyFile ? projectionFile : a))])
  assert.equal(r.status, 0, r.stderr)
  const ident = JSON.parse(r.stdout)
  const slate = ['--slate', ident.slate_id, '--session', SESSION, ...ownerArgs(ident.slate_id), '--run-id', runId]
  const w = writer(slate)
  w('transition', '--stage', 'claim')
  w('transition', '--stage', 'implement', '--exit', 'claimed')
  w('transition', '--stage', 'verify', '--exit', `committed ${tip}`)
  w('transition', '--stage', enabled, '--exit', 'task verify VERIFY-EXIT=0')
  w('receipt', '--pass', passFile(`${runId}-r1`, envelope(enabled === 'challenge' ? 'challenger' : 'reviewer', enabled, 1,
    projection.stages[enabled].finders[0], [], { runId, reviewed: tip })))
  const verdict = adjudicateRound(slate, ident.record_directory, enabled, 1, tip, adjudication(enabled, 1, [], { runId, reviewed: tip }), toml)
  assert.equal(verdict.status, 20, JSON.stringify(verdict.json) + verdict.stderr)
  w('transition', '--stage', 'security', '--exit', `converged: empty_round after ${enabled} round 1/${projection.rounds[enabled]}`,
    ...bound(join(ident.record_directory, 'run.json'), enabled, ident.generation))
  const doc = read(join(ident.record_directory, 'run.json'))
  assert.deepEqual(doc.stage_transitions.map((t) => t.stage), ['kickoff', 'claim', 'implement', 'verify', enabled, 'security'])
  sh('node', [join(support, 'validate-result-schemas.mjs'), 'run', join(ident.record_directory, 'run.json'), '--receipts',
    join(ident.record_directory, 'run.json'), '--adjudication', join(ident.record_directory, 'adjudications', `${enabled}-r1.json`)])
}
singleStage({ disabled: 'challenge', enabled: 'review', issue: 9 })
pass('with challenge disabled (cap 0) a solo run enters review alone, converges it, and hands off to security')
singleStage({ disabled: 'review', enabled: 'challenge', issue: 10 })
pass('with review disabled (cap 0) a solo run enters challenge alone, converges it, and hands off to security')

// The merge base's registry governs the trust set, never the branch's copy.
sh('git', ['switch', '-q', '-c', '11-registry', base])
put(join(repo, 'agent-registry.json'), { ...registry, trusted_orchestrator_actor_ids: [ACTOR, 777] })
const edited = commitAll('feat: trust another actor')
const regArgs = (extra = {}) => soloArgs({ runId: 'run-11-registry', issue: 11, branch: '11-registry', ...extra })
refused([], regArgs({ actor: 777 }), new RegExp(`actor 777 is not in agent-registry.json's trusted_orchestrator_actor_ids at ${base}`))
refused([], [...regArgs(), '--registry-revision', edited], new RegExp(`--registry-revision ${edited} differs from the merge base's governing revision ${base}`))
refused([], regArgs().map((a) => (a === base ? edited : a)), new RegExp(`--base ${edited} is not the merge base ${base}`))
assert.ok(nothingWritten('run-11-registry'))
pass("solo-init resolves trust from the merge base's registry: a branch-added actor, a branch registry revision or a non-merge-base --base is refused, writing nothing")

// A grafted history proves nothing: every writer that reads the graph refuses.
const grafts = join(common, 'info', 'grafts')
mkdirSync(join(common, 'info'), { recursive: true })
writeFileSync(grafts, `${edited}\n`)
refused(sSlate, ['ledger', '--stage', 'challenge'], /info\/grafts exists; a grafted history cannot prove/)
refused([], regArgs(), /info\/grafts exists; a grafted history cannot prove/)
rmSync(grafts)
assert.ok(nothingWritten('run-11-registry'))
pass('a repository with an info/grafts file is refused before any ledger or reservation proof')

// A terminal run whose retirement is deferred by a reserved action cannot be
// superseded by solo-init until the event is reconciled and the pointer retired.
const reservedBranch = '42-reserved'
const reservedRun = 'run-42-reserved'
const reservedSlate = `solo-${reservedRun}`
sh('git', ['branch', reservedBranch, base])
acquire(reservedRun, 42)
r = run('node', [runRecord, ...soloArgs({ runId: reservedRun, issue: 42, branch: reservedBranch })])
assert.equal(r.status, 0, r.stderr)
const reservedIdentity = JSON.parse(r.stdout)
const reservedState = sh('bash', [monitor, 'state-path', '--run-id', reservedRun, '--repo-root', repo])
const reservedHead = sh('git', ['rev-parse', 'HEAD'])
const reservedEvent = 'evt-activation-hold'
sh('bash', [monitor, 'reserve', '--state', reservedState, '--event', reservedEvent, '--action', 'push',
  '--expected-head', reservedHead, '--writer', 'feature-owner', '--active-state', reservedIdentity.active_state_path,
  '--run-id', reservedRun, '--branch', reservedBranch, '--generation', '1', '--repo-root', repo])
const initialRecord = read(join(reservedIdentity.record_directory, 'run.json'))
const transitionAt = new Date(tickMs() + 30000).toISOString().replace(/\.000Z$/, 'Z')
const closeAt = new Date(tickMs() + 90000).toISOString().replace(/\.000Z$/, 'Z')
sh('node', [runRecord, 'transition', '--slate', reservedSlate, '--session', SESSION, ...ownerArgs(reservedSlate),
  '--run-id', reservedRun, '--stage', 'claim', '--exit', initialRecord.stage_transitions.at(-1).exit, '--at', transitionAt])
sh('node', [runRecord, 'close', '--slate', reservedSlate, '--session', SESSION, ...ownerArgs(reservedSlate),
  '--run-id', reservedRun, '--outcome', 'abandoned', '--exit', 'activation reservation fixture', '--at', closeAt])
assert.equal(existsSync(reservedIdentity.active_state_path), true, 'close must preserve the pointer while its action is reserved')
releaseFixtureLock(reservedSlate)

const replacementRun = 'run-42-replacement'
r = run('node', [runRecord, ...soloArgs({ runId: replacementRun, issue: 42, branch: reservedBranch })])
assert.equal(r.status, 1, r.stderr)
assert.match(r.stderr, new RegExp(`${reservedRun}.*${reservedEvent}.*reconcile.*retire.*prune`))
assert.ok(nothingWritten(replacementRun), 'a deferred activation refusal must precede every new-run write')

const observed = join(tmp, 'activation-reservation-observed.json')
put(observed, { status: 'landed', event: reservedEvent, action: 'push', head: reservedHead })
sh('bash', [monitor, 'reconcile', '--state', reservedState, '--event', reservedEvent, '--observed', observed,
  '--active-state', reservedIdentity.active_state_path, '--run-id', reservedRun, '--branch', reservedBranch,
  '--generation', '1', '--repo-root', repo])
sh('bash', [monitor, 'retire', '--run-id', reservedRun, '--repo-root', repo])
acquire(replacementRun, 42)
r = run('node', [runRecord, ...soloArgs({ runId: replacementRun, issue: 42, branch: reservedBranch })])
assert.equal(r.status, 0, r.stderr)
assert.equal(JSON.parse(r.stdout).generation, 1)
pass('solo-init refuses activation after deferred retirement, then succeeds after reconcile and retire')

JS
echo "PASS: test-inline-record.sh"
