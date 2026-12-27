#!/usr/bin/env bash
# ai/skills/universal/orchestrate/assets/test-status-board.sh — regression tests
# for the reduced, projection-backed status board renderer (status-board.mjs)
# and the durable fields added to resume-slate.mjs.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_ROOT="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)"
FIXTURES_DIR="$SCRIPT_DIR/fixtures/status-board"

command -v node >/dev/null 2>&1 || {
    echo "TEST FAIL: node is required" >&2
    exit 1
}
command -v git >/dev/null 2>&1 || {
    echo "TEST FAIL: git is required" >&2
    exit 1
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Copy tools into an isolated git root, mirroring test-dev-flow-monitor.sh.
tool_root="${tmp}/tool-root"
mkdir -p "$tool_root"
cp -R "${SOURCE_ROOT}/ai" "$tool_root/ai"
cp "${SOURCE_ROOT}/.devflow.toml" "${SOURCE_ROOT}/agent-registry.json" "$tool_root/"
git init -q -b main "$tool_root"
git -C "$tool_root" add ai .devflow.toml agent-registry.json
git -C "$tool_root" -c user.name=test -c user.email=test@example.test commit -qm 'isolated status-board tools'
git -C "$tool_root" update-ref refs/remotes/origin/main HEAD
git -C "$tool_root" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

echo "=== ai/skills/universal/orchestrate/assets/status-board.mjs tests ==="

node --input-type=module - "$tool_root" "$FIXTURES_DIR" "$tmp" "$SOURCE_ROOT" <<'NODE'
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { chmodSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

const [tools, fixturesDir, temporary, sourceRoot] = process.argv.slice(2)
process.argv[1] = tools
const assets = join(tools, 'ai/skills/universal/orchestrate/assets')
const statusBoardPath = join(assets, 'status-board.mjs')
const schemaFixtures = join(tools, 'ai/schemas/fixtures')

const { chainDigest } = await import(join(assets, '../../dev-flow-support/assets/run-record.mjs'))
const { buildBriefValues } = await import(join(assets, 'lane-brief-values.mjs'))
const {
  CARD_LOOKS,
  GLYPHS,
  LANE_TABLE_COLUMNS,
  PART_ORDER,
  SESSION_DEFAULTS,
  loadSlateProjection,
  renderBoardFromProjection,
  renderStatusBoard,
} = await import(statusBoardPath)

const save = (file, data) => {
  mkdirSync(join(file, '..'), { recursive: true })
  writeFileSync(file, typeof data === 'string' ? data : JSON.stringify(data, null, 2))
}
const readJson = file => JSON.parse(readFileSync(file, 'utf8'))
const snapshotTree = dir => readdirSync(dir, { withFileTypes: true })
  .sort((a, b) => a.name.localeCompare(b.name))
  .flatMap(entry => entry.isDirectory()
    ? snapshotTree(join(dir, entry.name))
    : [[join(dir, entry.name), readFileSync(join(dir, entry.name), 'base64')]])

const pass = name => console.log(`  PASS: ${name}`)
const partsOf = board => board.split(/\n\n(?=\| Lane|```|Links:|Needs you:)/)
// The cards of a board, read off the drawing: every line is 76 columns wide and begins and ends as the look of its most
// urgent condition says, nothing in it is wider or narrower than one column, no quote or backslash disturbs a colour that
// depends on them, and the step is the one in the lane's Next cell.
const cardsOnBoard = board => [...board.matchAll(/```(\w+)\n([^\n]{1,2}╭[\s\S]*?╯[^\n]*)\n```/g)].map(([, fence, body]) => {
  const drawn = body.split('\n')
  const look = Object.values(CARD_LOOKS).find(entry => /╭─ (.*)/.exec(drawn[0])[1].startsWith(entry.title))
  const lines = drawn.map(line => {
    assert.equal([...line].length, 76, line)
    assert.ok(line.startsWith(look.start) && line.endsWith(look.end), line)
    return line.slice(look.start.length, line.length - look.end.length)
  })
  const head = /^╭─ (.*?) ─+(?: ([^─]+) ─)?╮$/.exec(lines[0])
  assert.ok(head, lines[0])
  const [, title, model = null] = head
  for (const line of lines) {
    if (fence === 'json') assert.doesNotMatch(line, /["\\]/)
    assert.doesNotMatch(line, /[`\p{Extended_Pictographic}\p{Regional_Indicator}\p{M}\p{C}\p{Script=Han}\p{Script=Hiragana}\p{Script=Hangul}\p{Script=Arabic}]|&#?\w+;/u)
  }
  assert.equal(fence, look.fence)
  assert.match(lines.at(-1), /^╰─+╯$/)
  const text = lines.slice(1, -1).map(line => { assert.match(line, /^│ .* │$/); return line.slice(2, -2).trimEnd() })
  const [said, step] = text.join(' ').split(/ next: (?!.* next: )/)
  const ref = /(?:[\w.-]+\/[\w.-]+)?#\d+/.exec(`${title} ${text[0]}`)[0]
  assert.equal(board.split('\n').find(line => line.startsWith(`| ${ref} `)).split(' | ').at(-1).slice(0, -2).replaceAll('\\', ''), step, `Next of ${ref}`)
  return { fence, title, model, said, step, lines }
})
const EMOJI_RE = /\p{Extended_Pictographic}|\uFE0F|\u200D/u

const runTemplate = readJson(join(schemaFixtures, 'run.schema/valid/fresh-kickoff.json'))
const briefTemplate = readFileSync(join(schemaFixtures, 'brief.envelope/valid/minimal.md'), 'utf8')
const baseBriefFacts = JSON.parse(briefTemplate.match(/```json\n([\s\S]*?)\n```/)[1])
const interactivePlanTemplate = readJson(join(schemaFixtures, 'plan/valid/interactive.json'))
const ALL_STAGES = ['kickoff', 'claim', 'implement', 'verify', 'challenge', 'review', 'security', 'integration']

function createRepo(name, branches = ['main']) {
  const repo = join(temporary, name)
  mkdirSync(repo, { recursive: true })
  const git = (...args) => execFileSync('git', ['-C', repo, ...args], { encoding: 'utf8' }).trim()
  const commit = msg => git('-c', 'user.name=test', '-c', 'user.email=test@example.test', 'commit', '--allow-empty', '-qm', msg)
  git('init', '-q', '-b', branches[0])
  writeFileSync(join(repo, 'agent-registry.json'), JSON.stringify({ finders: [{ trusted_actor_id: '424242' }] }))
  git('add', 'agent-registry.json')
  commit('initial registry')
  const baseHead = git('rev-parse', 'HEAD')
  for (const branch of branches.slice(1)) git('branch', branch, baseHead)
  return { repo, root: join(repo, '.git/dev-flow-v2'), git, commit, baseHead }
}

function makePlanDoc({
  slateId, at, baseSha, repo, repositoryBases = [], issues, lanes, retainedLanes = [], mergeQueue = [], caps,
  parallelCap = 4, maxInFlight = 4,
}) {
  const basePolicy = structuredClone(interactivePlanTemplate.revisions[0].plan.policy)
  if (caps) basePolicy.caps = { ...basePolicy.caps, ...caps }
  basePolicy.breadth = { ...basePolicy.breadth, max_parallel_agents: parallelCap, max_in_flight: maxInFlight }
  const plan = {
    ...(repo !== undefined ? { repo } : {}),
    base_sha: baseSha,
    ...(repositoryBases.length > 0 ? { repository_bases: repositoryBases } : {}),
    policy: basePolicy,
    dispatcher: { kind: 'interactive', parallel_cap: parallelCap, foreman_max_parallel: null },
    issues,
    overlaps: [],
    lanes,
    ...(mergeQueue.length > 0 ? { merge_queue: mergeQueue } : {}),
    ...(retainedLanes.length > 0 ? { retained_lanes: retainedLanes } : {}),
  }
  const rev = { seq: 0, prev_digest: 'genesis', at, reason: 'fixture slate', plan }
  rev.digest = chainDigest({ seq: rev.seq, at: rev.at, reason: rev.reason, plan: rev.plan }, 'genesis')
  return { schema: 1, slate_id: slateId, revisions: [rev] }
}

function seedRun({
  repoCtx, slateId, plan, lane, stage, nonce = 'a1', startedAt = '2026-12-20T09:00:00Z',
  pr = null, outcome = null, promotion = null, status = null, statusHead = null,
  adjudicated = {}, stageSequence = null, skipBrief = false, fenceNotes = undefined, mutateBrief = null,
  pass = null, model = null, spend = null, findings = {},
}) {
  const { repo, root, baseHead } = repoCtx
  const runDir = join(root, 'runs', lane.run_id)
  const pointer = join(root, 'active', `${createHash('sha256').update(lane.branch).digest('hex')}.json`)
  const run = structuredClone(runTemplate)
  run.run_id = lane.run_id
  run.started_at = startedAt
  const seq = stageSequence ?? ALL_STAGES.slice(0, ALL_STAGES.indexOf(stage) + 1)
  run.stage_transitions = seq.map((st, idx) => ({
    stage: st,
    entered_at: `2026-12-20T09:0${idx}:00Z`,
    ...(idx < seq.length - 1 || outcome !== null ? { exit: idx < seq.length - 1 ? 'fixture stage passed' : `ended: ${outcome}` } : {}),
  }))
  run.receipts = run.stage_transitions.slice(1).map(({ stage: st, entered_at }) => ({ kind: 'transition', stage: st, entered_at }))
  if (pr) {
    run.pr = pr
    const binding = { number: pr.number, url: pr.url, bound_at: '2026-12-20T09:10:00Z' }
    run.pr_bindings = [{ seq: 0, ...binding, prev_digest: 'genesis', digest: chainDigest(binding, 'genesis') }]
  }
  if (outcome !== null) {
    run.outcome = outcome
    const ot = { outcome, at: '2026-12-20T09:40:00Z' }
    run.outcome_transitions = [{ seq: 0, ...ot, prev_digest: 'genesis', digest: chainDigest(ot, 'genesis') }]
  }
  if (promotion) run.promotion = promotion
  if (pass) {
    // The integrator schema's own valid fixture, rebound to this run and head.
    const envelope = readJson(join(schemaFixtures, 'result.integrator.schema/valid', `${pass.fixture}.json`))
    envelope.run.run_id = lane.run_id
    envelope.head = pass.head
    envelope.payload.codex_cycle.head = pass.head
    if (envelope.payload.codex_cycle.carried) envelope.payload.codex_cycle.carried.attests_head = pass.head
    envelope.payload.integration_round = 1
    save(join(runDir, 'passes/integration-r1-integrator.json'), envelope)
    run.receipts.push({ kind: 'pass', file: 'integration-r1-integrator' })
  }
  if (model) save(join(runDir, 'monitor.json'), { version: 1, cursor: null, actions: [], agent_run_budget: { max_agent_runs: 4,
    reservations: [{ event: `dispatch-${lane.lane}`, ordinal: 1, tuple: { harness: 'claude-code', model, effort: 'high', role: 'implementer', stage: 'implement' } }] } })
  if (spend) save(join(repo, '.git/integrate-codex', new URL(pr.url).pathname.split('/').slice(1, 3).join('/'), `${pr.number}.spend.json`), { [lane.run_id]: spend })
  let regPrev = 'genesis'
  let regSeq = 0
  for (const [adjStage, count] of Object.entries(adjudicated)) {
    for (let r = 1; r <= count; r += 1) {
      save(join(runDir, 'adjudications', `${adjStage}-r${r}.json`), {
        schema: 2, run_id: lane.run_id, stage: adjStage, round: r, reviewed_head: baseHead,
        adjudications: (findings[`${adjStage}-r${r}`] ?? []).map(([priority, disposition], index) => ({
          finding_id: `${adjStage}-r${r}-codex-adversarial-${index + 1}`, reviewer_priority: adjStage === 'integration' ? null : priority, adjudicated_priority: priority,
          disposition, reason: 'fixture reason', evidence: 'fixture evidence', override: null,
        })),
      })
      if (outcome !== null) {
        const commentId = String(2000000000 + regSeq + 1)
        const digestHex = `sha256:${createHash('sha256').update(`${lane.run_id}:${adjStage}:${r}`).digest('hex')}`
        const marker = { run_id: lane.run_id, stage: adjStage, destination: 'issue', round: r, sequence: 1 }
        run.evidence_comments.push({ id: commentId, author_actor_id: 424242, login: 'fixture-bot', digest: digestHex, marker })
        const regContent = { id: commentId, author_actor_id: 424242, login: 'fixture-bot', payload_digest: digestHex, marker, registered_at: `2026-12-20T09:2${r}:00Z` }
        const regDigest = chainDigest(regContent, regPrev)
        run.evidence_registrations.push({ seq: regSeq, digest: regDigest, prev_digest: regPrev, ...regContent })
        regPrev = regDigest
        regSeq += 1
      }
    }
  }
  save(join(runDir, 'run.json'), run)
  save(join(runDir, 'owner-slate'), slateId)
  save(join(runDir, 'branch.json'), { version: 1, run_id: lane.run_id, branch: lane.branch })
  save(pointer, { version: 1, run_id: lane.run_id, branch: lane.branch, generation: 1, registry_revision: baseHead })

  if (outcome === null && !skipBrief) {
    const builderFacts = {
      harness: 'other', repo_tier: 'standard', unit_kind: 'implementation', worktree_path: repo,
      ...Object.fromEntries([
        'harness_text', 'effort', 'codex_model_id', 'codex_launch_flags', 'scratch_dir',
        'gate_bounds_override', 'gate_commands', 'git_sandbox_note', 'known_environmental_failure',
        'pr_title', 'verified_facts_and_rulings',
      ].map(key => [key, 'fixture'])),
      claim_handoff: { ...baseBriefFacts.claim_handoff, branch: lane.branch },
      ...(fenceNotes ? { fence_notes: fenceNotes } : {}),
    }
    const { envelope } = buildBriefValues({
      plan, lane, facts: builderFacts, nonce, at: startedAt, generation: 1,
      active: pointer, runDir, defaultBranch: 'main',
    })
    if (mutateBrief) mutateBrief(envelope)
    save(
      join(runDir, `lane-brief-${nonce}.md`),
      briefTemplate.replace(/```json\n[\s\S]*?\n```/, '```json\n' + JSON.stringify(envelope) + '\n```'),
    )
    if (status) {
      save(join(runDir, `lane-status-${nonce}.json`), {
        seq: 1, stage: stage === 'kickoff' ? 'implement' : stage, round: 1,
        head: statusHead ?? baseHead, updated_at: '2026-12-20T10:00:00Z',
        summary: `fixture ${status.state}`, ...status,
      })
    }
  }
  return { runDir, pointer }
}

// ---------------------------------------------------------------------------
// 1. Structural contracts: projection-only source, invariants, rejected flags
// ---------------------------------------------------------------------------
assert.deepEqual(PART_ORDER, ['slate-bar', 'lane-table', 'attention-cards', 'links', 'needs-you'])
// Every kind of card that the projection can give has a look, and no other.
const [, givenKinds] = /const CARD_KINDS = \[(.*)\]/.exec(readFileSync(join(assets, 'resume-slate.mjs'), 'utf8'))
assert.deepEqual(Object.keys(CARD_LOOKS), givenKinds.split(', ').map(kind => kind.slice(1, -1)))
assert.deepEqual(Object.values(CARD_LOOKS).map(({ title, fence, start, end }) => [title, fence, start, end]), [['BLOCKED', 'diff', '- ', ''], ['QUESTION', 'json', '"', '":'], ['OPEN AT CAP', 'diff', '- ', ''],
  ['PAST DEADLINE', 'diff', '- ', ''], ['STALLED', 'glsl', '# ', ''], ['USAGE PAUSED', 'glsl', '# ', '']])
assert.deepEqual(LANE_TABLE_COLUMNS, ['Lane', 'Model', 'Stage', 'Track', 'PR', 'CI', 'Review', 'Findings', 'Next'])
assert.equal(SESSION_DEFAULTS.cadence_min, 30)
assert.equal(GLYPHS.stages.challenge, '⚔️')

const boardSource = readFileSync(statusBoardPath, 'utf8')
for (const forbidden of ['readFileSync', 'readdirSync', 'readJson', 'validateFile', 'stateRoot', 'lane-watch.state', 'UNRELIABLE_CONDITIONS']) {
  assert.ok(!boardSource.includes(forbidden), `status-board.mjs must not contain ${forbidden}`)
}
const styleFlagReject = spawnSync('node', [statusBoardPath, '--slate', 'any', '--style', 'combined'], { encoding: 'utf8' })
assert.notEqual(styleFlagReject.status, 0, '--style flag must be rejected')
pass('constants, projection-only source, single reliability predicate, and --style rejection hold')

// ---------------------------------------------------------------------------
// 2. Main board fixture: part order, 9 columns with the projection's facts, recorded counts (r2-3),
//    adjudicated wording (r2-6), check-the-ready-set (r2-7), promoted no-merge,
//    ended run, title ref, read-only, golden snapshot
// ---------------------------------------------------------------------------
const mainRepo = createRepo('main-slate', [
  'main', 'feat/101-challenge', 'feat/102-integ', 'feat/103-promoted', 'feat/104-capped', 'feat/105-queued', 'feat/106-parked', 'feat/108-late',
])
// Lane 102's branch moved on after its integrator pass.
mainRepo.git('checkout', '-q', 'feat/102-integ')
mainRepo.commit('push after the review')
const movedHead = mainRepo.git('rev-parse', 'HEAD')
mainRepo.git('checkout', '-q', 'main')
const mainNow = '2026-12-20T10:30:00Z'
const mainSlateId = 'slate-reduced-demo'
const mainIssues = [
  { number: 100, title: 'Completed baseline', url: 'https://github.com/acme/demo/issues/100', verdict: 'done', candidate_files: ['a.js'], blocked_by: [] },
  { number: 101, title: 'Add board follow-up to #42', url: 'https://github.com/acme/demo/issues/101', verdict: 'valid', candidate_files: ['b.js'], blocked_by: [] },
  { number: 102, title: 'Verify integration state', url: 'https://github.com/acme/demo/issues/102', verdict: 'valid', candidate_files: ['c.js'], blocked_by: [] },
  { number: 103, title: 'Ship promoted PR', url: 'https://github.com/acme/demo/issues/103', verdict: 'handed-off', pr: 303, candidate_files: ['d.js'], blocked_by: [] },
  { number: 104, title: 'Capped challenge run', url: 'https://github.com/acme/demo/issues/104', verdict: 'valid', candidate_files: ['e.js'], blocked_by: [] },
  { number: 105, title: 'Queued next task', url: 'https://github.com/acme/demo/issues/105', verdict: 'valid', candidate_files: ['f.js'], blocked_by: [] },
  { number: 106, title: 'Parked behind the head', url: 'https://github.com/acme/demo/issues/106', verdict: 'handed-off', pr: 306, candidate_files: ['g.js'], blocked_by: [] },
  { number: 107, title: 'Delivery without a lane', url: 'https://github.com/acme/demo/issues/107', verdict: 'valid', pr: 307, candidate_files: ['h.js'], blocked_by: [] },
  { number: 108, title: '(orchestrate): Move the lock file next to the plan it belongs to', url: 'https://github.com/acme/demo/issues/108', verdict: 'valid', candidate_files: ['i.js'], blocked_by: [] },
]
const mainLanes = [
  { lane: 'lane-101', issue: 101, branch: 'feat/101-challenge', run_id: 'run-101', fence: ['b.js'], expansions: [] },
  { lane: 'lane-102', issue: 102, branch: 'feat/102-integ', run_id: 'run-102', fence: ['c.js'], expansions: [] },
  { lane: 'lane-104', issue: 104, branch: 'feat/104-capped', run_id: 'run-104', fence: ['e.js'], expansions: [] },
  { lane: 'lane-105', issue: 105, branch: 'feat/105-queued', run_id: 'run-105', fence: ['f.js'], expansions: [] },
  { lane: 'lane-108', issue: 108, branch: 'feat/108-late', run_id: 'run-108', fence: ['i.js'], expansions: [] },
]
const mainPlanDoc = makePlanDoc({
  slateId: mainSlateId, at: '2026-12-20T09:00:00Z', baseSha: mainRepo.baseHead, repo: 'acme/demo',
  issues: mainIssues, lanes: mainLanes, mergeQueue: [{ issue: 103, pr: 303 }, { issue: 106, pr: 306 }],
  retainedLanes: [
    { lane: 'lane-103', issue: 103, branch: 'feat/103-promoted', run_id: 'run-103', fence: ['d.js'], expansions: [] },
    { lane: 'lane-106', issue: 106, branch: 'feat/106-parked', run_id: 'run-106', fence: ['g.js'], expansions: [] },
  ].map(lane => ({ lane, policy: interactivePlanTemplate.revisions[0].plan.policy, state: 'idle' })),
})
const mainPlan = mainPlanDoc.revisions[0].plan
save(join(mainRepo.root, 'slates', mainSlateId, 'plan.json'), mainPlanDoc)

seedRun({
  repoCtx: mainRepo, slateId: mainSlateId, plan: mainPlan, lane: mainLanes[0],
  stage: 'challenge', adjudicated: { challenge: 2 }, model: 'claude-opus-5-6',
  findings: { 'challenge-r1': [['P2', 'defer']], 'challenge-r2': [['P1', 'fix'], ['P2', 'decline']] },
  status: { state: 'decision-request', request_id: 'DR-101-push', stage: 'challenge', round: 2 },
})
seedRun({
  repoCtx: mainRepo, slateId: mainSlateId, plan: mainPlan, lane: mainLanes[1],
  stage: 'integration', pr: { number: 302, url: 'https://github.com/acme/demo/pull/302' }, model: 'gpt-6.2-sol',
  pass: { fixture: 'verdict-clean', head: mainRepo.baseHead }, spend: { charged: 1, exempt: 1 },
  status: { state: 'working', stage: 'integration', round: 1 }, statusHead: movedHead,
})
// Handed off two months before `now` and past its deadline, which is no concern of a parked lane.
seedRun({
  repoCtx: mainRepo, slateId: mainSlateId, plan: mainPlan, lane: mainPlan.retained_lanes[1].lane,
  stage: 'integration', pr: { number: 306, url: 'https://github.com/acme/demo/pull/306' }, startedAt: '2026-10-20T09:00:00Z',
  pass: { fixture: 'codex-cycle-carried', head: mainRepo.baseHead },
  status: { state: 'handoff', stage: 'integration', round: 0 },
})
seedRun({
  repoCtx: mainRepo, slateId: mainSlateId, plan: mainPlan, lane: mainPlan.retained_lanes[0].lane,
  stage: 'integration', pr: { number: 303, url: 'https://github.com/acme/demo/pull/303' },
  outcome: 'ready-for-review', pass: { fixture: 'verdict-clean', head: mainRepo.baseHead },
  promotion: { head: mainRepo.baseHead, promoted_at: '2026-12-20T09:35:00Z', gate_fingerprint: 'fp-303' },
})
seedRun({
  repoCtx: mainRepo, slateId: mainSlateId, plan: mainPlan, lane: mainLanes[2],
  stage: 'challenge', adjudicated: { challenge: 5 }, outcome: 'capped',
})
// Two conditions at once: a P1 open at the cap, and past its deadline.
seedRun({
  repoCtx: mainRepo, slateId: mainSlateId, plan: mainPlan, lane: mainLanes[4],
  stage: 'challenge', adjudicated: { challenge: 5 }, findings: { 'challenge-r5': [['P1', 'fix'], ['P1', 'fix']] }, model: 'claude-opus-5-6', startedAt: '2026-12-20T02:00:00Z',
  status: { state: 'working', stage: 'challenge', round: 5 },
})

const beforeSnapshot = snapshotTree(mainRepo.root)
const mainProj = loadSlateProjection({ slateId: mainSlateId, repoRoot: mainRepo.repo, now: mainNow })
assert.deepEqual(mainProj.blockers, [], `main fixture should have zero blockers: ${JSON.stringify(mainProj.blockers)}`)
const mainBoard = renderStatusBoard({ slateId: mainSlateId, repoRoot: mainRepo.repo, now: mainNow })
assert.deepEqual(snapshotTree(mainRepo.root), beforeSnapshot, 'status-board.mjs must be strictly read-only')

const blocks = partsOf(mainBoard)
assert.equal(blocks.length, 6, 'the bar, the table, two cards, the links and what needs you')
assert.deepEqual(cardsOnBoard(mainBoard).map(({ fence, title, model, said, step }) => [fence, title, model, said, step]), [
  ['json', 'QUESTION · #101 Add board follow-up to #42', 'claude-opus-5-6', 'DR-101-push: fixture decision-request in challenge round 2, since 10:00 UTC', 'answer DR-101-push (live check)'],
  ['diff', 'OPEN AT CAP · PAST DEADLINE · #108 Move the lock…', 'claude-opus-5-6', '2 P1 open in challenge, cap reached at 5 of 5 rounds deadline 10:00 UTC passed (limit 480m)', 'decide: more rounds, split, or stop'],
])
assert.match(blocks[0], /^```text\n[\s\S]+\n```$/)
assert.ok(!EMOJI_RE.test(blocks[0]))
// The total holds the ledger (1+1) and the counters each other run's last pass receipted; no run is left out.
assert.match(blocks[0], /1\/9 done · lanes 3\/4 recorded · in-flight 6\/4 recorded · 1h30m · Codex 3 \(\+1 exempt\)/)
assert.doesNotMatch(blocks[0], /merged/i)
assert.match(blocks[0], / · watcher unknown\n/, 'no watcher file is not a healthy watcher')
assert.match(blocks[1], /^\| Lane \| Model \| Stage \| Track \| PR \| CI \| Review \| Findings \| Next \|/)
assert.match(blocks[1], /\| #101 Add board follow-up to #42 \| claude-opus-5-6 \| ⚔️ challenge · 2\/5 adjudicated \| ●●◉○○○ \| none \| unknown \| unknown \| 🔴 1 P1 · 1 P2 \| answer DR-101-push \(live check\) \|/)
assert.match(blocks[1], /\| #102 Verify integration state \| gpt-6\.2-sol \| 🧩 integration · 1\/[1-9] cycles \| ●●●●●◉ \| #302 \| stale \| stale \| none \| await lane \(live check\) \|/)
assert.match(blocks[1], /\| #103 Ship promoted PR \| unknown \| 🏁 promoted \| ●●●●●● \| #303 \| ✅ pass \| ✅ clean \| none \| waits for the maintainer's merge \(live check\) \|/)
assert.match(blocks[1], /\| #104 Capped challenge run \| unknown \| ⛔ ended \(capped\) \| ●●●○○○ \| none \| unknown \| unknown \| none \| check ended run \(capped\) \|/)
assert.match(blocks[1], /\| #105 Queued next task \| - \| ⏳ queued \| ○○○○○○ \| none \| - \| - \| - \| check the ready set \|/)
assert.match(blocks[1], /\| #106 Parked behind the head \| unknown \| 📦 parked \| ●●●●●◉ \| #306 \| ✅ pass \| ✅ clean ♻️ \| none \| wait in the merge queue \|/)
assert.match(blocks[1], /\| #107 Delivery without a lane \| unknown \| no lane entry \| unknown \| #307 \| unknown \| unknown \| unknown \| check the delivery \(live check\) \|/)
for (const row of blocks[1].split('\n')) assert.equal(row.replaceAll('\\|', '').split('|').length, LANE_TABLE_COLUMNS.length + 2, row)
assert.doesNotMatch(mainBoard, /wall-clock/i)
assert.ok(!mainProj.checkpoint.cards.some(card => card.lane === 'lane-106'), 'a parked lane is never past its deadline')
assert.doesNotMatch(mainBoard, /\bdispatch\b/i, 'board must never say dispatch (r2-7)')
assert.match(blocks[4], /Issue #42: https:\/\/github\.com\/acme\/demo\/issues\/42/)
assert.match(blocks[4], /PR #303: https:\/\/github\.com\/acme\/demo\/pull\/303/)
assert.doesNotMatch(blocks[5], /\bmerge\b/i)
assert.match(blocks[5], /promoted PR #303 \(#103\): live check required — https:\/\/github\.com\/acme\/demo\/pull\/303/)

const snapFile = join(fixturesDir, 'reduced-board.snap.txt')
if (process.env.UPDATE_SNAPSHOTS === '1') save(snapFile, `${mainBoard}\n`)
assert.ok(existsSync(snapFile), `missing golden snapshot ${snapFile}`)
assert.equal(`${mainBoard}\n`, readFileSync(snapFile, 'utf8'), 'board output drifted from reduced-board.snap.txt')
// A missing total prints unknown beside what is known.
const unread = structuredClone(mainProj)
unread.checkpoint.codex_cycles = { status: 'missing', source: 'fixture', reason: 'fixture', known: { charged: 3, exempt: 1, runs: 2 } }
assert.match(renderBoardFromProjection(unread), / · Codex unknown \(3 known\)/)
pass('main board: 4-part order, 9 columns with facts, recorded counts, adjudicated wording, check-the-ready-set, no-merge, read-only, snapshot')

// ---------------------------------------------------------------------------
// 3. Symlinked skill directory invocation
// ---------------------------------------------------------------------------
const symlinkSkillDir = join(temporary, 'installed-skills', 'orchestrate')
mkdirSync(join(temporary, 'installed-skills'), { recursive: true })
symlinkSync(join(tools, 'ai/skills/universal/orchestrate'), symlinkSkillDir)
const symlinkRun = spawnSync(
  'node',
  [join(symlinkSkillDir, 'assets/status-board.mjs'), '--slate', mainSlateId, '--repo-root', mainRepo.repo, '--now', mainNow],
  { encoding: 'utf8' },
)
assert.equal(symlinkRun.status, 0, symlinkRun.stderr)
assert.equal(symlinkRun.stdout, `${mainBoard}\n`)
pass('invocation through a symlinked skill directory prints the board')

// ---------------------------------------------------------------------------
// 4. Unreliable-lane invariant (r2-2 & r2-9): stale head, stage conflict with
//    pending decision-request, and scope-changed conflict on caps/issue print
//    unknown + verify live state, and ONLY the live-check line in Needs you
// ---------------------------------------------------------------------------
const driftRepo = createRepo('drift-slate', ['main', 'feat/201-stale', 'feat/202-conflict', 'feat/203-caps'])
driftRepo.git('checkout', '-q', 'feat/201-stale')
driftRepo.commit('advance branch past saved lane-status')
driftRepo.git('checkout', '-q', 'main')
const driftSlateId = 'slate-drift'
const driftLanes = [
  { lane: 'lane-201', issue: 201, branch: 'feat/201-stale', run_id: 'run-201', fence: ['a.js'], expansions: [] },
  { lane: 'lane-202', issue: 202, branch: 'feat/202-conflict', run_id: 'run-202', fence: ['b.js'], expansions: [] },
  { lane: 'lane-203', issue: 203, branch: 'feat/203-caps', run_id: 'run-203', fence: ['c.js'], expansions: [] },
]
const driftPlanDoc = makePlanDoc({
  slateId: driftSlateId, at: '2026-12-20T09:00:00Z', baseSha: driftRepo.baseHead, repo: 'acme/drift',
  issues: [
    { number: 201, title: 'Stale head lane', url: 'https://github.com/acme/drift/issues/201', verdict: 'valid', candidate_files: ['a.js'], blocked_by: [] },
    { number: 202, title: 'Conflicting stage lane', url: 'https://github.com/acme/drift/issues/202', verdict: 'valid', candidate_files: ['b.js'], blocked_by: [] },
    { number: 203, title: 'Scope changed caps lane', url: 'https://github.com/acme/drift/issues/203', verdict: 'valid', candidate_files: ['c.js'], blocked_by: [] },
  ],
  lanes: driftLanes,
})
const driftPlan = driftPlanDoc.revisions[0].plan
save(join(driftRepo.root, 'slates', driftSlateId, 'plan.json'), driftPlanDoc)
seedRun({
  repoCtx: driftRepo, slateId: driftSlateId, plan: driftPlan, lane: driftLanes[0],
  stage: 'challenge', statusHead: driftRepo.baseHead,
  status: { state: 'blocked', stage: 'challenge', round: 1, summary: 'stale blocked summary should be suppressed' },
})
seedRun({
  repoCtx: driftRepo, slateId: driftSlateId, plan: driftPlan, lane: driftLanes[1],
  stage: 'challenge', statusHead: driftRepo.baseHead,
  status: { state: 'decision-request', request_id: 'DR-202-answered', stage: 'review', round: 1, updated_at: '2026-12-20T10:15:00Z' },
})
seedRun({
  repoCtx: driftRepo, slateId: driftSlateId, plan: driftPlan, lane: driftLanes[2],
  stage: 'challenge', statusHead: driftRepo.baseHead,
  status: { state: 'decision-request', request_id: 'DR-203-asked', stage: 'challenge', round: 0 },
  mutateBrief: envelope => { envelope.caps = { ...envelope.caps, challenge: 9 } },
})
const driftBoard = renderStatusBoard({ slateId: driftSlateId, repoRoot: driftRepo.repo, now: '2026-12-20T10:30:00Z' })
// An unreliable status makes Stage and Track unknown; Findings keeps its own source and stays stated.
assert.match(driftBoard, /\| #201 Stale head lane \| unknown \| unknown \| unknown \| none \| unknown \| unknown \| none \| verify live state \|/)
assert.match(driftBoard, /\| #202 Conflicting stage lane \| unknown \| unknown \| unknown \| none \| unknown \| unknown \| none \| verify live state \|/)
assert.match(driftBoard, /\| #203 Scope changed caps lane \| unknown \| unknown \| unknown \| none \| unknown \| unknown \| none \| answer DR-203-asked \(live check\) \|/)
assert.match(driftBoard, /live check required \(#201\): stale-head/)
assert.match(driftBoard, /live check required \(#202\): status-stage-mismatch/)
assert.match(driftBoard, /live check required \(#203\): scope-changed \(caps\)/)
assert.doesNotMatch(driftBoard, /DR-202-answered|stale blocked summary|question \(#20|blocked \(#201\)/)
// The status of lane 203 names the current head and stage, so its question holds although its brief is out of date (#2526).
assert.deepEqual(cardsOnBoard(driftBoard).map(({ title, said, step }) => [title, said, step]), [['QUESTION · #203 Scope changed caps lane', 'DR-203-asked: fixture decision-request in challenge, since 10:00 UTC', 'answer DR-203-asked (live check)']])
pass('unreliable lane invariant suppresses doubtful decisions/summaries and marks disputed cells unknown (r2-2, r2-9)')

// ---------------------------------------------------------------------------
// 5. Plan with no repo field & empty Needs you
// ---------------------------------------------------------------------------
const noRepoCtx = createRepo('no-repo-slate', ['main', '935-plan', '936-fences'])
const noRepoPlanDoc = structuredClone(interactivePlanTemplate)
assert.equal(noRepoPlanDoc.revisions[0].plan.repo, undefined)
noRepoPlanDoc.revisions[0].plan.base_sha = noRepoCtx.baseHead
const noRepoRev = noRepoPlanDoc.revisions[0]
noRepoRev.digest = chainDigest({ seq: noRepoRev.seq, at: noRepoRev.at, reason: noRepoRev.reason, plan: noRepoRev.plan }, 'genesis')
save(join(noRepoCtx.root, 'slates', noRepoPlanDoc.slate_id, 'plan.json'), noRepoPlanDoc)
seedRun({
  repoCtx: noRepoCtx, slateId: noRepoPlanDoc.slate_id, plan: noRepoRev.plan, lane: noRepoRev.plan.lanes[0],
  stage: 'implement', startedAt: '2026-08-29T09:00:00Z',
  status: { state: 'working', stage: 'implement', round: 0, updated_at: '2026-08-29T09:30:00Z' },
  fenceNotes: { 'orchestrate/SKILL.md': { planning: 'dispatch note', fences: 'other dispatch note' } },
})
const noRepoBoard = renderStatusBoard({ slateId: noRepoPlanDoc.slate_id, repoRoot: noRepoCtx.repo, now: '2026-08-29T10:00:00Z' })
assert.match(noRepoBoard, /\| #935 /)
assert.match(noRepoBoard, /\| #936 .* \| waits: wave 2 not released \|/)
// A lane works and no watcher is known to run: that nothing is stalled is then not known either. Beside a healthy one, none is none.
assert.match(noRepoBoard, /Needs you:\n- stalled, usage and pane-prompt cards are not known: no watcher is known to run, arm it$/)
const quiet = loadSlateProjection({ slateId: noRepoPlanDoc.slate_id, repoRoot: noRepoCtx.repo, now: '2026-08-29T10:00:00Z' })
quiet.checkpoint.watcher_health = { state: 'healthy', age_seconds: 60 }
assert.match(renderBoardFromProjection(quiet), /Needs you: none$/)
pass('plan with no repo field renders cleanly and emits Needs you: none when quiet')

// ---------------------------------------------------------------------------
// 6. Unreadable per-lane files & missing run record with dispatch evidence
// ---------------------------------------------------------------------------
const brokenRepo = createRepo('broken-slate', ['main', 'feat/301-ok', 'feat/302-corrupt', 'feat/303-orphan', 'feat/304-badstatus'])
const brokenSlateId = 'slate-broken'
const brokenLanes = [
  { lane: 'lane-301', issue: 301, branch: 'feat/301-ok', run_id: 'run-301', fence: ['a.js'], expansions: [] },
  { lane: 'lane-302', issue: 302, branch: 'feat/302-corrupt', run_id: 'run-302', fence: ['b.js'], expansions: [] },
  { lane: 'lane-303', issue: 303, branch: 'feat/303-orphan', run_id: 'run-303', fence: ['c.js'], expansions: [] },
  { lane: 'lane-304', issue: 304, branch: 'feat/304-badstatus', run_id: 'run-304', fence: ['d.js'], expansions: [] },
]
const brokenPlanDoc = makePlanDoc({
  slateId: brokenSlateId, at: '2026-12-20T09:00:00Z', baseSha: brokenRepo.baseHead, repo: 'acme/broken',
  issues: [
    { number: 301, title: 'Healthy lane', url: 'https://github.com/acme/broken/issues/301', verdict: 'valid', candidate_files: ['a.js'], blocked_by: [] },
    { number: 302, title: 'Corrupt run lane', url: 'https://github.com/acme/broken/issues/302', verdict: 'valid', candidate_files: ['b.js'], blocked_by: [] },
    { number: 303, title: 'Orphan evidence lane', url: 'https://github.com/acme/broken/issues/303', verdict: 'valid', candidate_files: ['c.js'], blocked_by: [] },
    { number: 304, title: 'Corrupt status lane', url: 'https://github.com/acme/broken/issues/304', verdict: 'valid', candidate_files: ['d.js'], blocked_by: [] },
  ],
  lanes: brokenLanes,
})
const brokenPlan = brokenPlanDoc.revisions[0].plan
save(join(brokenRepo.root, 'slates', brokenSlateId, 'plan.json'), brokenPlanDoc)
seedRun({ repoCtx: brokenRepo, slateId: brokenSlateId, plan: brokenPlan, lane: brokenLanes[0], stage: 'verify', status: { state: 'working', stage: 'verify', round: 0 } })
save(join(brokenRepo.root, 'runs', 'run-302', 'run.json'), '{not-valid-json')
save(join(brokenRepo.root, 'runs', 'run-303', 'branch.json'), { version: 1, run_id: 'run-303', branch: 'feat/303-orphan' })
seedRun({ repoCtx: brokenRepo, slateId: brokenSlateId, plan: brokenPlan, lane: brokenLanes[3], stage: 'implement' })
save(join(brokenRepo.root, 'runs', 'run-304', 'lane-status-a1.json'), '{truncated')

const brokenBoard = renderStatusBoard({ slateId: brokenSlateId, repoRoot: brokenRepo.repo, now: '2026-12-20T10:00:00Z' })
assert.match(brokenBoard, /lanes unknown\/4 recorded · in-flight unknown\/4 recorded/)
assert.match(brokenBoard, /\| #301 Healthy lane \| unknown \| 🧪 verify \| ●◉○○○○ \| none \| unknown \| unknown \| none \| await lane \(live check\) \|/)
assert.match(brokenBoard, /\| #302 Corrupt run lane \| unknown \| ⛔ blocked \| unknown \| unknown \| unknown \| unknown \| unknown \| resolve blocker \(live check\) \|/)
assert.match(brokenBoard, /\| #303 Orphan evidence lane \| unknown \| ⛔ blocked \| unknown \| unknown \| unknown \| unknown \| unknown \| resolve blocker \(live check\) \|/)
assert.match(brokenBoard, /\| #304 Corrupt status lane \| unknown \| ⛔ blocked \| unknown \| none \| unknown \| unknown \| none \| resolve blocker \(live check\) \|/)
assert.match(brokenBoard, / · Codex unknown \(0 known\)/)
pass('unreadable per-lane files and missing run record isolate into blockers without losing healthy lanes')

// ---------------------------------------------------------------------------
// 7. Full fixed-stage Track invariant with cap 0 (r2-8) + plan_pr fallback (r2-5)
// ---------------------------------------------------------------------------
const capZeroRepo = createRepo('cap-zero-slate', ['main', 'feat/401-skip', 'feat/402-entered', 'feat/403-planpr'])
const capZeroSlateId = 'slate-cap-zero'
const capZeroLanes = [
  { lane: 'lane-401', issue: 401, branch: 'feat/401-skip', run_id: 'run-401', fence: ['a.js'], expansions: [] },
  { lane: 'lane-402', issue: 402, branch: 'feat/402-entered', run_id: 'run-402', fence: ['b.js'], expansions: [] },
  { lane: 'lane-403', issue: 403, branch: 'feat/403-planpr', run_id: 'run-403', fence: ['c.js'], expansions: [] },
]
const capZeroPlanDoc = makePlanDoc({
  slateId: capZeroSlateId, at: '2026-12-20T09:00:00Z', baseSha: capZeroRepo.baseHead, repo: 'acme/capzero',
  caps: { challenge: 0, review: 2, integration: 0 },
  issues: [
    { number: 401, title: 'Zero cap verify lane', url: 'https://github.com/acme/capzero/issues/401', verdict: 'valid', candidate_files: ['a.js'], blocked_by: [] },
    { number: 402, title: 'Zero cap integration lane', url: 'https://github.com/acme/capzero/issues/402', verdict: 'valid', candidate_files: ['b.js'], blocked_by: [] },
    { number: 403, title: 'Security stage with plan PR', url: 'https://github.com/acme/capzero/issues/403', verdict: 'valid', pr: 505, candidate_files: ['c.js'], blocked_by: [] },
  ],
  lanes: capZeroLanes,
})
const capZeroPlan = capZeroPlanDoc.revisions[0].plan
save(join(capZeroRepo.root, 'slates', capZeroSlateId, 'plan.json'), capZeroPlanDoc)
seedRun({
  repoCtx: capZeroRepo, slateId: capZeroSlateId, plan: capZeroPlan, lane: capZeroLanes[0],
  stage: 'verify', status: { state: 'working', stage: 'verify', round: 0 },
})
seedRun({
  repoCtx: capZeroRepo, slateId: capZeroSlateId, plan: capZeroPlan, lane: capZeroLanes[1],
  stage: 'integration', stageSequence: ['kickoff', 'claim', 'implement', 'verify', 'review', 'security', 'integration'],
  status: { state: 'working', stage: 'integration', round: 0 },
})
// Lane 403 is in security stage: run.pr is null, plan.issues[].pr is 505 -> projection exposes plan_pr and board renders #505
seedRun({
  repoCtx: capZeroRepo, slateId: capZeroSlateId, plan: capZeroPlan, lane: capZeroLanes[2],
  stage: 'security', stageSequence: ['kickoff', 'claim', 'implement', 'verify', 'review', 'security'],
  status: { state: 'handoff', stage: 'integration', round: 0 },
})
const capZeroProj = loadSlateProjection({ slateId: capZeroSlateId, repoRoot: capZeroRepo.repo, now: '2026-12-20T10:00:00Z' })
const planPrLane = capZeroProj.lanes.find(entry => entry.lane === 'lane-403')
assert.equal(planPrLane.pr, null)
assert.deepEqual(planPrLane.plan_pr, { number: 505, url: 'https://github.com/acme/capzero/pull/505' })
const capZeroBoard = renderStatusBoard({ slateId: capZeroSlateId, repoRoot: capZeroRepo.repo, now: '2026-12-20T10:00:00Z' })
assert.match(capZeroBoard, /\| #401 Zero cap verify lane \| unknown \| 🧪 verify \| ●◉–○○○ \| none \|/)
assert.match(capZeroBoard, /\| #402 Zero cap integration lane \| unknown \| 🧩 integration · 0\/0 cycles \| ●●–●●◉ \| none \|/)
assert.match(capZeroBoard, /\| #403 Security stage with plan PR \| unknown \| 🛡️ security \| ●●–●◉○ \| #505 \| unknown \| unknown \| none \| run integration \(live check\) \|/)
assert.match(capZeroBoard, /PR #505: https:\/\/github\.com\/acme\/capzero\/pull\/505/)
pass('Track always shows full fixed 6-stage list (r2-8) and PR cell uses plan_pr when run.pr is null (r2-5)')

// ---------------------------------------------------------------------------
// 8. Multi-repo qualification (r2-10), bare-ref row-repo invariant (r2-4),
//    untruncated link collection with no partial ref (r2-12), and untrusted
//    Markdown/HTML escaping (r2-11)
// ---------------------------------------------------------------------------
const multiRepoCtx = createRepo('multi-repo-slate', ['main', 'feat/alpha-10', 'feat/beta-10'])
const multiSlateId = 'slate-multi'
const multiLanes = [
  { lane: 'alpha-10', repo: 'org/alpha', issue: 10, branch: 'feat/alpha-10', run_id: 'run-alpha-10', fence: ['a.js'], expansions: [] },
  { lane: 'beta-10', repo: 'org/beta', base_sha: multiRepoCtx.baseHead, issue: 10, branch: 'feat/beta-10', run_id: 'run-beta-10', fence: ['b.js'], expansions: [] },
]
const multiPlanDoc = makePlanDoc({
  slateId: multiSlateId, at: '2026-12-20T09:00:00Z', baseSha: multiRepoCtx.baseHead, repo: 'org/alpha',
  repositoryBases: [{ repo: 'org/beta', base_sha: multiRepoCtx.baseHead }],
  issues: [
    {
      repo: 'org/alpha', number: 10,
      title: 'Follow #77 and long descriptive suffix before #77890',
      url: 'https://github.com/org/alpha/issues/10', verdict: 'valid', candidate_files: ['a.js'], blocked_by: [],
    },
    {
      repo: 'org/beta', number: 10,
      title: '[a](x) ![i](y) <b>z</b> | *em*',
      url: 'https://github.com/org/beta/issues/10', verdict: 'valid', candidate_files: ['b.js'], blocked_by: [],
    },
    {
      repo: 'org/beta', number: 77,
      title: 'Done beta issue 77',
      url: 'https://github.com/org/beta/issues/77', verdict: 'done', candidate_files: ['c.js'], blocked_by: [],
    },
  ],
  lanes: multiLanes,
})
const multiPlan = multiPlanDoc.revisions[0].plan
save(join(multiRepoCtx.root, 'slates', multiSlateId, 'plan.json'), multiPlanDoc)
seedRun({
  repoCtx: multiRepoCtx, slateId: multiSlateId, plan: multiPlan, lane: multiLanes[0],
  stage: 'integration', pr: { number: 5, url: 'https://github.com/org/alpha/pull/5' },
  status: { state: 'working', stage: 'integration', round: 0 },
})
seedRun({
  repoCtx: multiRepoCtx, slateId: multiSlateId, plan: multiPlan, lane: multiLanes[1],
  stage: 'integration', pr: { number: 5, url: 'https://github.com/org/beta/pull/5' },
  status: { state: 'blocked', stage: 'integration', round: 0, summary: 'See <img src=x> [bad](https://evil.example) and org/alpha#10' },
})
const multiBoard = renderStatusBoard({ slateId: multiSlateId, repoRoot: multiRepoCtx.repo, now: '2026-12-20T10:00:00Z' })
// r2-10: Lane and PR cells are repository-qualified
assert.match(multiBoard, /\| org\/alpha#10 Follow #77 and long descriptive suffix before… \| unknown \| 🧩 integration unknown \| ●●●●●◉ \| org\/alpha#5 \|/)
assert.match(multiBoard, /\| org\/beta#10 \\\[a\\\]\\\(x\\\) \\!\\\[i\\\]\\\(y\\\) &lt;b&gt;z&lt;\/b&gt; \\\| \\\*em\\\* \| unknown \| 🧩 integration unknown \| ●●●●●◉ \| org\/beta#5 \|/)
// r2-4: bare #77 in org/alpha row resolves ONLY in org/alpha, never org/beta#77
assert.match(multiBoard, /Issue org\/alpha#77: https:\/\/github\.com\/org\/alpha\/issues\/77/)
assert.doesNotMatch(multiBoard, /Issue org\/beta#77:/)
// r2-12: truncated title prints no partial #77890, while Links holds full #77890
assert.doesNotMatch(multiBoard, /#7789?…/)
assert.match(multiBoard, /Issue org\/alpha#77890: https:\/\/github\.com\/org\/alpha\/issues\/77890/)
// r2-11: untrusted Markdown & angle brackets escaped in titles; a summary stands in the card's fence, where they are plain text
assert.doesNotMatch(multiBoard.replace(/```\w+\n[\s\S]*?\n```/g, ''), /<b>|<img src=x>|\[a\]\(|\[bad\]\(/)
assert.deepEqual(cardsOnBoard(multiBoard).map(({ title, said }) => [title, said]), [['BLOCKED · org/beta#10 [a](x) ![i](y) <b>z</b> | *em*', 'See <img src=x> [bad](https://evil.example) and org/alpha#10 in integration, since 10:00 UTC']])
pass('multi-repo qualification (r2-10), bare-ref row-repo invariant (r2-4), untruncated links with no partial ref (r2-12), and untrusted escaping (r2-11)')

// ---------------------------------------------------------------------------
// 9. Projection direct render parity & SKILL.md reduced-board contract
// ---------------------------------------------------------------------------
assert.equal(renderBoardFromProjection(mainProj), mainBoard)
const skillText = readFileSync(join(sourceRoot, 'ai/skills/universal/orchestrate/SKILL.md'), 'utf8')
const statusBoardSection = skillText.split('### Status board')[1]?.split('\n\nResolve the shared run directory')[0] ?? ''
assert.match(statusBoardSection, /assets\/status-board\.mjs/)
assert.match(statusBoardSection, /dev-flow-monitor\.sh resume/)
assert.match(statusBoardSection, /status_board_cadence_minutes/)
assert.doesNotMatch(statusBoardSection, /--style|cards-only|table-only/i)
assert.match(statusBoardSection, /Attention cards — one drawn box for each lane/)
// The texts that two criteria of harmon-devkit#2527 ask for: how the board is posted on time, where the teardown report
// of a retired lane goes, and that the guide names the board as a reader of the cadence setting.
assert.match(statusBoardSection, /cadence is shorter than\s+the watcher's `--heartbeat-minutes`/)
assert.match(skillText.split('## Lane teardown')[1] ?? '', /teardown report as the orchestrator's own message/)
assert.match(readFileSync(join(sourceRoot, 'docs/guides/devflow.md'), 'utf8'), /`\/orchestrate` skill also reads\s+`status_board_cadence_minutes` for the cadence of its status board/)
pass('projection parity and orchestrate SKILL.md contract verified')

// ---------------------------------------------------------------------------
// 10. After the watcher saw a pull request end, a fix request on a promoted lane,
//     and a received round nobody adjudicated yet (main fixture, changed in place)
// ---------------------------------------------------------------------------
const endedRows = (...rows) => save(join(mainRepo.root, 'slates', mainSlateId, 'lane-watch.state'), rows.map(([number, state]) => `TERMINAL\tacme/demo#${number}\t${state}:${mainRepo.baseHead}\t\n`).join(''))
const boardNow = () => renderStatusBoard({ slateId: mainSlateId, repoRoot: mainRepo.repo, now: mainNow })
const undecidedPass = readJson(join(schemaFixtures, 'result.integrator.schema/valid/verdict-findings.json'))
undecidedPass.run.run_id = 'run-102'
undecidedPass.head = undecidedPass.payload.codex_cycle.head = undecidedPass.payload.codex_cycle.accepted.reviewed_commit = mainRepo.baseHead
save(join(mainRepo.root, 'runs/run-102/passes/integration-r1-integrator.json'), undecidedPass)
endedRows([303, 'MERGED'], [306, 'CLOSED'], [307, 'CLOSED'])
const endedBoard = boardNow()
assert.match(endedBoard, /\| #102 .* \| none · 1 undecided \| await lane \(live check\) \|/)
assert.match(endedBoard, /\| #103 .* \| #303 merged \| .* \| record the merge in the plan \|/)
assert.doesNotMatch(endedBoard, /promoted PR #303/, 'a merged pull request needs no promotion check')
assert.match(endedBoard, /\| #106 .* \| #306 closed \| .* \| maintainer decides on the closed PR \|/)
assert.match(endedBoard, /\| #107 .* \| #307 closed \| .* \| maintainer decides on the closed PR \|/)
for (const [number, issue] of [[306, 106], [307, 107]]) assert.match(endedBoard, new RegExp(`closed PR #${number} \\(#${issue}\\): closed without a merge.* — https://github\\.com/acme/demo/pull/${number}`))
assert.match(endedBoard, /in-flight 3\/4 recorded/, 'only the three working lanes are still in flight')
// The undecided count is itself a fact: when it cannot be read, the cell does not read as none.
save(join(mainRepo.root, 'runs/run-102/passes/integration-r1-integrator.json'), '{cut')
// A fix request waits for a promoted lane whose last run is long over.
const requested = structuredClone(mainPlanDoc)
requested.revisions[0].plan.retained_lanes[0].state = 'pending'
// Issue 106 comes first now, but it waits: nobody has seen the promoted pull request go back to a draft.
requested.revisions[0].plan.merge_queue.reverse()
const { seq: requestSeq, at: requestAt, reason: requestReason, plan: requestPlan } = requested.revisions[0]
requested.revisions[0].digest = chainDigest({ seq: requestSeq, at: requestAt, reason: requestReason, plan: requestPlan }, 'genesis')
save(join(mainRepo.root, 'slates', mainSlateId, 'plan.json'), requested)
endedRows()
const fixBoard = boardNow()
assert.match(fixBoard, /\| #102 .* \| none · unknown undecided \|/)
// The open findings cannot be read, but a received one nobody decided is known: the cell says both.
const unreadFindings = structuredClone(mainProj)
Object.assign(unreadFindings.lanes.find(lane => lane.lane === 'lane-102').facts, { findings: { status: 'missing', source: 'fixture', reason: 'fixture' }, undecided: { count: 2, source: 'fixture' } })
assert.match(renderBoardFromProjection(unreadFindings), /\| #102 .* \| unknown · 2 undecided \|/)
assert.match(fixBoard, /\| #103 Ship promoted PR \| unknown \| 🔧 fix pending \| .* \| #303 \| .* \| reactivate for the fix \|/)
assert.match(fixBoard, /\| #106 .* \| 📦 parked \| .* \| wait in the merge queue \|/)
for (const board of [mainBoard, fixBoard]) assert.doesNotMatch(board, /first in the queue/, 'another pull request is out of draft')
assert.match(fixBoard, /pending fix \(#103\): retained lane awaits reactivation/)
assert.doesNotMatch(fixBoard, /ended \(ready-for-review\)|promoted PR #303/)
// The plan still holds that request, but its pull request ended: the board names the one thing left to do.
for (const [state, next] of [['MERGED', 'record the merge in the plan'], ['CLOSED', 'maintainer decides on the closed PR']]) {
  endedRows([303, state])
  const board = boardNow()
  assert.match(board, new RegExp(`\\| #103 .* \\| 🏁 promoted \\| .* \\| #303 ${state.toLowerCase()} \\| .* \\| ${next} \\|`))
  assert.doesNotMatch(board, /fix pending|awaits reactivation|reactivate for the fix|promoted PR #303|ended \(ready-for-review\)/, state)
  assert.equal(board.includes('closed PR #303 (#103)'), state === 'CLOSED')
  // Now it is the turn of issue 106, in the table and under Needs you.
  assert.match(board, /\| #106 .* \| 📦 parked \| .* \| its turn in the merge queue \(live handoff check\) \|/)
  const needsYou = board.split('Needs you')[1].split('\n').filter(line => !line.includes('closed PR')).join('\n')
  assert.match(needsYou, /first in the queue PR #306 \(#106\): catch up if behind, live handoff check, then promote — https:\/\/github\.com\/acme\/demo\/pull\/306/)
  assert.doesNotMatch(needsYou, /\bmerge\b/i)
}
// An open action comes before the fix, although the run ended long ago.
endedRows()
save(join(mainRepo.root, 'runs/run-103/monitor.json'), { version: 1, cursor: null, actions: [{ event: 'push-9', action: 'push', state: 'reserved', expected_head: mainRepo.baseHead }] })
// The first lane in the queue has a question: that comes before its turn, and nothing says "then promote" above it.
const queueStatus = join(mainRepo.root, 'runs/run-106/lane-status-a1.json')
save(queueStatus, { ...readJson(queueStatus), state: 'decision-request', request_id: 'DR-6' })
const reservedBoard = boardNow()
assert.match(reservedBoard, /\| #106 .* \| 📦 parked \| .* \| answer DR-6 \(live check\) \|/)
assert.match(cardsOnBoard(reservedBoard).find(card => card.title.startsWith('QUESTION · #106 ')).said, /^DR-6: fixture handoff in integration, since /)
assert.doesNotMatch(reservedBoard, /first in the queue|then promote/)
assert.match(reservedBoard, /\| #103 .* \| 🔧 fix pending \| .* \| reconcile reservation \(live check\) \|/)
assert.match(reservedBoard, /unreconciled reservation \(#103\): push-9/)
// An ended run whose pull request was merged asks for the merge record only; cycles spent before the cap became 0 still show.
const altered = structuredClone(mainProj)
altered.lanes.find(lane => lane.lane === 'lane-104').checkpoint.next.action = 'record-merge'
altered.lanes.find(lane => lane.lane === 'lane-102').checkpoint.budgets.integration = { charged: 1, exempt: 0, cap: 0, authorized_ceiling: 0, remaining: 0, at_cap: null }
// A P1 nobody could adjudicate is as red as any other, and a cancelled workflow says what is left to do.
altered.lanes.find(lane => lane.lane === 'lane-102').facts.findings.reported_only = { P0: 0, P1: 1, P2: 0, P3: 0 }
const cancelled = altered.lanes.find(lane => lane.lane === 'lane-101').checkpoint
cancelled.next.action = 'close-abandoned'
cancelled.conditions = [{ kind: 'workflow-cancelled', directive: 1 }]
cancelled.status_reliable = false
const alteredBoard = renderBoardFromProjection(altered)
assert.match(alteredBoard, /\| #102 .* \| 🔴 1 P1 reported \|/)
assert.match(alteredBoard, /\| #101 .* \| close the run as abandoned \|/)
assert.match(alteredBoard, /live check required \(#101\): workflow-cancelled/)
assert.match(mainBoard, /ended \(capped\) \(#104\): check outcome/)
assert.doesNotMatch(alteredBoard, /ended \(capped\) \(#104\): check outcome/)
assert.match(alteredBoard, /\| #102 .* \| 🧩 integration · 1\/0 cycles \|/)
pass('ended pull requests, a fix request on a promoted lane, and an undecided round say what comes next')

// ---------------------------------------------------------------------------
// 11. Attention cards and watcher health (harmon-devkit#2526). The watcher's rows are written by the real
//     lane-watch.sh, with herdr, gh and the clock stubbed; every other record by the builders above.
// ---------------------------------------------------------------------------
const cardLanes = Object.fromEntries([
  ['stalled', 701], ['prompted', 702], ['asking', 703], ['blocked', 704], ['capped', 705], ['late', 706], ['paused', 707], ['parked', 708], ['promoted', 709],
  ['otherBranch', 710], ['earlierRun', 711], ['quiet', 712], ['cycles', 713], ['failedRound', 714],
].map(([name, issue]) => [name, { lane: `lane-${issue}`, issue, branch: `feat/${issue}`, run_id: `run-${issue}`, fence: [`${issue}.js`], expansions: [] }]))
const cardRepo = createRepo('card-slate', ['main', ...Object.values(cardLanes).map(lane => lane.branch)])
const cardSlateId = 'slate-cards'
const retainedCards = ['parked', 'promoted']
const deliveredCards = { parked: 808, promoted: 809, cycles: 813 }
// The slate with these lanes only. Each projection reads every lane it carries, so the cases below keep to those they need.
const planCards = names => {
  const doc = makePlanDoc({
    slateId: cardSlateId, at: '2026-12-20T09:00:00Z', baseSha: cardRepo.baseHead, repo: 'acme/cards', caps: { challenge: 2, integration: 1 },
    issues: names.map(name => ({ number: cardLanes[name].issue, title: `Card ${name}`, url: `https://github.com/acme/cards/issues/${cardLanes[name].issue}`,
      verdict: retainedCards.includes(name) ? 'handed-off' : 'valid', candidate_files: cardLanes[name].fence, blocked_by: [], ...(deliveredCards[name] ? { pr: deliveredCards[name] } : {}) })),
    lanes: names.filter(name => !retainedCards.includes(name)).map(name => cardLanes[name]),
    mergeQueue: names.filter(name => retainedCards.includes(name)).map(name => ({ issue: cardLanes[name].issue, pr: deliveredCards[name] })),
    retainedLanes: names.filter(name => retainedCards.includes(name)).map(name => ({ lane: cardLanes[name], state: 'idle' })),
  })
  const [revision] = doc.revisions
  for (const entry of revision.plan.retained_lanes ?? []) entry.policy = revision.plan.policy
  revision.digest = chainDigest({ seq: revision.seq, at: revision.at, reason: revision.reason, plan: revision.plan }, 'genesis')
  save(join(cardRepo.root, 'slates', cardSlateId, 'plan.json'), doc)
  return revision.plan
}
const cardPlan = planCards(Object.keys(cardLanes))
const hostile = 'needs a hand with #42 ``` \u{1F6A8}\u{1F1E9}\u{1F1EA} 1\u{FE0F}\u{20E3} \u{202E}\u{7}~~~ ' + 'and more '.repeat(30)
const working = { state: 'working', stage: 'implement', round: 0 }
const seedCard = (name, options = {}) => seedRun({ repoCtx: cardRepo, slateId: cardSlateId, plan: cardPlan, lane: cardLanes[name], stage: 'implement', status: working,
  ...(deliveredCards[name] ? { stage: 'integration', status: { state: 'handoff', stage: 'integration', round: 0 }, pr: { number: deliveredCards[name], url: `https://github.com/acme/cards/pull/${deliveredCards[name]}` } } : {}), ...options })
for (const name of ['stalled', 'prompted', 'paused', 'parked', 'otherBranch', 'earlierRun', 'quiet']) seedCard(name)
// Its brief is older than the plan's caps, which does not make its question go away.
seedCard('asking', { status: { state: 'decision-request', request_id: 'DR-703', stage: 'implement', round: 0, summary: 'Push "it" \\ ``` #43 or\u{7} wait?' }, mutateBrief: envelope => { envelope.caps = { ...envelope.caps, challenge: 9 } } })
seedCard('blocked', { status: { state: 'blocked', stage: 'implement', round: 0, summary: hostile } })
seedCard('capped', { stage: 'challenge', status: { state: 'working', stage: 'challenge', round: 2 }, adjudicated: { challenge: 2 }, findings: { 'challenge-r2': [['P1', 'fix'], ['P2', 'fix']] } })
seedCard('late', { startedAt: '2026-10-20T09:00:00Z' })
seedCard('cycles', { spend: { charged: 1, exempt: 0 }, adjudicated: { integration: 1 }, findings: { 'integration-r1': [['P0', 'fix']] }, status: { state: 'working', stage: 'integration', round: 1 } })
const failedRound = seedCard('failedRound', { stage: 'challenge', status: { state: 'working', stage: 'challenge', round: 2 }, adjudicated: { challenge: 1 }, findings: { 'challenge-r1': [['P1', 'fix']] } })
save(join(failedRound.runDir, 'policy.json'), { stages: { challenge: { finders: ['codex-adversarial'] } } })
save(join(failedRound.runDir, 'run.json'), { ...readJson(join(failedRound.runDir, 'run.json')), slot_failures: [{ stage: 'challenge', round: 2, slot: 'codex-adversarial', reason: 'finder_unavailable' }] })
// Promoted, and its pointer retired as `promote` does.
const promotedCard = seedCard('promoted', { outcome: 'ready-for-review', promotion: { head: cardRepo.baseHead, promoted_at: '2026-12-20T09:35:00Z', gate_fingerprint: 'fp-809' } })
rmSync(promotedCard.pointer)

const cardBin = join(temporary, 'card-bin')
const cardPanes = join(temporary, 'card-panes')
const executable = (name, body) => { save(join(cardBin, name), `#!/bin/sh\n${body}\n`); chmodSync(join(cardBin, name), 0o755) }
executable('date', `[ "$*" = '-u +%s' ] && exec cat '${cardPanes}/clock'\nexec '${execFileSync('sh', ['-c', 'command -v date'], { encoding: 'utf8' }).trim()}' "$@"`)
// Pull request 809 is open and complete to read; whether it is a draft is for each case to say.
const readable = json => `echo '${JSON.stringify(json)}'`
executable('gh', `case "$*" in 'pr list '* | 'api --paginate'*) echo '[]' ;;
  'pr view 809 '*baseRefName*) ${readable({ baseRefName: 'main', headRefOid: cardRepo.baseHead })} ;;
  'pr view 809 '*) echo '{"number":809,"state":"OPEN","headRefOid":"${cardRepo.baseHead}","isDraft":'"$(cat '${cardPanes}/draft')"'}' ;;
  'api graphql '*) ${readable([{ data: { repository: { pullRequest: { headRefOid: cardRepo.baseHead, reviewThreads: { nodes: [] }, commits: { nodes: [{ commit: { statusCheckRollup: null } }] } } } } }])} ;;
  *'/compare/'*) ${readable({ base_commit: { sha: cardRepo.baseHead }, behind_by: 0 })} ;;
  *) exit 1 ;; esac`)
executable('herdr', `case "$1 $2" in
  'agent list') cat '${cardPanes}/list' ;;
  'agent explain') echo '{"fallback_reason":null}' ;;
  'agent read') cat '${cardPanes}'/"$3" ;;
esac`)
// The agent is never named like its lane; both rows of another run use the same agent and nonce as the lane's own.
const agentOf = name => `herdr-${name.toLowerCase()}`
const specOf = (name, branch = cardLanes[name].branch) => `${agentOf(name)}:${branch}:a1:acme/cards:/nonexistent/report.md:${cardLanes[name].lane}`
const cardSpecs = Object.keys(cardLanes).filter(name => name !== 'promoted').map(name => specOf(name, name === 'otherBranch' ? 'feat/710-before' : undefined))
const stateFile = join(cardRepo.root, 'slates', cardSlateId, 'lane-watch.state')
// The board is posted while the watcher runs: the state as it is between two polls is kept, and what the end leaves beside it.
executable('sleep', `cp '${stateFile}' '${cardPanes}/running'`)
let endedState
const watchAt = (time, { panes = {}, status = {}, options = [], specs = cardSpecs } = {}) => {
  save(join(cardPanes, 'clock'), `${Date.parse(time) / 1000}\n`)
  for (const [name, text] of Object.entries(panes)) save(join(cardPanes, agentOf(name)), `${text}\n`)
  save(join(cardPanes, 'list'), { result: { agents: Object.keys(cardLanes).filter(name => status[name] !== null).map(name => ({ name: agentOf(name), agent_status: status[name] ?? 'working' })) } })
  const ran = spawnSync('bash', [join(assets, 'lane-watch.sh'), '--iterations', '2', '--state-file', stateFile, '--registry', join(cardRepo.repo, 'agent-registry.json'), ...options, '2099-01-01T00:00:00Z', ...specs],
    { cwd: tools, encoding: 'utf8', env: { ...process.env, PATH: `${cardBin}:${process.env.PATH}` } })
  assert.equal(ran.status, 0, ran.stderr)
  endedState = readFileSync(stateFile, 'utf8')
  save(stateFile, readFileSync(join(cardPanes, 'running'), 'utf8'))
  return ran.stdout
}
const cardsAt = now => {
  const projection = loadSlateProjection({ slateId: cardSlateId, repoRoot: cardRepo.repo, now })
  assert.deepEqual(projection.blockers.map(entry => `${entry.lane}: ${entry.reason}`), [])
  return { projection, board: renderBoardFromProjection(projection), kinds: projection.checkpoint.cards.map(card => `${card.kind} ${card.lane}`) }
}
const allNames = Object.keys(cardLanes)
// An earlier run had the same agent, branch and nonce as this lane's: its pane last changed before this run started at 09:00.
watchAt('2026-12-20T08:55:00Z', { panes: { earlierRun: 'earlierRun at work' }, specs: [specOf('earlierRun')] })
assert.match(watchAt('2026-12-20T10:00:00Z', { status: { prompted: 'blocked' }, panes: { ...Object.fromEntries(allNames.map(name => [name, `${name} at work`])), prompted: 'Do you want to proceed?' } }), /STALL herdr-earlierrun: no pane change for 65m/)
// Everybody whose pane may stall keeps it unchanged, three of them because they wait for an answer; the others move on.
const still = ['stalled', 'parked', 'otherBranch', 'asking', 'blocked', 'prompted']
const events = watchAt('2026-12-20T10:11:00Z', { status: { prompted: 'blocked' }, panes: { ...Object.fromEntries(allNames.filter(name => ![...still, 'earlierRun'].includes(name)).map(name => [name, `${name} moved on`])), paused: 'Usage limit reached' } })
for (const name of still) assert.ok(events.includes(`STALL ${agentOf(name)}: no pane change for 11m`), `the watcher flagged ${name}`)
const beforeCards = snapshotTree(cardRepo.root)
const { projection: cardProjection, board: cardBoard, kinds: cardKinds } = cardsAt('2026-12-20T10:12:00Z')
assert.deepEqual(snapshotTree(cardRepo.root), beforeCards, 'the cards are read-only')
// One card for each condition and for nothing else: not for a parked or a promoted lane, not for the rows of another
// run, and no stall beside a question or a block.
assert.deepEqual(cardKinds, ['blocked lane-704', 'question lane-702', 'question lane-703', 'findings-at-cap lane-705', 'findings-at-cap lane-713', 'findings-at-cap lane-714',
  'past-deadline lane-706', 'stalled lane-701', 'usage-paused lane-707'])
for (const card of cardProjection.checkpoint.cards) assert.ok(card.source, `${card.kind} names no source`)
const paneOf = (projection, name) => projection.lanes.find(entry => entry.lane === cardLanes[name].lane).facts.pane
assert.deepEqual([paneOf(cardProjection, 'parked').agent, paneOf(cardProjection, 'parked').stalled.threshold_minutes], ['herdr-parked', 10], 'the flag of the parked lane is raised')
assert.match(paneOf(cardProjection, 'otherBranch').reason, /observes 0 panes for this attempt/)
assert.match(paneOf(cardProjection, 'earlierRun').reason, /before this run started/)
const cardParts = partsOf(cardBoard)
assert.match(cardParts[0], / · watcher healthy \(last heartbeat 12m ago\), pane not watched: lane-710, lane-711\n/)
// One box for a lane, in its own fence between the table and the links, by urgency; what each says and asks for.
assert.deepEqual(cardParts.map(part => part.includes('╭─') ? 'card' : part.slice(0, 5)), ['```te', '| Lan', ...Array(9).fill('card'), 'Links', 'Needs'])
const toMore = 'decide: more rounds, split, or stop'
assert.deepEqual(cardsOnBoard(cardBoard).map(({ fence, title, said, step }) => [fence, title, said, step]), [
  // The whole reason, wrapped: 30 times "and more", however long it is.
  ['diff', 'BLOCKED · #704 Card blocked', `needs a hand with #42 1 ~~~${' and more'.repeat(30)} in implement, since 10:00 UTC`, 'answer the lane (live check)'],
  ['json', 'QUESTION · #702 Card prompted', 'its pane waits for input since 10:00 UTC', 'answer the prompt in its pane'],
  ['json', 'QUESTION · #703 Card asking', "DR-703: Push 'it' / #43 or wait? in implement, since 10:00 UTC", 'answer DR-703 (live check)'],
  ['diff', 'OPEN AT CAP · #705 Card capped', '1 P1 open in challenge, cap reached at 2 of 2 rounds', toMore],
  ['diff', 'OPEN AT CAP · #713 Card cycles', '1 P0 open in integration, cap reached at 1 of 1 cycles', toMore],
  ['diff', 'OPEN AT CAP · #714 Card failedRound', '1 P1 open in challenge, cap reached at 2 of 2 rounds', toMore],
  ['diff', 'PAST DEADLINE · #706 Card late', `deadline 2026-10-20 17:00 UTC passed (limit ${cardPlan.policy.caps.wall_clock_min}m)`, 'decide: more time, or stop'],
  ['glsl', 'STALLED · #701 Card stalled', 'no pane change for 12m (limit 10m)', 'one nudge, then relaunch from the brief'],
  ['glsl', 'USAGE PAUSED · #707 Card paused', 'the usage limit of its model is reached', 'wait for the limit to reset, or decide on another model'],
])
// Needs you points to each card once, with the URL, and says nothing of it again.
const cardRest = cardParts.at(-1)
assert.doesNotMatch(cardRest, /DR-703|question \(|blocked \(|needs a hand|wall-clock-expired|budget-exhausted|not known/)
for (const issue of [701, 702, 703, 704, 705, 706, 707, 713, 714]) assert.equal(cardRest.split('\n').filter(line => new RegExp(`^- see the card \\(#${issue}\\) — https://github\\.com/acme/cards/(issues/${issue}|pull/8${issue % 100})$`).test(line)).length, 1, `${issue}`)
// The edge holds whatever stands in a title, a model or a reason, and with every condition a lane can have at once.
const drawnWith = change => {
  const altered = structuredClone(cardProjection)
  change(altered.lanes.find(entry => entry.lane === 'lane-704'), altered.checkpoint)
  return cardsOnBoard(renderBoardFromProjection(altered)).find(card => card.said.includes('needs a hand') || card.title.includes('704'))
}
const titled = (title, model) => drawnWith(lane => { lane.issue.title = title; lane.facts.model = { model } })
assert.deepEqual([titled('漢字 テスト for the docs', 'claude-opus-5-6')].map(({ title, model }) => [title, model]), [['BLOCKED · #704 ?? ??? for the docs', 'claude-opus-5-6']])
assert.deepEqual([titled(`(a scope): ${'long words '.repeat(20)}`, 'claude-opus-5-6')].map(({ title, model }) => [title, model]), [['BLOCKED · #704 long words long words long words…', 'claude-opus-5-6']])
assert.equal(titled('Cafe\u{301} \u{FF21}\u{FF22} &copy; &#27 \u{1F6A8} \u{5D0}', 'gpt-6').title, 'BLOCKED · #704 Café AB & copy; & #27 ?')
assert.equal(titled('x'.repeat(200), undefined).model, null)
assert.deepEqual([titled('Short', 'm'.repeat(90))].map(({ title, model }) => [title, model]), [['BLOCKED · #704 Short', null]])
// A quote or a backslash would end the colour of a question, so they are swapped there; the other cards keep the text as it is.
const quoted = structuredClone(cardProjection)
for (const name of ['lane-701', 'lane-703', 'lane-704']) quoted.lanes.find(entry => entry.lane === name).issue.title = 'The lane\'s "own" C:\\ map'
assert.deepEqual(cardsOnBoard(renderBoardFromProjection(quoted)).map(card => card.title).filter(title => title.includes('own')), [
  'BLOCKED · #704 The lane\'s "own" C:\\ map', "QUESTION · #703 The lane's 'own' C:/ map", 'STALLED · #701 The lane\'s "own" C:\\ map'])
// An open reservation comes before any answer, and a stall changes nothing but waiting: the card and the cell say so.
const boardWith = (name, action, conditions = []) => {
  const altered = structuredClone(cardProjection)
  const { checkpoint } = altered.lanes.find(entry => entry.lane === name)
  checkpoint.next.action = action
  checkpoint.conditions.push(...conditions)
  checkpoint.status_reliable &&= action !== 'verify-live-state' && conditions.length === 0
  return renderBoardFromProjection(altered)
}
const stepWith = (name, ...change) => cardsOnBoard(boardWith(name, ...change)).find(card => card.title.includes(name.slice(5))).step
assert.equal(stepWith('lane-704', 'reconcile-reservation'), 'reconcile reservation (live check)')
assert.equal(stepWith('lane-701', 'run-integration'), 'run integration (live check)')
// Neither a stall nor a usage pause stands before a live check, whether the action or a condition asks for it.
for (const name of ['lane-701', 'lane-707']) {
  assert.equal(stepWith(name, 'verify-live-state'), 'verify live state', name)
  assert.equal(stepWith(name, 'await-lane', [{ kind: 'scope-changed', fields: ['caps'] }]), 'verify live state', name)
}
// "Then promote" stands under Needs you only where the turn in the queue is the lane's next step.
assert.equal(stepWith('lane-702', 'take-queue-turn'), 'answer the prompt in its pane')
assert.doesNotMatch(boardWith('lane-702', 'take-queue-turn'), /first in the queue|then promote/)
assert.match(boardWith('lane-701', 'take-queue-turn'), /first in the queue PR .*\(#701\): .*then promote/)
const every = drawnWith((lane, checkpoint) => {
  lane.issue.repo = 'an-owner-with-a-name/a-repository-with-one-too'
  checkpoint.cards = [...checkpoint.cards.filter(card => ['lane-704', 'lane-702'].includes(card.lane)), ...['findings-at-cap', 'past-deadline', 'usage-paused'].map(kind => checkpoint.cards.find(card => card.kind === kind))]
    .map(card => ({ ...card, run_id: 'run-704' }))
})
assert.equal(every.title, 'BLOCKED · QUESTION · OPEN AT CAP · PAST DEADLINE · USAGE PAUSED')
assert.match(every.said, /^an-owner-with-a-name\/a-repository-with-one-too#704 Card blocked needs a hand /)
assert.match(cardBoard, /- Issue #43: https:\/\/github\.com\/acme\/cards\/issues\/43/)
// A spent budget that no card names keeps its line: of another stage, or of the agent runs.
const spent = structuredClone(cardProjection)
spent.lanes.find(entry => entry.lane === 'lane-705').checkpoint.conditions = [{ kind: 'budget-exhausted', stage: 'challenge' }, { kind: 'budget-exhausted', stage: 'agent-runs' }]
assert.match(renderBoardFromProjection(spent), /budget spent \(#705\): agent-runs — /)
assert.match(cardRest, /live check required \(#703\): scope-changed \(caps\)/)
assert.match(cardBoard, /- Issue #42: https:\/\/github\.com\/acme\/cards\/issues\/42/)
assert.match(cardBoard, /\| #709 .* \| 🏁 promoted \| ●●●●●● \| #809 \| .* \| waits for the maintainer's merge \(live check\) \|/)
assert.match(cardRest, /promoted PR #809 \(#709\): live check required — /)
assert.ok(cardProjection.watcher.argv.includes('lane-709:809:retained:acme/cards:pr'), 'the promoted pull request stays watched')
assert.deepEqual(cardProjection.unwatched, [])
// A lane status has no bound, so a text beyond any reason says where its rest is; a word longer than a line is cut in pieces.
const endless = structuredClone(cardProjection)
endless.checkpoint.cards = [{ ...endless.checkpoint.cards[0], summary: `${'x'.repeat(250)} ${'on and '.repeat(400)}` }]
const [endlessCard] = cardsOnBoard(renderBoardFromProjection(endless))
assert.ok(endlessCard.said.startsWith(`${`${'x'.repeat(70)} `.repeat(3)}${'x'.repeat(40)} on and `), endlessCard.said.slice(0, 260))
assert.match(endlessCard.said, / (on|and)… \(the rest is in the lane status file\) in implement, since /)

// Health: two intervals without a heartbeat, a heartbeat of the future, none, an ended watcher, and no file at all.
planCards(['stalled', 'asking', 'paused'])
const statusCards = ['question lane-703']
const everyCard = [...statusCards, 'stalled lane-701', 'usage-paused lane-707']
const written = readFileSync(stateFile, 'utf8')
const healthOf = (now, state = written) => {
  if (state === null) rmSync(stateFile)
  else save(stateFile, state)
  const { board, kinds } = cardsAt(now)
  save(stateFile, written)
  const [, word, age] = / · watcher (\w+)(?: \(last heartbeat (\w+) ago\))?(?:, pane not watched: [^\n]+)?\n/.exec(board)
  assert.equal(board.includes('pane-prompt cards are not known'), word !== 'healthy')
  return [`${word}${age ? ` (${age})` : ''}`, kinds]
}
const without = kind => written.split('\n').filter(line => !line.startsWith(`${kind}\t`)).join('\n')
assert.deepEqual(healthOf('2026-12-20T10:29:59Z'), ['healthy (29m)', everyCard])
assert.deepEqual(healthOf('2026-12-20T10:30:00Z'), ['stale (30m)', statusCards])
assert.deepEqual(healthOf('2026-12-20T10:12:00Z', without('HEARTBEAT')), ['unknown', statusCards])
assert.deepEqual(healthOf('2026-12-20T10:12:00Z', endedState), ['unknown (12m)', statusCards])
assert.deepEqual(healthOf('2026-12-20T10:12:00Z', without('ATTEMPT')), ['healthy (12m)', statusCards])
assert.deepEqual(healthOf('2026-12-20T10:12:00Z', null), ['unknown', statusCards])
assert.deepEqual(healthOf('2026-12-20T09:59:59Z')[0], 'unknown')
// A file that was cut gives fewer cards, and never another one.
for (const row of [`PROGRESS\t${agentOf('stalled')}`, 'CADENCE\trun']) {
  const end = written.indexOf('\n', written.indexOf(row))
  assert.ok(written.includes(row))
  for (const cut of [end, end - 1]) assert.deepEqual(healthOf('2026-12-20T10:12:00Z', written.slice(0, cut))[1], statusCards, `${row} cut at ${cut}`)
}

// Another threshold on the next arm: the card keeps the one that raised the flag. A request beside a prompt is one card.
watchAt('2026-12-20T10:13:00Z', { status: { prompted: 'blocked', asking: 'blocked' }, panes: { paused: 'at work again', asking: 'Do you want to proceed?' }, options: ['--stall-minutes', '60', '--heartbeat-minutes', '0'] })
const rearmed = cardsAt('2026-12-20T10:13:00Z')
assert.deepEqual(rearmed.kinds, everyCard.slice(0, -1))
// A heartbeat with every poll counts as one of a minute.
assert.match(rearmed.board, / · watcher healthy \(last heartbeat 0m ago\)\n/)
assert.deepEqual(healthOf('2026-12-20T10:15:00Z', readFileSync(stateFile, 'utf8')), ['stale (2m)', statusCards])
assert.deepEqual(cardsOnBoard(rearmed.board).map(card => card.said), ["DR-703: Push 'it' / #43 or wait? in implement, since 10:00 UTC its pane waits for input as well", 'no pane change for 13m (limit 10m)'])
// The pane is gone, or only GitHub is watched from now on: what the watcher saw in it before is no state of the lane.
watchAt('2026-12-20T10:14:00Z', { status: { stalled: null } })
assert.match(paneOf(cardsAt('2026-12-20T10:14:00Z').projection, 'stalled').reason, /agent herdr-stalled is gone/)
const cloudSpecs = ['stalled', 'asking', 'paused'].map(name => `${cardLanes[name].lane}:${cardLanes[name].branch}:a1:acme/cards:cloud`)
watchAt('2026-12-20T10:15:00Z', { specs: cloudSpecs })
const unobserved = cardsAt('2026-12-20T10:15:00Z')
assert.deepEqual(unobserved.kinds, statusCards)
assert.match(paneOf(unobserved.projection, 'asking').reason, /observes 0 panes for this attempt/)
// Its pane is watched again, still unchanged: the stall that was flagged before is back, with the limit of this arm.
assert.doesNotMatch(watchAt('2026-12-20T10:16:00Z', { options: ['--stall-minutes', '15'] }), /STALL herdr-stalled/)
const observed = cardsAt('2026-12-20T10:16:00Z')
assert.deepEqual(observed.kinds, [...statusCards, 'stalled lane-701'])
assert.equal(cardsOnBoard(observed.board).at(-1).said, 'no pane change for 16m (limit 15m)')
// #2592. Start from the printed command and an empty state, without any manually supplied spec.
const surfacePath = name => join(cardRepo.root, 'slates', cardSlateId, 'orchestrator', cardLanes[name].run_id, 'a1', 'surface.json')
const surface = name => {
  const { lane, run_id, branch, issue } = cardLanes[name]
  return { lane, run_id, branch, slate: cardSlateId, repo: 'acme/cards', nonce: 'a1', agent: agentOf(name),
    workspace: 'w1', tab: `w1:t${issue}`, pane: `w1:p${issue}` }
}
const launchNames = ['stalled', 'prompted', 'paused']
for (const name of launchNames) save(surfacePath(name), surface(name))
const agents = launchNames.map(name => ({ name: agentOf(name), pane_id: surface(name).pane, agent_status: name === 'prompted' ? 'blocked' : 'working' }))
const herdrCalls = join(cardPanes, 'calls')
const githubCalls = join(cardPanes, 'github')
executable('herdr', `echo "$*" >> '${herdrCalls}'
case "$1 $2" in
  'agent list') cat '${cardPanes}/list' && test ! -e '${cardPanes}/failed' ;;
  'agent explain') echo '{"fallback_reason":null}' ;;
  'agent read') cat '${cardPanes}'/"$3" ;;
  *) exit 1 ;;
esac`)
const previousGh = readFileSync(join(cardBin, 'gh'), 'utf8')
executable('gh', `echo "$*" >> '${githubCalls}'
case "$*" in *--include*) printf 'HTTP/2 404\\n\\n{}\\n'; exit 0 ;; esac
${previousGh}`)
const atMinute = minute => `2026-12-20T11:${String(minute).padStart(2, '0')}:00Z`
const printedPoll = (minute, listing, command = cardsAt(atMinute(minute)).projection.watcher) => {
  save(join(cardPanes, 'clock'), String(Date.parse(atMinute(minute)) / 1000))
  save(join(cardPanes, 'list'), listing === null ? '{cut' : { result: { agents: listing } })
  save(herdrCalls, '')
  save(githubCalls, '')
  rmSync(join(cardPanes, 'running'), { force: true })
  const ran = spawnSync('bash', [command.executable, '--iterations', '2', ...command.argv],
    { cwd: tools, encoding: 'utf8', env: { ...process.env, PATH: cardBin + ':' + process.env.PATH } })
  assert.equal(ran.status, 0, ran.stderr + ran.stdout)
  save(stateFile, readFileSync(join(cardPanes, 'running'), 'utf8'))
  return { ...cardsAt(atMinute(minute)), events: ran.stdout, calls: readFileSync(herdrCalls, 'utf8') }
}
rmSync(stateFile)
planCards([...launchNames, 'quiet'])
const initial = cardsAt(atMinute(0)).projection
assert.ok(initial.watcher.argv.includes('lane-712:feat/712:a1:acme/cards:cloud'))
assert.equal(initial.lanes.find(item => item.lane === 'lane-712').pane_watch.reason, 'no recorded surface')
for (const name of launchNames) {
  const { agent, branch, run_id, pane, lane } = surface(name)
  assert.ok(initial.watcher.argv.includes(`${agent}:${branch}:a1:acme/cards:${cardRepo.root}/runs/${run_id}/lane-report-a1.md:${lane}`))
  assert.ok(initial.watcher.argv.includes(`${lane}=${pane}`))
  save(join(cardPanes, pane), name === 'prompted' ? 'Do you want to proceed?' : 'working')
}
const firstPoll = printedPoll(0, agents, initial.watcher)
assert.match(firstPoll.events, /PROMPT herdr-prompted:/)
assert.match(firstPoll.events, /LANE-STATUS herdr-stalled: seq=1 state=working/)
assert.match(firstPoll.events, /BRANCH lane-712: absent/)
save(join(cardPanes, surface('paused').pane), 'Usage limit reached')
const afterWait = printedPoll(11, agents)
assert.match(afterWait.events, /STALL herdr-stalled: no pane change for 11m/)
assert.match(afterWait.events, /USAGE-PAUSED herdr-paused/)
assert.deepEqual(cardsOnBoard(afterWait.board).map(card => card.title),
  ['QUESTION · #702 Card prompted', 'STALLED · #701 Card stalled', 'USAGE PAUSED · #707 Card paused'])
assert.match(afterWait.board, /watcher healthy .*pane not watched: lane-712\n/)
const knownState = readFileSync(stateFile, 'utf8')
const [stalledAgent, promptAgent, pausedAgent] = agents
const pausedSurface = surface('paused')
const regressions = []
const checkPane = (name, run) => {
  save(stateFile, knownState)
  try { run() } catch (error) { regressions.push(name + ': ' + error.message) }
}
const currentRows = () => readFileSync(stateFile, 'utf8')
const paneRows = text => text.split('\n').filter(line => /^(ATTEMPT|AGENT|USAGE|PROMPT|PROGRESS|METADATA|SENTINEL-PANE)\t/.test(line)).sort()
checkPane('reconstruction failed before and after reading the lane', () => {
  const broken = structuredClone(afterWait.projection)
  const quiet = broken.lanes.find(item => item.lane === 'lane-712')
  delete quiet.pane_watch
  broken.blockers = [{ ...quiet, reason: 'brief unavailable' }, { lane: 'lane-900', run_id: 'lost', reason: 'run unavailable' }]
  assert.match(renderBoardFromProjection(broken), /pane not watched: lane-712, lane-900/)
})
checkPane('manual watcher beside a launch record', () => {
  save(stateFile, knownState.replace(/\tw1:p\w+$/gm, ''))
  assert.deepEqual(cardsAt(atMinute(12)).kinds, afterWait.kinds)
})
checkPane('manual row for a different recorded agent', () => {
  save(stateFile, knownState.replace(/\tw1:p\w+$/gm, ''))
  save(surfacePath('paused'), { ...pausedSurface, agent: 'replacement' })
  const seen = cardsAt(atMinute(12))
  save(surfacePath('paused'), pausedSurface)
  assert.deepEqual(seen.kinds, ['question lane-702', 'stalled lane-701'])
  assert.equal(paneOf(seen.projection, 'paused').status, 'missing')
})
save(join(cardPanes, stalledAgent.name), 'working')
const armStall = (minute, bound, limit) => printedPoll(minute, [stalledAgent], {
  executable: initial.watcher.executable,
  argv: ['--state-file', stateFile, '--registry', join(cardRepo.repo, 'agent-registry.json'), '--stall-minutes', String(limit),
    ...(bound ? ['--pane', 'lane-701=w1:p701'] : []), '2099-01-01T00:00:00Z', specOf('stalled')]
})
const assertStall = (poll, bound, threshold) => {
  assert.ok(poll.kinds.includes('stalled lane-701'), poll.board)
  assert.equal(paneOf(poll.projection, 'stalled').stalled.threshold_minutes, threshold)
  assert.deepEqual(currentRows().match(/^ATTEMPT\therdr-stalled\t.*$/m)[0].split('\t').slice(4),
    bound ? [String(threshold), 'w1:p701'] : [String(threshold)])
}
for (const first of [true, false]) for (const second of [true, false]) {
  checkPane('stall across watcher bindings ' + [first, second], () => {
    rmSync(stateFile)
    armStall(0, first, 10)
    const raised = armStall(11, second, 10)
    assert.match(raised.events, /STALL herdr-stalled:/)
    assertStall(raised, second, 10)
    const retained = armStall(12, first, 60)
    assert.doesNotMatch(retained.events, /STALL herdr-stalled:/)
    assertStall(retained, first, 10)
    save(stateFile, currentRows().replace(/^(ATTEMPT\therdr-stalled\t[^\t]+\t[^\t]+\t)10/m, '$1'))
    const waiting = armStall(13, second, 30)
    assert.ok(!waiting.kinds.includes('stalled lane-701'), waiting.board)
    assert.deepEqual(currentRows().match(/^ATTEMPT\therdr-stalled\t.*$/m)[0].split('\t').slice(4),
      second ? ['', 'w1:p701'] : [''])
    const reached = armStall(30, second, 30)
    assert.doesNotMatch(reached.events, /STALL herdr-stalled:/)
    assertStall(reached, second, 30)
  })
}
checkPane('an unreadable pane cannot supply a missing stall threshold', () => {
  save(stateFile, knownState.replace('\t10\tw1:p701\n', '\t\tw1:p701\n'))
  const pane = join(cardPanes, stalledAgent.pane_id)
  rmSync(pane)
  try {
    const failed = armStall(12, true, 10)
    assert.match(failed.calls, /agent read w1:p701 /)
    assert.match(currentRows(), /^PROGRESS\therdr-stalled:a1\t.*\t1$/m)
    assert.match(currentRows(), /^ATTEMPT\therdr-stalled\t.*\t\tw1:p701$/m)
    assert.ok(!failed.kinds.includes('stalled lane-701'))
  } finally {
    save(pane, 'working')
  }
  assertStall(armStall(13, true, 10), true, 10)
})
checkPane('gone for one poll then back with identical text on new panes', () => {
  const gone = printedPoll(12, [stalledAgent])
  assert.equal(gone.events.match(/^AGENT herdr-(paused|prompted): .* -> absent$/gm)?.length, 2)
  const replacements = [promptAgent, pausedAgent].map(agent => ({ ...agent, pane_id: agent.pane_id + 'R' }))
  for (const [index, name] of ['prompted', 'paused'].entries()) {
    const pane = replacements[index].pane_id
    save(surfacePath(name), { ...surface(name), pane })
    save(join(cardPanes, pane), readFileSync(join(cardPanes, surface(name).pane), 'utf8'))
  }
  const returned = printedPoll(13, [stalledAgent, ...replacements])
  for (const name of ['prompted', 'paused']) save(surfacePath(name), surface(name))
  assert.match(returned.events, /AGENT herdr-paused: absent -> working/)
  assert.match(returned.events, /AGENT herdr-prompted: absent -> blocked/)
  assert.match(returned.events, /USAGE-PAUSED herdr-paused/)
  assert.match(returned.events, /PROMPT herdr-prompted:/)
  for (const name of ['prompted', 'paused']) assert.equal(paneOf(returned.projection, name).changed_at, atMinute(13))
  assert.deepEqual(returned.kinds, afterWait.kinds)
})
checkPane('repository case in ATTEMPT', () => {
  save(stateFile, knownState.replaceAll('acme/cards:', 'Acme/Cards:'))
  assert.deepEqual(cardsAt(atMinute(12)).kinds, afterWait.kinds)
})
for (const value of ['no-such-label=w1:p1', 'lane-712=w1:p1', 'lane-701=malformed']) {
  checkPane('reject --pane ' + value, () => {
    const { executable, argv } = initial.watcher
    const result = spawnSync('bash', [executable, '--iterations', '1', '--pane', value, ...argv],
      { cwd: tools, encoding: 'utf8', env: { ...process.env, PATH: cardBin + ':' + process.env.PATH } })
    assert.equal(result.status, 2)
    assert.ok(result.stderr.includes(value), result.stderr)
  })
}
checkPane('one failed list, backoff, then recovery', () => {
  const failed = printedPoll(12, null)
  assert.deepEqual(paneRows(currentRows()), paneRows(knownState))
  assert.deepEqual(failed.kinds, afterWait.kinds)
  assert.doesNotMatch(failed.events, /^(AGENT|STALL|PROMPT|USAGE-PAUSED) /m)
  assert.equal(failed.calls, 'agent list\n')
  const skipped = printedPoll(12, agents)
  assert.equal(skipped.calls, '')
  assert.deepEqual(paneRows(currentRows()), paneRows(knownState))
  assert.deepEqual(printedPoll(13, agents).kinds, afterWait.kinds)
  assert.deepEqual(paneRows(currentRows()), paneRows(knownState))
})
const stamp = minute => Date.parse(atMinute(minute)) / 1000
const snapshot = minute => readFileSync(join(cardPanes, 'state-' + stamp(minute)), 'utf8')
// Keep a blocked lane's PR under observation through each kind of Herdr read failure.
const savedHerdr = readFileSync(join(cardBin, 'herdr'), 'utf8')
const savedGh = readFileSync(join(cardBin, 'gh'), 'utf8')
const nextHead = 'b'.repeat(40)
for (const [endpoint, operation] of [['VISIBLE', 'visible'], ['EXPLAIN', 'explain'], ['RECENT', 'recent-unwrapped']]) {
  checkPane('bound lane survives ' + endpoint + ' failure', () => {
    save(join(cardPanes, 'clock'), String(stamp(12)))
    save(join(cardPanes, 'list'), { result: { agents: [promptAgent] } })
    save(join(cardPanes, 'draft'), 'true')
    executable('herdr', `if [ "\${5:-$2}" = '${operation}' ] && [ "$(cat '${cardPanes}/clock')" -lt ${stamp(24)} ]; then exit 1; fi
${savedHerdr}`)
    executable('gh', `if [ "$(cat '${cardPanes}/clock')" = ${stamp(12)} ]; then
${previousGh}
else
${previousGh.replaceAll(cardRepo.baseHead, nextHead)}
fi`)
    executable('sleep', `cd '${cardPanes}'
if [ "$(cat clock)" = ${stamp(12)} ]; then
  echo ${stamp(23)} > clock
else
  cp '${stateFile}' state-${stamp(23)}
  echo ${stamp(24)} > clock
fi`)
    const run = spawnSync('bash', [initial.watcher.executable, '--iterations', '3', '--state-file', stateFile,
      '--registry', join(cardRepo.repo, 'agent-registry.json'), '--pane', 'lane-702=w1:p702', '--pr', 'lane-702=809',
      '2099-01-01T00:00:00Z', specOf('prompted')],
      { cwd: tools, encoding: 'utf8', env: { ...process.env, PATH: cardBin + ':' + process.env.PATH } })
    assert.equal(run.status, 0, run.stderr + run.stdout)
    assert.ok(run.stdout.includes('PR-WATCHING herdr-prompted: acme/cards#809 head=' + cardRepo.baseHead.slice(0, 8)))
    assert.equal(run.stdout.match(/^OBSERVATION-DEGRADED herdr-prompted: Herdr /gm)?.length, 1)
    assert.match(run.stdout, /PR-WATCHING herdr-prompted: acme\/cards#809 head=bbbbbbbb draft=true/)
    const expired = snapshot(23)
    const episode = 'DEGRADE\therdr-prompted:HERDR-' + endpoint + '\t'
    assert.ok(expired.includes(episode))
    assert.match(expired, /^ATTEMPT\therdr-prompted\t.*\tw1:p702$/m)
    assert.ok(expired.includes('WATCHING\tacme/cards#809\t' + nextHead + ':true'))
    assert.ok(!currentRows().includes(episode))
  })
}
executable('herdr', savedHerdr)
executable('gh', savedGh)
executable('sleep', `cp '${stateFile}' '${cardPanes}/running'`)
let outageEvents
checkPane('window expires once and listing recovers in the same watcher', () => {
  const { executable: file, argv } = initial.watcher
  save(join(cardPanes, 'clock'), String(stamp(12)))
  save(join(cardPanes, 'list'), { result: { agents } })
  save(join(cardPanes, 'failed'), '')
  save(herdrCalls, '')
  executable('sleep', `cd '${cardPanes}'
now=$(cat clock)
cp '${stateFile}' "state-$now"
case "$now" in
  ${stamp(12)}) echo ${stamp(23)} > clock ;;
  ${stamp(23)}) echo ${stamp(23) + 1} > clock ;;
  ${stamp(23) + 1}) echo ${stamp(24)} > clock ;;
  ${stamp(24)}) rm failed; echo ${stamp(25)} > clock ;;
esac`)
  save(join(cardPanes, agentOf('asking')), 'working')
  const run = spawnSync('bash', [file, '--iterations', '6', ...argv, specOf('asking')],
    { cwd: tools, encoding: 'utf8', env: { ...process.env, PATH: cardBin + ':' + process.env.PATH } })
  executable('sleep', `cp '${stateFile}' '${cardPanes}/running'`)
  assert.equal(run.status, 0, run.stderr)
  assert.match(run.stderr, /lane-watch: Herdr agent list observation failed/)
  assert.equal(readFileSync(herdrCalls, 'utf8').split('\n').filter(line => line.startsWith('agent read herdr-asking ')).length, 1)
  outageEvents = run.stdout
  save(stateFile, snapshot(23))
  assert.doesNotMatch(currentRows(), /^ATTEMPT/m)
  assert.match(cardsAt(atMinute(23)).board, /pane not watched: lane-701, lane-702, lane-707, lane-712/)
  save(stateFile, snapshot(25))
  assert.match(currentRows(), /^ATTEMPT\therdr-stalled\t.*w1:p701$/m)
  assert.match(cardsAt(atMinute(25)).board, /pane not watched: lane-712\n/)
  assert.equal(readFileSync(herdrCalls, 'utf8').split('\n').filter(line => line === 'agent list').length, 6)
})
checkPane('same panes retain their episodes after a prolonged outage', () => {
  save(stateFile, snapshot(25))
  const restored = cardsAt(atMinute(25))
  for (const name of launchNames) {
    const before = paneOf(afterWait.projection, name)
    const after = paneOf(restored.projection, name)
    assert.equal(after.changed_at, before.changed_at)
    assert.equal(after.prompt_since, before.prompt_since)
    assert.equal(after.usage_paused, before.usage_paused)
  }
  for (const card of afterWait.kinds) assert.ok(restored.kinds.includes(card), card)
  assert.doesNotMatch(outageEvents, /^(AGENT herdr-(stalled|prompted|paused):|USAGE-PAUSED herdr-paused|STALL herdr-stalled:)/m)
})
checkPane('re-arm immediately at expiry', () => {
  save(stateFile, snapshot(23))
  const restarted = printedPoll(23, agents)
  assert.match(restarted.calls, /^agent list\n/)
  assert.match(restarted.board, /pane not watched: lane-712\n/)
})
checkPane('coverage loss follows the lane-watch event grammar', () => {
  const grammar = spawnSync('bash', ['-eu', '-c',
    'source <(sed -n "/^lane_pattern=/,/^grammar_status=0/p" "$1"); grep -Env "$event_grammar"',
    'grammar', join(sourceRoot, 'scripts/test-lane-watch.sh')], { input: outageEvents, encoding: 'utf8' })
  assert.equal(grammar.status, 1, grammar.stderr + grammar.stdout)
  for (const { name } of agents) {
    assert.equal(outageEvents.split('\n').filter(line => line === `OBSERVATION-DEGRADED ${name}: no usable listing for 11m`).length, 1)
  }
})
for (const entries of [[pausedAgent, { ...pausedAgent, pane_id: 'w1:pY' }], [{ ...pausedAgent, pane_id: undefined }],
  [{ ...pausedAgent, pane_id: 'bad' }], [{ ...pausedAgent, agent_status: null }], [{ ...pausedAgent, pane_id: 'w1:pY', agent_status: 'bad status' }]]) {
  checkPane('unknown entry ' + JSON.stringify(entries), () => {
    const poll = printedPoll(12, [stalledAgent, promptAgent, ...entries])
    assert.deepEqual(poll.kinds, afterWait.kinds)
    assert.doesNotMatch(poll.calls, /agent (?:read|explain) (?:herdr-paused|w1:p707|w1:pY)/)
    assert.match(poll.calls, /agent read w1:p701 /)
    assert.doesNotMatch(poll.events, /AGENT herdr-paused:/)
  })
}
checkPane('replacement clears inherited pane episodes before first read', () => {
  const next = 'w1:pZ'
  save(surfacePath('paused'), { ...pausedSurface, pane: next })
  save(join(cardPanes, next), 'Usage limit reached')
  save(stateFile, knownState + 'SENTINEL-PANE\therdr-paused\tBLOCKED-lane-707-a1\t\n' +
    'DEGRADE\therdr-paused:HERDR-VISIBLE\t1797764400\t1\t1:2000000000\n')
  const replaced = printedPoll(12, [stalledAgent, promptAgent, { ...pausedAgent, pane_id: next }])
  assert.match(replaced.events, /AGENT herdr-paused: init -> working/)
  assert.match(replaced.events, /USAGE-PAUSED herdr-paused/)
  assert.doesNotMatch(currentRows(), /SENTINEL-PANE\therdr-paused|herdr-paused:HERDR-VISIBLE/)
  assert.equal(paneOf(replaced.projection, 'paused').changed_at, atMinute(12))
})
checkPane('a re-opened prompt belongs to the replacement pane', () => {
  const pane = 'w1:pB'
  save(surfacePath('prompted'), { ...surface('prompted'), pane })
  save(join(cardPanes, pane), 'Do you want to proceed?')
  save(surfacePath('paused'), pausedSurface)
  const poll = printedPoll(12, [stalledAgent, { ...promptAgent, pane_id: pane }, pausedAgent])
  assert.match(poll.events, /PROMPT herdr-prompted:/)
  assert.equal(paneOf(poll.projection, 'prompted').prompt_since, atMinute(12))
})
save(surfacePath('prompted'), surface('prompted'))
save(stateFile, knownState)
planCards(['stalled', 'paused', 'quiet'])
// A replacement under the same name cannot inherit the old card, even before the next poll.
save(surfacePath('paused'), { ...pausedSurface, pane: 'w1:pX' })
assert.deepEqual(cardsAt(atMinute(12)).kinds, ['stalled lane-701'])
save(surfacePath('paused'), pausedSurface)
for (const invalid of [[], [{ ...pausedAgent, pane_id: 'w1:pX' }], [{ ...pausedAgent, name: 'other' }]]) {
  save(stateFile, knownState)
  const poll = printedPoll(12, [stalledAgent, ...invalid])
  assert.deepEqual(poll.kinds, ['stalled lane-701'])
  assert.match(poll.calls, /agent read w1:p701 /)
  assert.match(poll.events, /AGENT herdr-paused: working -> absent/)
  assert.doesNotMatch(poll.calls, /agent (?:read|explain) (?!w1:p701 )/)
  assert.match(poll.board, /watcher healthy .*pane not watched: lane-707, lane-712\n/)
  assert.match(readFileSync(githubCalls, 'utf8'), /--head feat\/707/)
}
console.log('Mixed slate board\n' + cardsAt(atMinute(12)).board)
// A failed shared listing confirms no pane. Both local lanes and the cloud neighbour keep GitHub coverage.
save(stateFile, knownState)
const failedList = printedPoll(12, null)
checkPane('failed listing preserves cards', () => assert.deepEqual(failedList.kinds, ['stalled lane-701', 'usage-paused lane-707']))
assert.doesNotMatch(failedList.calls, /agent (?:read|explain)/)
for (const number of [701, 707, 712]) assert.match(readFileSync(githubCalls, 'utf8'), new RegExp('--head feat/' + number))
// Even a complete-looking listing is unusable if the command failed.
save(stateFile, knownState)
save(join(cardPanes, 'failed'), '')
const failedCommand = printedPoll(12, agents)
checkPane('failed command preserves cards', () => assert.deepEqual(failedCommand.kinds, ['stalled lane-701', 'usage-paused lane-707']))
assert.doesNotMatch(failedCommand.calls, /agent (?:read|explain)/)
rmSync(join(cardPanes, 'failed'))
// Reject cross-lane, prior attempt and other slate records, including each half of a collision.
planCards(launchNames)
for (const change of [{ lane: 'lane-702' }, { nonce: 'previous' }, { slate: 'elsewhere' },
  { agent: promptAgent.name }, { pane: promptAgent.pane_id }]) {
  save(stateFile, knownState)
  save(surfacePath('paused'), { ...pausedSurface, ...change })
  const collision = 'agent' in change || 'pane' in change
  const projected = cardsAt(atMinute(13)).projection
  assert.ok(projected.watcher.argv.includes('lane-707:feat/707:a1:acme/cards:cloud'))
  assert.equal(projected.watcher.argv.includes('lane-702:feat/702:a1:acme/cards:cloud'), collision)
  assert.equal(paneOf(projected, 'paused').status, 'missing')
  const poll = printedPoll(13, agents, projected.watcher)
  assert.deepEqual(poll.kinds, collision ? ['stalled lane-701'] : ['question lane-702', 'stalled lane-701'])
  assert.doesNotMatch(poll.calls, /agent (?:read|explain) (?:herdr-paused|w1:p707) /)
}
for (const name of launchNames) rmSync(surfacePath(name))
assert.deepEqual(regressions, [])
executable('gh', previousGh)
pass('resume arms the real watcher for recorded panes only and preserves its neighbours')
// An ended pull request leaves one thing to do, and Next says it.
planCards(['cycles'])
save(stateFile, `TERMINAL\tacme/cards#813\tCLOSED:${cardRepo.baseHead}\t\n`)
assert.deepEqual(cardsAt('2026-12-20T10:15:00Z').kinds, [])
// No other lane names a registry revision: the promoted pull request is listed as unwatched, on the board as well.
planCards(['promoted'])
const unwatched = cardsAt('2026-12-20T10:15:00Z')
assert.deepEqual([unwatched.projection.watcher, unwatched.projection.unwatched.map(entry => [entry.lane, entry.pr.number]), unwatched.kinds], [null, [['lane-709', 809]], []])
assert.match(unwatched.board, /Needs you:\n- promoted PR #809 \(#709\): live check required, in no watcher command — /)
// The watcher read it as a draft, after its promotion at 09:35: it went back, and nobody waits for a merge.
const promotedSpec = ['lane-709:809:retained:acme/cards:pr']
save(join(cardPanes, 'draft'), 'true')
assert.match(watchAt('2026-12-20T10:20:00Z', { specs: promotedSpec }), /PR-WATCHING lane-709: acme\/cards#809 head=[0-9a-f]{8} draft=true/)
const redrafted = cardsAt('2026-12-20T10:20:00Z')
assert.match(redrafted.board, /\| #709 .* \| back in draft \| ●●●●●● \| #809 \| .* \| back in draft \(live check\) \|/)
assert.match(redrafted.board, /Needs you:\n- back in draft PR #809 \(#709\): live check required, in no watcher command — /)
assert.doesNotMatch(redrafted.board, /🏁|promoted PR|merge/)
// Read before the promotion, or in the two minutes after it, when `gh pr ready` may not have run yet: it is promoted,
// and holds up the first lane of the merge queue. One answer for both: they never stand on one board.
const draftRead = readFileSync(stateFile, 'utf8')
const seenAt = time => draftRead.replace(/^(BEHIND-POLL\t[^\t]+\t)[0-9]+/m, (_, row) => `${row}${Date.parse(time) / 1000}`)
planCards(['parked', 'promoted'])
const [itsTurn, waiting] = ['its turn in the merge queue (live handoff check)', 'wait in the merge queue']
for (const [time, stage, next] of [['09:30:00', '🏁 promoted', waiting], ['09:35:06', '🏁 promoted', waiting], ['09:37:00', '🏁 promoted', waiting], ['09:37:01', 'back in draft', itsTurn]]) {
  save(stateFile, seenAt(`2026-12-20T${time}Z`))
  const rows = cardsAt('2026-12-20T10:20:00Z').board.split('\n')
  assert.deepEqual([rows.find(row => row.startsWith('| #709 ')).split(' | ')[2], rows.find(row => row.startsWith('| #708 ')).split(' | ').at(-1)], [stage, `${next} |`], time)
}
planCards(['promoted'])
save(join(cardPanes, 'draft'), 'false')
watchAt('2026-12-20T10:26:00Z', { specs: promotedSpec })
assert.match(cardsAt('2026-12-20T10:26:00Z').board, /\| 🏁 promoted \|/)
// Beside a blocked lane there is no watcher command either, although that lane names a registry revision.
planCards(['promoted', 'stalled'])
save(join(cardRepo.root, 'runs/run-701/lane-status-a1.json'), '{cut')
const withheld = loadSlateProjection({ slateId: cardSlateId, repoRoot: cardRepo.repo, now: '2026-12-20T10:26:00Z' })
assert.deepEqual([withheld.blockers.length, withheld.watcher, withheld.unwatched.map(entry => [entry.lane, entry.reason])], [1, null, [['lane-709', 'the watcher command is withheld while a lane is blocked']]])
// One that was seen merged needs nobody to follow it.
save(stateFile, `TERMINAL\tacme/cards#809\tMERGED:${cardRepo.baseHead}\t\n`)
assert.deepEqual(loadSlateProjection({ slateId: cardSlateId, repoRoot: cardRepo.repo, now: '2026-12-20T10:26:00Z' }).unwatched, [])
pass('attention cards and watcher health come from stated sources, for the current attempt only')

// ---------------------------------------------------------------------------
// 12. The findings deferred from the board's challenge stage: bindings, links, text and a spent budget
// ---------------------------------------------------------------------------
const textRepo = createRepo('text-slate', ['main', ...[901, 902, 903, 904, 905, 906, 907, 908, 909].map(number => `feat/${number}`)])
const textSlateId = 'slate-text'
const control = [7, 27, 0x200b].map(code => String.fromCharCode(code))
const textIssues = [
  [901, 'Follows #951 and Acme/Text#952'], [902, `Bell${control[0]} esc${control[1]}[31m zero${control[2]}width`, { pr: 961 }], [903, 'Bound to another repository'],
  [904, 'Disputed issue number'], [905, 'Asks at the challenge cap', { pr: 952 }], [906, 'Ended with the binding of the plan only', { pr: 966 }], [907, 'Ended with an address of another number'],
  [908, 'Never dispatched, bound in the plan', { pr: 968 }], [909, 'Promoted with an address that is none'],
].map(([number, title, more]) => ({ number, title, url: `https://github.com/acme/text/issues/${number}`, verdict: 'valid', candidate_files: [`${number}.js`], blocked_by: [], ...more }))
const textLanes = textIssues.map(({ number }) => ({ lane: `lane-${number}`, issue: number, branch: `feat/${number}`, run_id: `run-${number}`, fence: [`${number}.js`], expansions: [] }))
const textPlanDoc = makePlanDoc({ slateId: textSlateId, at: '2026-12-20T09:00:00Z', baseSha: textRepo.baseHead, repo: 'acme/text', caps: { challenge: 1 }, issues: textIssues, lanes: textLanes, parallelCap: 8, maxInFlight: 8 })
save(join(textRepo.root, 'slates', textSlateId, 'plan.json'), textPlanDoc)
const seedText = (index, more) => seedRun({ repoCtx: textRepo, slateId: textSlateId, plan: textPlanDoc.revisions[0].plan, lane: textLanes[index], stage: 'integration',
  status: { state: 'working', stage: 'integration', round: 1 }, ...more })
seedText(0, { pr: { number: 950, url: 'https://github.com/acme/text/pull/950' } })
seedText(1, { pr: { number: 951, url: 'https://github.com/acme/text/pull/951' }, pass: { fixture: 'verdict-clean', head: textRepo.baseHead } })
// A whole pull request address of the lane's repository and number, but on another host than the lane's issue.
seedText(2, { pr: { number: 953, url: 'https://evil.example/acme/text/pull/953' } })
// The watcher saw the run's pull request of lane 902 merged; the plan binds another one.
save(join(textRepo.root, 'slates', textSlateId, 'lane-watch.state'), `TERMINAL\tacme/text#951\tMERGED:${textRepo.baseHead}\t\n`)
seedText(3, { stage: 'verify', status: { state: 'working', stage: 'verify', round: 0 }, mutateBrief: envelope => { envelope.issue = { ...envelope.issue, number: 999 } } })
seedText(4, { stage: 'challenge', adjudicated: { challenge: 1 }, status: { state: 'decision-request', request_id: 'DR-905', stage: 'challenge', round: 1 } })
// Two runs that ended capped: one whose draft only the plan binds, one whose run binds #967 with the address of #999.
seedText(5, { stage: 'claim', outcome: 'capped' })
seedText(6, { outcome: 'capped', pr: { number: 967, url: 'https://github.com/acme/text/pull/999' } })
// A promoted run whose binding is the address of a page of its pull request.
seedText(8, { outcome: 'ready-for-review', pr: { number: 970, url: 'https://github.com/acme/text/pull/970/files' },
  promotion: { head: textRepo.baseHead, promoted_at: '2026-12-20T09:35:00Z', gate_fingerprint: 'fp-970' } })
const textProj = loadSlateProjection({ slateId: textSlateId, repoRoot: textRepo.repo, now: '2026-12-20T10:00:00Z' })
assert.deepEqual(textProj.blockers, [])
const textBoard = renderBoardFromProjection(textProj)
const [, , textLinks] = /^([\s\S]*)\n\n(Links:[\s\S]*)\n\nNeeds you:/.exec(textBoard)
const rowOf = (board, number) => board.split('\n').find(line => line.startsWith(`| #${number} `) || line.startsWith(`| lane-${number} `))
// Item 12: no control or format character reaches the board, in the table as on a card.
assert.doesNotMatch(textBoard.replaceAll('\n', ''), /[\p{Cc}\p{Cf}]/u)
assert.match(rowOf(textBoard, 902), /^\| #902 Bell esc \\\[31m zero width \|/)
// Item 4: the plan binds #961 and the run #951. Neither wins: both in the cell and in Links, and a live check.
assert.deepEqual(textProj.lanes[1].checkpoint.conflicts.filter(entry => entry.field === 'pr').map(entry => [entry.plan.number, entry.run.number]), [[961, 951]])
assert.match(rowOf(textBoard, 902), /\| unknown \| unknown \| #951 \(run\) · #961 \(plan\) \|/)
// The run has a clean pass with green checks, but a pass names no pull request: with two bindings its results are those of neither.
assert.match(rowOf(textBoard, 902), /#961 \(plan\) \| unknown \| unknown \| /)
assert.deepEqual(['ci', 'review'].map(name => textProj.lanes[1].facts[name].reason), Array(2).fill('the plan and the run bind different pull requests'))
for (const number of [951, 961]) assert.ok(textLinks.split('\n').includes(`- PR #${number}: https://github.com/acme/text/pull/${number}`), `PR ${number} in Links`)
assert.match(textBoard, /- pull request bindings differ \(#902\): run #951, plan #961, live check required — https:\/\/github\.com\/acme\/text\/pull\/951\n/)
assert.equal(textBoard.split('\n').filter(line => line.includes('(#902)')).length, 1, 'one line under Needs you for the differing bindings')
// While they differ the state of neither decides anything: the merge that the watcher saw is no next step, the lane's
// status is not printed, and the issue stays in flight.
const differing = textProj.lanes[1]
assert.match(differing.facts.pr_state.reason, /the plan and the run bind different pull requests/)
assert.deepEqual([differing.checkpoint.next.action, differing.checkpoint.status_reliable], ['verify-live-state', false])
assert.match(rowOf(textBoard, 902), /\| verify live state \|$/)
assert.doesNotMatch(textBoard, /merged|record the merge/)
// A binding is usable only as a whole pull request address of its own number: the one of lane 907 has no state and
// becomes no spec, which the watcher would refuse for every lane.
assert.ok(!textProj.watcher.argv.some(arg => /[:=](953|967|999|970)(:|$)/.test(arg)), textProj.watcher.argv.join(' '))
for (const lane of ['lane-903', 'lane-907', 'lane-909']) assert.match(textProj.lanes.find(entry => entry.lane === lane).facts.pr_state.reason, /no pull request address of its number/, lane)
// Beside a watcher command an ended run whose pull request got no spec is followed by nobody: it is named with that
// reason, and the board says so on its line, for a capped run as for a promoted one.
assert.deepEqual(textProj.unwatched.map(entry => [entry.lane, entry.pr.number, entry.reason]), [['lane-907', 967], ['lane-909', 970]].map(entry => [...entry, "its address is no pull request address of its number in the lane's repository"]))
assert.match(textBoard, /- ended \(capped\) \(#907\): check outcome, in no watcher command — unknown\n/)
assert.match(textBoard, /- promoted PR #970 \(#909\): live check required, in no watcher command — unknown\n/)
// The same test compares the repository: alone on its slate, an ended run bound to another repository has no spec either.
const away = { lane: 'lane-911', issue: 901, branch: 'feat/903', run_id: 'run-911', fence: ['901.js'], expansions: [] }
const awayPlan = makePlanDoc({ slateId: 'slate-away', at: '2026-12-20T09:00:00Z', baseSha: textRepo.baseHead, repo: 'acme/text', issues: [textIssues[0]], lanes: [away] })
const awayProj = () => { save(join(textRepo.root, 'slates/slate-away/plan.json'), awayPlan); seedRun({ repoCtx: textRepo, slateId: 'slate-away', plan: awayPlan.revisions[0].plan, lane: away, stage: 'integration', outcome: 'capped', pr: { number: 971, url: 'https://github.com/acme/other/pull/971' } }); return loadSlateProjection({ slateId: 'slate-away', repoRoot: textRepo.repo, now: '2026-12-20T10:00:00Z' }) }
// The run of lane 906 ended before its implementation began: the stage was not started, so it is not drawn as done.
assert.match(rowOf(textBoard, 906), /\| ⛔ ended \(capped\) \| ○○○○○○ \| #966 \| /)
// A lane that was never dispatched and whose pull request the plan binds: in flight while that pull request is open,
// and once the watcher saw it merged, Next says so and it is in flight no more.
assert.match(rowOf(textBoard, 908), /\| ⏳ queued \| ○○○○○○ \| #968 \| .* \| check the ready set \|$/)
assert.deepEqual([textProj.undispatched.map(entry => [entry.lane, entry.reactivated, 'next' in entry]), textProj.checkpoint.recorded_counts.in_flight], [[['lane-908', false, false]], 9])
save(join(textRepo.root, 'slates', textSlateId, 'lane-watch.state'), ['951', '968'].map(number => `TERMINAL\tacme/text#${number}\tMERGED:${textRepo.baseHead}\t\n`).join(''))
const mergedProj = loadSlateProjection({ slateId: textSlateId, repoRoot: textRepo.repo, now: '2026-12-20T10:00:00Z' })
assert.match(rowOf(renderBoardFromProjection(mergedProj), 908), /\| ⏳ queued \| ○○○○○○ \| #968 merged \| .* \| record the merge in the plan \|$/)
assert.equal(mergedProj.checkpoint.recorded_counts.in_flight, 8)
// A lane name with a dot fits no watcher spec. The watcher would refuse the whole command for it, so its ended run with
// a bound pull request is a blocker, as a lane that goes on with such a name is.
const dotted = { lane: 'lane.909', issue: 901, branch: 'feat/901', run_id: 'run-909', fence: ['901.js'], expansions: [] }
const dottedPlan = makePlanDoc({ slateId: 'slate-dot', at: '2026-12-20T09:00:00Z', baseSha: textRepo.baseHead, repo: 'acme/text', issues: [textIssues[0]], lanes: [dotted] })
save(join(textRepo.root, 'slates/slate-dot/plan.json'), dottedPlan)
seedRun({ repoCtx: textRepo, slateId: 'slate-dot', plan: dottedPlan.revisions[0].plan, lane: dotted, stage: 'integration', outcome: 'capped', pr: { number: 969, url: 'https://github.com/acme/text/pull/969' } })
const dottedProj = loadSlateProjection({ slateId: 'slate-dot', repoRoot: textRepo.repo, now: '2026-12-20T10:00:00Z' })
assert.deepEqual([dottedProj.blockers.map(entry => `${entry.lane}: ${entry.reason}`), dottedProj.watcher], [['lane.909: lane cannot be represented by watcher spec'], null])
const awaySeen = awayProj()
assert.deepEqual([awaySeen.blockers, awaySeen.watcher, awaySeen.unwatched.map(entry => [entry.lane, entry.pr.number, entry.reason])], [[], null, [['lane-911', 971, "its address is no pull request address of its number in the lane's repository"]]])
// Items 10 and 14: a bare number and a reference in another case both find the pull request that is known, and
// the case of a name does not make the slate one of two repositories.
assert.doesNotMatch(textLinks, /Issue [^\n]*#95[12]:|Acme\/Text|acme\/text#/)
assert.match(textLinks, /^- Issue #901: https:\/\/github\.com\/acme\/text\/issues\/901$/m)
// Item 5: an address of another repository than the row's is not printed, and decides nothing else: a bare reference
// of that row stays in the row's repository. The PR cell names the other repository, as it did before.
const elsewhere = structuredClone(textProj)
Object.assign(elsewhere.lanes[2], { pr: { number: 953, url: 'https://github.com/acme/other/pull/953' }, issue: { ...elsewhere.lanes[2].issue, title: 'Bound elsewhere, see PR #954' } })
const elsewhereBoard = renderBoardFromProjection(elsewhere)
assert.match(elsewhereBoard, /^\| acme\/text#903 Bound elsewhere, see PR #954 \| .* \| acme\/other#953 \| /m)
assert.match(elsewhereBoard, /^- PR acme\/other#953: unknown$/m)
assert.match(elsewhereBoard, /^- PR acme\/text#954: https:\/\/github\.com\/acme\/text\/pull\/954$/m)
assert.doesNotMatch(elsewhereBoard, /github\.com\/acme\/other/)
// A reference is read from the text as it is printed: a format character between two digits parts them in both.
const parted = structuredClone(textProj)
parted.lanes[2].issue.title = `After #85${control[2]}3`
assert.match(renderBoardFromProjection(parted), /^\| #903 After #85 3 \|[\s\S]*^- Issue #85: https:\/\/github\.com\/acme\/text\/issues\/85$/m)
assert.doesNotMatch(renderBoardFromProjection(parted), /#853/)
// Item 7: a disputed issue number supplies no target.
assert.match(textBoard, /- live check required \(lane-904\): scope-changed \(issue\) — unknown\n/)
// Item 13: at the cap of its stage the lane keeps its Stage, its Track and its question.
const atCap = textProj.lanes[4]
assert.deepEqual([atCap.checkpoint.conditions.map(entry => entry.kind), atCap.checkpoint.status_reliable], [['budget-exhausted'], true])
assert.match(rowOf(textBoard, 905), /\| ⚔️ challenge · 1\/1 adjudicated \| ●●◉○○○ \| #952 \| .* \| answer DR-905 \(live check\) \|$/)
assert.deepEqual(cardsOnBoard(textBoard).map(card => card.title), ['QUESTION · #905 Asks at the challenge cap'])
assert.match(textBoard, /- see the card \(#905\) — [^\n]*\n- budget spent \(#905\): challenge — /)
// Item 5: whatever stands in a binding, each address on the board is a whole one of the slate's repository, or `unknown`.
for (const url of ['https://github.com/acme/text/pull/950\n- Issue #1: https://evil.example', 'javascript:alert(1)', 'https://github.com/acme/text/pull/950) [x](https://evil.example',
  'https://github.com/acme/text/pull/950?x=1', 'https://evil.example/acme/text/pull/950/../../x', ' https://github.com/acme/text/pull/950', null, 7,
  // A whole address, but not this binding's: another number, another kind, another host than the issue's.
  'https://github.com/acme/text/pull/999', 'https://github.com/acme/text/issues/950', 'https://evil.example/acme/text/pull/950']) {
  const hostile = structuredClone(textProj)
  hostile.lanes[0].pr.url = url
  hostile.lanes[0].checkpoint.status_reliable = false
  const board = renderBoardFromProjection(hostile)
  const tail = board.slice(board.indexOf('\n\nLinks:') + 2).split('\n')
  assert.ok(tail.includes('- PR #950: unknown'), JSON.stringify(url))
  for (const line of tail) assert.match(line, /^(Links:|Needs you:|- (Issue|PR) #\d+: (https:\/\/github\.com\/acme\/text\/(issues|pull)\/\d+|unknown)|- [^\n]*(— (https:\/\/github\.com\/acme\/text\/(issues|pull)\/\d+|unknown)|arm it))$|^$/, `${JSON.stringify(url)}: ${line}`)
}
assert.ok(renderBoardFromProjection((clone => { clone.lanes[0].pr.url += '/'; return clone })(structuredClone(textProj))).includes('- PR #950: https://github.com/acme/text/pull/950\n'), 'a closing slash is no other address')
// Item 17: a title is cut before an address or a reference, never inside one: at the limit, one before it and one after it.
const labelOf = title => {
  const titled = structuredClone(textProj)
  titled.lanes[0].issue.title = title
  return rowOf(renderBoardFromProjection(titled), 901).split(' | ')[0].slice('| #901 '.length)
}
for (const token of ['https://github.com/acme/text/issues/9000001', 'acme/text#9000001', '#9000001']) {
  for (const length of [47, 48, 49, 50]) {
    const lead = `${'w'.repeat(length - token.length - 1)} `
    assert.equal(labelOf(`${lead}${token}`), length <= 48 ? `${lead}${token}` : `${lead.trimEnd()}…`, `${token} ending at ${length}`)
    assert.equal(labelOf(`${lead}${token} and more words after it`), length <= 47 ? `${lead}${token}…` : `${lead.trimEnd()}…`, `${token} inside, ending at ${length}`)
  }
  assert.equal(labelOf(`${token}${'9'.repeat(48)} first`), '…', `${token} as a first word that is too long`)
}
assert.equal(labelOf(`${'w'.repeat(60)} tail`), `${'w'.repeat(47)}…`, 'a plain word is still cut')
// A projection of the earlier kind states neither the stage list nor the reliability: nothing is drawn from a guess.
const earlier = structuredClone(mainProj)
for (const lane of earlier.lanes) {
  lane.stages_visited = lane.stages.list.map(({ stage }) => ({ stage, exited: true }))
  delete lane.stages
  delete lane.checkpoint.status_reliable
}
const earlierBoard = renderBoardFromProjection(earlier)
assert.match(rowOf(earlierBoard, 101), /\| unknown \| unknown \| none \|/)
assert.match(rowOf(earlierBoard, 103), /\| 🏁 promoted \| unknown \| #303 \|/)
assert.match(earlierBoard, /- live check required \(#101\): verify-live-state — /)
pass('bindings that differ, addresses, references, control characters, cut titles and a spent budget are stated, never guessed')

// ---------------------------------------------------------------------------
// 13. One slate whose records the writers produce: plan-revise.mjs, run-record.mjs and dev-flow-monitor.sh
// ---------------------------------------------------------------------------
const support = join(assets, '../../dev-flow-support/assets')
const writerRepo = createRepo('writer-slate', ['main', ...[1, 2, 3, 4].map(number => `issue-${number}`)])
writerRepo.git('remote', 'add', 'origin', 'https://github.com/acme/built')
writerRepo.git('update-ref', 'refs/remotes/origin/main', 'HEAD')
writerRepo.git('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main')
// The repository's own registry, so that the watcher would take the command that resume builds from it.
writeFileSync(join(writerRepo.repo, 'agent-registry.json'), readFileSync(join(sourceRoot, 'agent-registry.json')))
writerRepo.git('add', 'agent-registry.json')
writerRepo.commit('registry of the writers')
writerRepo.git('update-ref', 'refs/remotes/origin/main', 'HEAD')
const builtHead = writerRepo.git('rev-parse', 'HEAD')
for (const number of [1, 2, 3, 4]) writerRepo.git('branch', '-f', `issue-${number}`, builtHead)
// GitHub and the readiness gate answer as in the writers' own tests; the claim of a reactivation is written nowhere.
const stubs = join(temporary, 'writer-bin')
const stub = (file, body) => { save(file, `#!/usr/bin/env bash\n${body}\n`); chmodSync(file, 0o755) }
stub(join(stubs, 'gh'), `case "$1:$2" in label:list|pr:list) echo '[]' ;; api:*) case "$*" in *comments*|*timeline*) echo '[]' ;; *) echo '{"state":"open","labels":[],"assignees":[]}' ;; esac ;;
  *) echo '{"state":"OPEN","isDraft":true,"headRefOid":"${builtHead}","labels":[],"assignees":[],"closedByPullRequestsReferences":[]}' ;; esac`)
stub(join(stubs, 'gate'), `echo '{"status":"fingerprint","fingerprint":"fp"}'`)
stub(join(tools, 'ai/skills/universal/claim/assets/claim-transaction.sh'), 'exit 0')
save(join(stubs, 'claim.md'), 'Claiming — starting implementation on branch issue-1 (session fixture).\n')
save(join(stubs, 'registry.json'), '{"families":[{"slug":"gpt"}]}\n')
save(join(stubs, 'gate.json'), { status: 'pass', condition: 'ready', head: builtHead, fingerprint: 'fp' })
const builtEnv = { ...process.env, PATH: `${stubs}:${process.env.PATH}`, PLAN_REVISE_READINESS_GATE: join(stubs, 'gate') }
delete builtEnv.RUN_RECORD_OWNER_TOKEN
const call = (command, argv) => execFileSync(command, argv, { cwd: writerRepo.repo, env: builtEnv, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
const builtSlate = 'built'
const ownerToken = call('node', [join(support, 'run-record.mjs'), 'lock', 'acquire', '--slate', builtSlate, '--session', 'p', '--issues', '1,2,3,4,5'])
let builtClock = 0
const stamped = () => ['--slate', builtSlate, '--session', 'p', '--owner-token', ownerToken, '--at', `2026-12-20T09:${String(10 + Math.floor((builtClock += 1) / 60)).padStart(2, '0')}:${String(builtClock % 60).padStart(2, '0')}Z`]
const record = (...argv) => call('node', [join(support, 'run-record.mjs'), ...argv, ...stamped()])
const revise = (...argv) => call('node', [join(support, 'plan-revise.mjs'), ...argv, ...stamped()])
const builtPolicy = caps => ({ rigor: 'deep', rigor_source: 'fixture', caps: { challenge: 0, review: 0, integration: 1, remediation: 2, min_rounds: 0, wall_clock_min: 600, ...caps },
  breadth: { max_agent_runs: 20, max_parallel_agents: 6, max_in_flight: 8 }, strategy: 'plan', strategy_source: 'fixture',
  role_tiers: { orchestrator: 'apex', implementer: 'frontier', challenger: 'apex', reviewer: 'frontier', integrator: 'economy' }, operator_pins: [] })
const builtTitles = ['Promoted in the normal way', 'Parked behind the head', 'Capped with a pull request', 'Loops through its challenge']
const builtLanes = [1, 2, 3, 4].map(number => ({ issue: number, lane: `l${number}`, branch: `issue-${number}`, run_id: `run-${number}`, fence: [{ path: `f/${number}.txt` }], expansions: [] }))
save(join(stubs, 'plan.json'), { repo: 'acme/built', base_sha: builtHead, policy: builtPolicy(), dispatcher: { kind: 'interactive', parallel_cap: 6, foreman_max_parallel: null }, overlaps: [],
  issues: builtTitles.map((title, index) => ({ number: index + 1, title, url: `https://github.com/acme/built/issues/${index + 1}`, candidate_files: [`f/${index + 1}.txt`], verdict: 'valid', blocked_by: [] }))
    // An issue without a lane whose pull request the plan binds: `genesis` takes it.
    .concat({ number: 5, title: 'Delivery without a lane', url: 'https://github.com/acme/built/issues/5', candidate_files: ['f/5.txt'], verdict: 'valid', blocked_by: [], pr: 105 }),
  lanes: builtLanes, lane_profiles: builtLanes.map(({ lane }) => ({ lane, policy: builtPolicy(lane === 'l4' ? { challenge: 1 } : {}) })) })
revise('genesis', '--input', join(stubs, 'plan.json'), '--reason', 'fixture')
const { resolvePolicy } = await import(join(support, 'devflow-policy.mjs'))
const { parseToml } = await import(join(support, 'lib/toml-lite.mjs'))
const pointerOf = number => call('bash', [join(assets, 'dev-flow-monitor.sh'), 'active-path', '--branch', `issue-${number}`, '--repo-root', writerRepo.repo])
const through = (number, ...stages) => { for (const stage of stages) record('transition', '--run-id', `run-${number}`, '--stage', stage, ...(stage === 'claim' ? [] : ['--exit', `left for ${stage}`])) }
const bound = number => record('bind-pr', '--run-id', `run-${number}`, '--number', `${100 + number}`, '--url', `https://github.com/acme/built/pull/${100 + number}`)
for (const { lane, issue: number } of builtLanes) {
  const profile = builtPolicy(lane === 'l4' ? { challenge: 1 } : {})
  const full = resolvePolicy(parseToml(readFileSync(join(tools, '.devflow.toml'), 'utf8')), { rigor: 'deep' })
  Object.assign(full, { rigor: { ...full.rigor, level: profile.rigor, source: profile.rigor_source }, rounds: { ...full.rounds, full_gate_runs: null, ...profile.caps, integration_exempt: profile.caps.integration }, breadth: { ...full.breadth, ...profile.breadth } })
  full.strategy.name = profile.strategy
  for (const [role, tier] of Object.entries(profile.role_tiers)) full.roles[role].tier = tier
  save(join(stubs, `policy-${number}.json`), full)
  record('lane-init', '--lane', lane, '--policy', join(stubs, `policy-${number}.json`))
  call('bash', [join(assets, 'dev-flow-monitor.sh'), 'activate', '--active-state', pointerOf(number), '--run-id', `run-${number}`, '--branch', `issue-${number}`, '--expected-predecessor', 'absent',
    '--expected-generation', '0', '--registry-revision', builtHead, '--writer', 'feature-owner', '--repo-root', writerRepo.repo])
  // A run that was just started stands in its implementation, although `lane-init` gave its kickoff an exit already.
  if (number === 4) {
    assert.deepEqual(loadSlateProjection({ slateId: builtSlate, repoRoot: writerRepo.repo, now: '2026-12-20T11:00:00Z' }).lanes.find(entry => entry.lane === lane).stages.list.map(entry => entry.state),
      ['current', 'pending', 'pending', 'skipped', 'pending', 'pending'])
  }
  through(number, 'claim', 'implement', 'verify', ...(number === 4 ? ['challenge', 'implement', 'verify', 'challenge', 'implement', 'verify', 'challenge'] : ['security', 'integration']))
  if (number !== 4) bound(number)
}
const handedOff = number => revise('handoff', '--issue', `${number}`, '--pr', `${100 + number}`, '--check-result', join(stubs, 'gate.json'), '--reason', 'handed off')
handedOff(1)
record('promote', '--run-id', 'run-1', '--head', builtHead, '--fingerprint', 'fp', '--gate', join(stubs, 'gate.json'))
handedOff(2)
record('close', '--run-id', 'run-3', '--outcome', 'capped', '--exit', 'cap reached')
// The briefs of the runs that go on, from the builder that provisioning uses.
const builtRoot = join(writerRepo.repo, '.git/dev-flow-v2')
const builtPlan = () => readJson(join(builtRoot, 'slates', builtSlate, 'plan.json')).revisions.at(-1).plan
for (const lane of [builtPlan().lanes.find(entry => entry.lane === 'l4'), builtPlan().retained_lanes.find(entry => entry.lane.lane === 'l2').lane]) {
  const { envelope } = buildBriefValues({ plan: builtPlan(), lane, nonce: 'a1', at: readJson(join(builtRoot, 'runs', lane.run_id, 'run.json')).started_at, generation: 1, active: pointerOf(lane.issue), runDir: join(builtRoot, 'runs', lane.run_id), defaultBranch: 'main',
    facts: { harness: 'other', repo_tier: 'standard', unit_kind: 'implementation', worktree_path: writerRepo.repo, claim_handoff: { ...baseBriefFacts.claim_handoff, branch: lane.branch },
      ...Object.fromEntries(['harness_text', 'effort', 'codex_model_id', 'codex_launch_flags', 'scratch_dir', 'gate_bounds_override', 'gate_commands', 'git_sandbox_note', 'known_environmental_failure', 'pr_title', 'verified_facts_and_rulings'].map(key => [key, 'fixture'])) } })
  save(join(builtRoot, 'runs', lane.run_id, 'lane-brief-a1.md'), briefTemplate.replace(/```json\n[\s\S]*?\n```/, '```json\n' + JSON.stringify(envelope) + '\n```'))
}
const built = () => {
  const projection = loadSlateProjection({ slateId: builtSlate, repoRoot: writerRepo.repo, now: '2026-12-20T11:00:00Z' })
  return { projection, board: renderBoardFromProjection(projection), blockers: projection.blockers.map(entry => `${entry.lane}: ${entry.reason}`) }
}
const first = built()
assert.deepEqual(first.blockers, [])
// Items 1 and 8: `promote` retired the pointer. Promoted, nothing blocked, and the two stages with a cap of 0 are skipped.
assert.ok(!existsSync(pointerOf(1)) && !existsSync(pointerOf(3)), 'promote and close retire the pointer')
assert.match(rowOf(first.board, 1), /\| 🏁 promoted \| ●●––●● \| #101 \| .* \| waits for the maintainer's merge \(live check\) \|$/)
assert.match(first.board, /- promoted PR #101 \(#1\): live check required — https:\/\/github\.com\/acme\/built\/pull\/101\n/)
assert.doesNotMatch(first.board, /blocked|ended \(ready-for-review\)/)
// Item 2: handed off and not ended is parked, in its words as in its count.
assert.match(rowOf(first.board, 2), /\| 📦 parked \| ●●––●◉ \| #102 \| .* \| (wait in the merge queue|its turn in the merge queue \(live handoff check\)) \|$/)
// Items 11 and 18: a run that `close` ended with its pull request bound blocks nothing, has no current stage, and its
// Next names the run. Its pull request is watched under the revision that the other lanes name.
assert.match(rowOf(first.board, 3), /\| ⛔ ended \(capped\) \| ●●––●● \| #103 \| .* \| check ended run \(capped\) \|$/)
assert.match(first.board, /- ended \(capped\) \(#3\): check outcome — https:\/\/github\.com\/acme\/built\/pull\/103\n/)
assert.ok(['l1:101:retained:acme/built:pr', 'l3:103:retained:acme/built:pr'].every(spec => first.projection.watcher.argv.includes(spec)), 'ended runs stay watched')
assert.deepEqual(first.projection.unwatched, [])
// Item 9: three visits of each stage, and the list still names each stage once.
const looping = first.projection.lanes.find(entry => entry.lane === 'l4')
assert.equal(readJson(join(builtRoot, 'runs/run-4/run.json')).stage_transitions.length, 11)
assert.deepEqual([looping.stages.list.map(({ stage, state }) => `${stage} ${state}`), 'stages_visited' in looping],
  [['implement done', 'verify done', 'challenge current', 'review skipped', 'security pending', 'integration pending'], false])
assert.match(rowOf(first.board, 4), /\| ●●◉–○○ \|/)
assert.match(first.board, / · lanes 1\/6 recorded · in-flight 5\/8 recorded · /)

// Item 16: promoted by a takeover after its run was capped. Item 6: reactivated with a fresh run that is not dispatched yet.
const taken = ['--run-id', 'run-3', '--number', '103', '--url', 'https://github.com/acme/built/pull/103']
record('takeover', ...taken, '--actor', 'orchestrator-p', '--reason', 'cap reached')
record('takeover-promote', ...taken, '--head', builtHead, '--fingerprint', 'fp', '--gate', join(stubs, 'gate.json'))
revise('fix-request', '--issue', '1', '--reason', 'late finding')
revise('reactivate', '--issue', '1', '--run-id', 'run-1b', '--reason', 'fix it', '--claim-record-file', join(stubs, 'claim.md'), '--claim-label', 'claim:gpt', '--family', 'gpt', '--registry-snapshot', join(stubs, 'registry.json'), '--model-label', 'none')
const second = built()
assert.deepEqual(second.blockers, [])
assert.match(rowOf(second.board, 3), /\| 🏁 promoted \| ●●––●● \| #103 \| .* \| waits for the maintainer's merge \(live check\) \|$/)
assert.match(second.board, /- promoted PR #103 \(#3\): live check required — https:\/\/github\.com\/acme\/built\/pull\/103\n/)
assert.deepEqual(second.projection.undispatched.map(entry => [entry.lane, entry.run_id, entry.plan_pr.number, entry.retained_state]), [['l1', 'run-1b', 101, 'working']])
assert.match(rowOf(second.board, 1), /\| ⏳ queued \| ○○○○○○ \| #101 \| /)
assert.match(second.board, /- PR #101: https:\/\/github\.com\/acme\/built\/pull\/101\n/)
assert.match(second.board, / · lanes 2\/6 recorded · in-flight 5\/8 recorded · /)
// Its pull request keeps a spec in the command while the fresh run is not started, and starting that run is its next step.
assert.ok(second.projection.watcher.argv.includes('l1:101:retained:acme/built:pr'))
assert.deepEqual(second.projection.unwatched, [])
assert.match(rowOf(second.board, 1), /\| start its fresh run \|$/)
// Rule 3 for a live lane: the capped run of lane 3 gets a fresh run id while its draft is bound in the plan. Beside it the
// run of lane 2 now binds its number with an address that is none: that binding becomes no spec, which would end the
// watcher for every lane, and it differs from the plan's, so both are named. The watcher saw #101 merged.
revise('bind-pr', '--issue', '3', '--pr', '103', '--reason', 'draft bound')
save(join(stubs, 'claim-3.md'), 'Claiming — starting implementation on branch issue-3 (session fixture).\n')
revise('reactivate', '--issue', '3', '--run-id', 'run-3b', '--reason', 'fix it', '--claim-record-file', join(stubs, 'claim-3.md'), '--claim-label', 'claim:gpt', '--family', 'gpt', '--registry-snapshot', join(stubs, 'registry.json'), '--model-label', 'none')
record('bind-pr', '--run-id', 'run-2', '--number', '102', '--url', 'https://github.com/acme/built/pull/102\n- Issue #1: https://evil.example')
save(join(builtRoot, 'slates', builtSlate, 'lane-watch.state'), `TERMINAL\tacme/built#101\tMERGED:${builtHead}\t\n`)
// Lane 2 also asks a question. Its differing bindings decide the next step of nothing else: the question stays.
call('node', [join(support, 'lane-status.mjs'), 'set', '--file', join(builtRoot, 'runs/run-2/lane-status-a1.json'), '--state', 'decision-request', '--request-id', 'DR-2', '--stage', 'integration',
  '--round', '1', '--head', builtHead, '--summary', 'Push or wait?'])
const third = built()
assert.deepEqual(cardsOnBoard(third.board).map(card => [card.title, card.step]), [['QUESTION · #2 Parked behind the head', 'answer DR-2 (live check)']])
assert.match(third.board, /- see the card \(#2\) — /)
assert.deepEqual(third.blockers, [])
assert.deepEqual(third.projection.undispatched.map(entry => [entry.lane, entry.reactivated, entry.retained_state, entry.next.action]), [['l3', true, null, 'start-fresh-run'], ['l1', true, 'working', 'record-merge']])
assert.match(rowOf(third.board, 3), /\| ⏳ queued \| ○○○○○○ \| #103 \| .* \| start its fresh run \|$/)
assert.match(rowOf(third.board, 1), /\| ⏳ queued \| ○○○○○○ \| #101 merged \| .* \| record the merge in the plan \|$/)
assert.match(third.board, / · lanes 3\/6 recorded · in-flight 5\/8 recorded · /)
assert.ok(third.projection.watcher.argv.includes('l3:103:retained:acme/built:pr') && !third.projection.watcher.argv.some(arg => /evil|[:=]102(:|$)/.test(arg)), third.projection.watcher.argv.join(' '))
assert.equal(third.board.split('\n').filter(line => line.startsWith('- ') && line.includes('(#2)')).length, 2, 'the card and one line for the differing bindings')
assert.match(rowOf(third.board, 2), /\| #102 \(run\) · #102 \(plan\) \| .* \| answer DR-2 \(live check\) \|$/)
assert.match(third.board, /^- PR #102: https:\/\/github\.com\/acme\/built\/pull\/102$/m)
assert.doesNotMatch(third.board, /evil/)
rmSync(join(builtRoot, 'slates', builtSlate, 'lane-watch.state'))
// A stage that ran and that a directive then ended is done, also once the lane stands before it again.
record('directive', '--run-id', 'run-4', '--kind', 'stop-stage', '--actor', '12345', '--instruction', 'stop the challenge', '--source', 'fixture', '--head', builtHead, '--end', 'challenge', '--to-stage', 'implement')
through(4, 'implement')
assert.deepEqual(built().projection.lanes.find(entry => entry.lane === 'l4').stages.list.map(entry => entry.state), ['current', 'pending', 'done', 'skipped', 'pending', 'pending'])
// The other side of each rule. Something names the fresh run id: it was dispatched, and its lost record is a blocker.
save(join(builtRoot, 'slates', builtSlate, 'orchestrator/run-1b/a1/lane-brief.md'), 'an attempt record\n')
assert.deepEqual(built().blockers, ['l1: missing run record with surviving dispatch evidence'])
rmSync(join(builtRoot, 'slates', builtSlate, 'orchestrator'), { recursive: true })
// A run that was handed off and left nothing behind was dispatched all the same; a run that goes on needs its pointer.
// Without a watcher command the pull request of the ended run is named.
rmSync(join(builtRoot, 'runs/run-2'), { recursive: true })
rmSync(pointerOf(2))
rmSync(pointerOf(4))
const lost = built()
assert.deepEqual(lost.blockers, ['l4: live run lacks a matching active generation', 'l2: missing run record with surviving dispatch evidence'])
// Without a command the pull requests of the two reactivated lanes, which had a spec, are named.
assert.deepEqual([lost.projection.watcher, lost.projection.unwatched.map(entry => `${entry.lane} #${entry.pr.number}: ${entry.reason}`).sort()],
  [null, ['l1 #101: the watcher command is withheld while a lane is blocked', 'l3 #103: the watcher command is withheld while a lane is blocked']])
for (const number of [1, 3]) assert.match(lost.board, new RegExp(`^- reactivated PR #10${number} \\(#${number}\\): in no watcher command — https://github\\.com/acme/built/pull/10${number}$`, 'm'))
assert.doesNotMatch(third.board, /in no watcher command/)
pass('a slate that the writers built: promoted, parked, ended with its pull request, taken over, reactivated, and the stage list')

console.log('=== All status-board tests passed ===')
NODE
