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
import { existsSync, mkdirSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

const [tools, fixturesDir, temporary, sourceRoot] = process.argv.slice(2)
process.argv[1] = tools
const assets = join(tools, 'ai/skills/universal/orchestrate/assets')
const statusBoardPath = join(assets, 'status-board.mjs')
const schemaFixtures = join(tools, 'ai/schemas/fixtures')

const { chainDigest } = await import(join(assets, '../../dev-flow-support/assets/run-record.mjs'))
const { buildBriefValues } = await import(join(assets, 'lane-brief-values.mjs'))
const {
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
  for (const branch of branches.slice(1)) {
    git('branch', branch, baseHead)
  }
  return { repo, root: join(repo, '.git/dev-flow-v2'), git, commit, baseHead }
}

function makePlanDoc({ slateId, at, baseSha, repo, issues, lanes, retainedLanes = [], mergeQueue = [], caps, parallelCap = 4, maxInFlight = 4 }) {
  const basePolicy = structuredClone(interactivePlanTemplate.revisions[0].plan.policy)
  if (caps) basePolicy.caps = { ...basePolicy.caps, ...caps }
  basePolicy.breadth = {
    ...basePolicy.breadth,
    max_parallel_agents: parallelCap,
    max_in_flight: maxInFlight,
  }
  const plan = {
    ...(repo !== undefined ? { repo } : {}),
    base_sha: baseSha,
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
  repoCtx,
  slateId,
  plan,
  lane,
  stage,
  nonce = 'a1',
  startedAt = '2026-12-20T09:00:00Z',
  pr = null,
  outcome = null,
  promotion = null,
  status = null,
  statusHead = null,
  adjudicated = {},
  stageSequence = null,
  skipBrief = false,
  fenceNotes = undefined,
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
  if (promotion) {
    run.promotion = promotion
  }
  let regPrev = 'genesis'
  let regSeq = 0
  for (const [adjStage, count] of Object.entries(adjudicated)) {
    for (let r = 1; r <= count; r += 1) {
      save(join(runDir, 'adjudications', `${adjStage}-r${r}.json`), {
        schema: 2, run_id: lane.run_id, stage: adjStage, round: r, reviewed_head: baseHead, adjudications: [],
      })
      if (outcome !== null) {
        const commentId = String(2000000000 + regSeq + 1)
        const digestHex = `sha256:${createHash('sha256').update(`${lane.run_id}:${adjStage}:${r}`).digest('hex')}`
        const marker = { run_id: lane.run_id, stage: adjStage, destination: 'issue', round: r, sequence: 1 }
        run.evidence_comments.push({ id: commentId, author_actor_id: 424242, login: 'fixture-bot', digest: digestHex, marker })
        const regContent = {
          id: commentId,
          author_actor_id: 424242,
          login: 'fixture-bot',
          payload_digest: digestHex,
          marker,
          registered_at: `2026-12-20T09:2${r}:00Z`,
        }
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
      harness: 'other',
      repo_tier: 'standard',
      unit_kind: 'implementation',
      worktree_path: repo,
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
    save(
      join(runDir, `lane-brief-${nonce}.md`),
      briefTemplate.replace(/```json\n[\s\S]*?\n```/, '```json\n' + JSON.stringify(envelope) + '\n```'),
    )
    if (status) {
      save(join(runDir, `lane-status-${nonce}.json`), {
        seq: 1,
        stage: stage === 'kickoff' ? 'implement' : stage,
        round: 1,
        head: statusHead ?? baseHead,
        updated_at: '2026-12-20T10:00:00Z',
        summary: `fixture ${status.state}`,
        ...status,
      })
    }
  }
  return { runDir, pointer }
}

// ---------------------------------------------------------------------------
// 1. Structural contracts: constants, projection-only source, rejected flags
// ---------------------------------------------------------------------------
assert.deepEqual(PART_ORDER, ['slate-bar', 'lane-table', 'links', 'needs-you'])
assert.deepEqual(LANE_TABLE_COLUMNS, ['Lane', 'Stage', 'Track', 'PR', 'Next'])
assert.equal(SESSION_DEFAULTS.cadence_min, 30)
assert.equal(GLYPHS.stages.challenge, '⚔️')
assert.equal(GLYPHS.track.done, '●')
assert.equal(GLYPHS.track.current, '◉')
assert.equal(GLYPHS.track.pending, '○')

const boardSource = readFileSync(statusBoardPath, 'utf8')
for (const forbidden of ['readFileSync', 'readdirSync', 'readJson', 'validateFile', 'stateRoot', 'lane-watch.state']) {
  assert.ok(!boardSource.includes(forbidden), `status-board.mjs must not read raw state directly (found ${forbidden})`)
}
const styleFlagReject = spawnSync('node', [statusBoardPath, '--slate', 'any', '--style', 'combined'], { encoding: 'utf8' })
assert.notEqual(styleFlagReject.status, 0, '--style flag must be rejected on reduced board')
pass('constants, projection-only source, and --style rejection hold')

// ---------------------------------------------------------------------------
// 2. Main reduced-board fixture: part order, 5 columns, promoted (no merge),
//    ended run, missing/stale/conflicting facts, title ref, read-only, snapshot
// ---------------------------------------------------------------------------
const mainRepo = createRepo('main-slate', [
  'main', 'feat/101-challenge', 'feat/102-integ', 'feat/103-promoted', 'feat/104-capped', 'feat/105-queued',
])
const mainNow = '2026-12-20T10:30:00Z'
const mainSlateId = 'slate-reduced-demo'
const mainIssues = [
  { number: 100, title: 'Completed baseline', url: 'https://github.com/acme/demo/issues/100', verdict: 'done', candidate_files: ['a.js'], blocked_by: [] },
  { number: 101, title: 'Add board follow-up to #42', url: 'https://github.com/acme/demo/issues/101', verdict: 'valid', candidate_files: ['b.js'], blocked_by: [] },
  { number: 102, title: 'Verify integration state', url: 'https://github.com/acme/demo/issues/102', verdict: 'valid', candidate_files: ['c.js'], blocked_by: [] },
  { number: 103, title: 'Ship promoted PR', url: 'https://github.com/acme/demo/issues/103', verdict: 'handed-off', pr: 303, candidate_files: ['d.js'], blocked_by: [] },
  { number: 104, title: 'Capped challenge run', url: 'https://github.com/acme/demo/issues/104', verdict: 'valid', candidate_files: ['e.js'], blocked_by: [] },
  { number: 105, title: 'Queued next task', url: 'https://github.com/acme/demo/issues/105', verdict: 'valid', candidate_files: ['f.js'], blocked_by: [] },
]
const mainLanes = [
  { lane: 'lane-101', issue: 101, branch: 'feat/101-challenge', run_id: 'run-101', fence: ['b.js'], expansions: [] },
  { lane: 'lane-102', issue: 102, branch: 'feat/102-integ', run_id: 'run-102', fence: ['c.js'], expansions: [] },
  { lane: 'lane-104', issue: 104, branch: 'feat/104-capped', run_id: 'run-104', fence: ['e.js'], expansions: [] },
  { lane: 'lane-105', issue: 105, branch: 'feat/105-queued', run_id: 'run-105', fence: ['f.js'], expansions: [] },
]
const mainPlanDoc = makePlanDoc({
  slateId: mainSlateId,
  at: '2026-12-20T09:00:00Z',
  baseSha: mainRepo.baseHead,
  repo: 'acme/demo',
  issues: mainIssues,
  lanes: mainLanes,
  mergeQueue: [{ issue: 103, pr: 303 }],
  retainedLanes: [{
    lane: { lane: 'lane-103', issue: 103, branch: 'feat/103-promoted', run_id: 'run-103', fence: ['d.js'], expansions: [] },
    policy: interactivePlanTemplate.revisions[0].plan.policy,
    state: 'idle',
  }],
})
const mainPlan = mainPlanDoc.revisions[0].plan
save(join(mainRepo.root, 'slates', mainSlateId, 'plan.json'), mainPlanDoc)

// Lane 101: challenge with 2 adjudicated rounds of 5, decision request pending, title references #42
seedRun({
  repoCtx: mainRepo, slateId: mainSlateId, plan: mainPlan, lane: mainLanes[0],
  stage: 'challenge', adjudicated: { challenge: 2 },
  status: { state: 'decision-request', request_id: 'DR-101-push', stage: 'challenge', round: 2 },
})
// Lane 102: integration stage (projection reports integration budget as missing -> prints unknown)
seedRun({
  repoCtx: mainRepo, slateId: mainSlateId, plan: mainPlan, lane: mainLanes[1],
  stage: 'integration',
  pr: { number: 302, url: 'https://github.com/acme/demo/pull/302' },
  status: { state: 'working', stage: 'integration', round: 1 },
})
// Lane 103 (retained): promoted PR (ready-for-review) -> MUST say promoted + live check, NEVER merge
seedRun({
  repoCtx: mainRepo, slateId: mainSlateId, plan: mainPlan, lane: mainPlan.retained_lanes[0].lane,
  stage: 'integration',
  pr: { number: 303, url: 'https://github.com/acme/demo/pull/303' },
  outcome: 'ready-for-review',
  promotion: { head: mainRepo.baseHead, promoted_at: '2026-12-20T09:35:00Z', gate_fingerprint: 'fp-303' },
})
// Lane 104: ended (capped)
seedRun({
  repoCtx: mainRepo, slateId: mainSlateId, plan: mainPlan, lane: mainLanes[2],
  stage: 'challenge', adjudicated: { challenge: 5 },
  outcome: 'capped',
})
// Lane 105: undispatched (no run dir, no dispatch evidence -> queued)

const beforeSnapshot = snapshotTree(mainRepo.root)
const mainProj = loadSlateProjection({ slateId: mainSlateId, repoRoot: mainRepo.repo, now: mainNow })
assert.deepEqual(mainProj.blockers, [], `main fixture should have zero blockers: ${JSON.stringify(mainProj.blockers)}`)
const mainBoard = renderStatusBoard({ slateId: mainSlateId, repoRoot: mainRepo.repo, now: mainNow })
assert.deepEqual(snapshotTree(mainRepo.root), beforeSnapshot, 'status-board.mjs must be strictly read-only')

// Verify 4-part order strictly
const blocks = mainBoard.split('\n\n')
assert.equal(blocks.length, 4, `expected exactly 4 parts, got ${blocks.length}:\n${mainBoard}`)
assert.match(blocks[0], /^```text\n[\s\S]+\n```$/, 'part 1 must be the code-fenced slate bar')
assert.match(blocks[1], /^\| Lane \| Stage \| Track \| PR \| Next \|/, 'part 2 must be the 5-column lane table')
assert.match(blocks[2], /^Links:\n/, 'part 3 must be Links')
assert.match(blocks[3], /^Needs you:\n/, 'part 4 must be Needs you')

// Slate bar assertions: done (not merged), zero emoji in fenced block, no Codex/watcher
assert.ok(!EMOJI_RE.test(blocks[0]), `slate bar fenced block must contain zero emoji: ${blocks[0]}`)
assert.match(blocks[0], /1\/6 done/)
assert.doesNotMatch(blocks[0], /merged/i)
assert.doesNotMatch(blocks[0], /codex|watcher/i)
assert.match(blocks[0], /lanes 2\/4 · in-flight 3\/4 · 1h30m/)

// Lane table assertions
assert.doesNotMatch(blocks[1], /%/)
assert.match(blocks[1], /\| #101 Add board follow-up to #42 \| ⚔️ challenge 2\/5 \| ●●◉○○○ \| none \| answer DR-101-push \(live check\) \|/)
assert.match(blocks[1], /\| #102 Verify integration state \| 🚢 integration unknown \| ●●●●●◉ \| #302 \| await lane \(live check\) \|/)
assert.match(blocks[1], /\| #103 Ship promoted PR \| 🏁 promoted \| ●●●●●● \| #303 \| live check promoted PR \|/)
assert.match(blocks[1], /\| #104 Capped challenge run \| ⛔ ended \(capped\) \| ●●◉○○○ \| none \| check ended run \(capped\) \|/)
assert.match(blocks[1], /\| #105 Queued next task \| ⏳ queued \| ○○○○○○ \| none \| dispatch \(live check\) \|/)

// Links: includes every lane issue, PR, AND #42 from #101's title
assert.match(blocks[2], /Issue #42: https:\/\/github\.com\/acme\/demo\/issues\/42/)
assert.match(blocks[2], /Issue #101: https:\/\/github\.com\/acme\/demo\/issues\/101/)
assert.match(blocks[2], /Issue #105: https:\/\/github\.com\/acme\/demo\/issues\/105/)
assert.match(blocks[2], /PR #302: https:\/\/github\.com\/acme\/demo\/pull\/302/)
assert.match(blocks[2], /PR #303: https:\/\/github\.com\/acme\/demo\/pull\/303/)

// Needs you: promoted (never merge!), ended (capped), question — each with full URL
assert.doesNotMatch(blocks[3], /\bmerge\b/i, `Needs you must never tell operator to merge:\n${blocks[3]}`)
assert.match(blocks[3], /promoted PR #303 \(#103\): live check required — https:\/\/github\.com\/acme\/demo\/pull\/303/)
assert.match(blocks[3], /ended \(capped\) \(#104\): check outcome — https:\/\/github\.com\/acme\/demo\/issues\/104/)
assert.match(blocks[3], /question \(#101\): DR-101-push .* https:\/\/github\.com\/acme\/demo\/issues\/101/)

// Golden snapshot assertion (or update when UPDATE_SNAPSHOTS=1)
const snapFile = join(fixturesDir, 'reduced-board.snap.txt')
if (process.env.UPDATE_SNAPSHOTS === '1') {
  save(snapFile, `${mainBoard}\n`)
}
assert.ok(existsSync(snapFile), `missing golden snapshot ${snapFile}`)
assert.equal(`${mainBoard}\n`, readFileSync(snapFile, 'utf8'), 'board output drifted from reduced-board.snap.txt')
pass('4-part order, 5 columns, done-not-merged, promoted no-merge, missing budget, ended run, title ref, read-only, and golden snapshot')

// ---------------------------------------------------------------------------
// 3. Symlinked skill directory invocation (Finding 2)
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
assert.equal(symlinkRun.stdout, `${mainBoard}\n`, 'symlinked invocation must print identical board output')
pass('invocation through a symlinked skill directory prints the board')

// ---------------------------------------------------------------------------
// 4. Stale head & conflicting stage -> unknown + live check (Finding 5)
// ---------------------------------------------------------------------------
const driftRepo = createRepo('drift-slate', ['main', 'feat/201-stale', 'feat/202-conflict'])
driftRepo.git('checkout', '-q', 'feat/201-stale')
driftRepo.commit('advance branch past saved lane-status')
const advancedHead = driftRepo.git('rev-parse', 'HEAD')
driftRepo.git('checkout', '-q', 'main')
const driftSlateId = 'slate-drift'
const driftLanes = [
  { lane: 'lane-201', issue: 201, branch: 'feat/201-stale', run_id: 'run-201', fence: ['a.js'], expansions: [] },
  { lane: 'lane-202', issue: 202, branch: 'feat/202-conflict', run_id: 'run-202', fence: ['b.js'], expansions: [] },
]
const driftPlanDoc = makePlanDoc({
  slateId: driftSlateId,
  at: '2026-12-20T09:00:00Z',
  baseSha: driftRepo.baseHead,
  repo: 'acme/drift',
  issues: [
    { number: 201, title: 'Stale head lane', url: 'https://github.com/acme/drift/issues/201', verdict: 'valid', candidate_files: ['a.js'], blocked_by: [] },
    { number: 202, title: 'Conflicting stage lane', url: 'https://github.com/acme/drift/issues/202', verdict: 'valid', candidate_files: ['b.js'], blocked_by: [] },
  ],
  lanes: driftLanes,
})
const driftPlan = driftPlanDoc.revisions[0].plan
save(join(driftRepo.root, 'slates', driftSlateId, 'plan.json'), driftPlanDoc)
// Stale head: status records baseHead while branch moved to advancedHead
seedRun({
  repoCtx: driftRepo, slateId: driftSlateId, plan: driftPlan, lane: driftLanes[0],
  stage: 'challenge', statusHead: driftRepo.baseHead,
  status: { state: 'working', stage: 'challenge', round: 1 },
})
assert.notEqual(advancedHead, driftRepo.baseHead)
// Conflicting stage: run.json is in challenge, newer status claims review
seedRun({
  repoCtx: driftRepo, slateId: driftSlateId, plan: driftPlan, lane: driftLanes[1],
  stage: 'challenge', statusHead: driftRepo.baseHead,
  status: { state: 'working', stage: 'review', round: 1, updated_at: '2026-12-20T10:15:00Z' },
})
const driftBoard = renderStatusBoard({ slateId: driftSlateId, repoRoot: driftRepo.repo, now: '2026-12-20T10:30:00Z' })
assert.match(driftBoard, /\| #201 Stale head lane \| unknown \| unknown \| none \| verify live state \|/)
assert.match(driftBoard, /\| #202 Conflicting stage lane \| unknown \| unknown \| none \| verify live state \|/)
assert.match(driftBoard, /live check required \(#201\): stale-head/)
assert.match(driftBoard, /live check required \(#202\): status-stage-mismatch/)
pass('stale head and stage conflict render as unknown with verify live state')

// ---------------------------------------------------------------------------
// 5. Plan with no repo field (Finding 3) & empty Needs you
// ---------------------------------------------------------------------------
const noRepoCtx = createRepo('no-repo-slate', ['main', '935-plan', '936-fences'])
const noRepoPlanDoc = structuredClone(interactivePlanTemplate)
assert.equal(noRepoPlanDoc.revisions[0].plan.repo, undefined, 'interactive.json fixture should omit repo')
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
const noRepoBoard = renderStatusBoard({
  slateId: noRepoPlanDoc.slate_id, repoRoot: noRepoCtx.repo, now: '2026-08-29T10:00:00Z',
})
assert.match(noRepoBoard, /\| #935 /)
assert.match(noRepoBoard, /\| #936 /)
assert.match(noRepoBoard, /Needs you: none$/)
pass('plan with no repo field renders cleanly and emits Needs you: none when quiet')

// ---------------------------------------------------------------------------
// 6. Unreadable per-lane file & missing run record with dispatch evidence
//    never lose the other lanes (Findings 7 & 24)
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
  slateId: brokenSlateId,
  at: '2026-12-20T09:00:00Z',
  baseSha: brokenRepo.baseHead,
  repo: 'acme/broken',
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
seedRun({
  repoCtx: brokenRepo, slateId: brokenSlateId, plan: brokenPlan, lane: brokenLanes[0],
  stage: 'verify', status: { state: 'working', stage: 'verify', round: 0 },
})
// Lane 302: corrupt truncated run.json (blocker-only)
save(join(brokenRepo.root, 'runs', 'run-302', 'run.json'), '{not-valid-json')
// Lane 303: missing run.json, but surviving dispatch evidence (branch.json)
save(join(brokenRepo.root, 'runs', 'run-303', 'branch.json'), { version: 1, run_id: 'run-303', branch: 'feat/303-orphan' })
// Lane 304: valid run.json + brief, but corrupt truncated lane-status-a1.json (in-lanes blocker)
seedRun({
  repoCtx: brokenRepo, slateId: brokenSlateId, plan: brokenPlan, lane: brokenLanes[3],
  stage: 'implement',
})
save(join(brokenRepo.root, 'runs', 'run-304', 'lane-status-a1.json'), '{truncated')

const brokenBoard = renderStatusBoard({ slateId: brokenSlateId, repoRoot: brokenRepo.repo, now: '2026-12-20T10:00:00Z' })
assert.match(brokenBoard, /lanes unknown\/4 · in-flight unknown\/4/, 'unloaded blocker lane must mark working/in-flight unknown')
assert.match(brokenBoard, /\| #301 Healthy lane \| 🧪 verify \| ●◉○○○○ \| none \| await lane \(live check\) \|/)
assert.match(brokenBoard, /\| #302 Corrupt run lane \| ⛔ blocked \| unknown \| unknown \| resolve blocker \(live check\) \|/)
assert.match(brokenBoard, /\| #303 Orphan evidence lane \| ⛔ blocked \| unknown \| unknown \| resolve blocker \(live check\) \|/)
assert.match(brokenBoard, /\| #304 Corrupt status lane \| ⛔ blocked \| unknown \| none \| resolve blocker \(live check\) \|/)
assert.doesNotMatch(brokenBoard, /#303 Orphan evidence lane \| ⏳ queued/, 'surviving dispatch evidence must never render as queued')
assert.match(brokenBoard, /blocked \(#303\): missing run record with surviving dispatch evidence — https:\/\/github\.com\/acme\/broken\/issues\/303/)
assert.match(brokenBoard, /blocked \(#304\):.*https:\/\/github\.com\/acme\/broken\/issues\/304/)
pass('unreadable per-lane files (run.json and lane-status) and missing run record with dispatch evidence isolate into blockers without losing healthy lanes')

// ---------------------------------------------------------------------------
// 7. Cap of 0 on Track (Finding 13): omitted when unvisited, highlighted when entered
// ---------------------------------------------------------------------------
const capZeroRepo = createRepo('cap-zero-slate', ['main', 'feat/401-skip', 'feat/402-entered'])
const capZeroSlateId = 'slate-cap-zero'
const capZeroLanes = [
  { lane: 'lane-401', issue: 401, branch: 'feat/401-skip', run_id: 'run-401', fence: ['a.js'], expansions: [] },
  { lane: 'lane-402', issue: 402, branch: 'feat/402-entered', run_id: 'run-402', fence: ['b.js'], expansions: [] },
]
const capZeroPlanDoc = makePlanDoc({
  slateId: capZeroSlateId,
  at: '2026-12-20T09:00:00Z',
  baseSha: capZeroRepo.baseHead,
  repo: 'acme/capzero',
  caps: { challenge: 0, review: 2, integration: 0 },
  issues: [
    { number: 401, title: 'Zero cap omitted stages', url: 'https://github.com/acme/capzero/issues/401', verdict: 'valid', candidate_files: ['a.js'], blocked_by: [] },
    { number: 402, title: 'Zero cap entered integration', url: 'https://github.com/acme/capzero/issues/402', verdict: 'valid', candidate_files: ['b.js'], blocked_by: [] },
  ],
  lanes: capZeroLanes,
})
const capZeroPlan = capZeroPlanDoc.revisions[0].plan
save(join(capZeroRepo.root, 'slates', capZeroSlateId, 'plan.json'), capZeroPlanDoc)
// Lane 401 in verify: challenge:0 & integration:0 unvisited -> 4 stages [implement, verify, review, security] -> ●◉○○
seedRun({
  repoCtx: capZeroRepo, slateId: capZeroSlateId, plan: capZeroPlan, lane: capZeroLanes[0],
  stage: 'verify', status: { state: 'working', stage: 'verify', round: 0 },
})
// Lane 402 actually entered integration despite integration:0 -> 5 stages [implement, verify, review, security, integration] -> ●●●●◉
seedRun({
  repoCtx: capZeroRepo, slateId: capZeroSlateId, plan: capZeroPlan, lane: capZeroLanes[1],
  stage: 'integration',
  stageSequence: ['kickoff', 'claim', 'implement', 'verify', 'review', 'security', 'integration'],
  status: { state: 'working', stage: 'integration', round: 0 },
})
const capZeroBoard = renderStatusBoard({ slateId: capZeroSlateId, repoRoot: capZeroRepo.repo, now: '2026-12-20T10:00:00Z' })
assert.match(capZeroBoard, /\| #401 Zero cap omitted stages \| 🧪 verify \| ●◉○○ \| none \|/)
assert.match(capZeroBoard, /\| #402 Zero cap entered integration \| 🚢 integration unknown \| ●●●●◉ \| none \|/)
pass('Track reflects actual stage list for cap 0 (omitted when unvisited, highlighted accurately when entered)')

// ---------------------------------------------------------------------------
// 8. Projection helper direct check & SKILL.md reduced-board contract
// ---------------------------------------------------------------------------
const proj = loadSlateProjection({ slateId: mainSlateId, repoRoot: mainRepo.repo, now: mainNow })
assert.equal(renderBoardFromProjection(proj), mainBoard)
const promotedLane = proj.lanes.find(entry => entry.lane === 'lane-103')
assert.equal(promotedLane?.promotion?.head, mainRepo.baseHead)
assert.ok(Array.isArray(proj.lanes[0].stages_visited) && proj.lanes[0].stages_visited.length > 0)
assert.equal(proj.undispatched[0].issue.number, 105)

// Summary/blocker references (including cross-repo and PR refs) also appear in Links
const summaryProj = structuredClone(proj)
summaryProj.blockers.push({
  lane: 'lane-999',
  run_id: 'run-999',
  issue: { number: 999, repo: 'acme/demo', title: 'Summary link test', url: 'https://github.com/acme/demo/issues/999' },
  reason: 'waiting on other/repo#77 and PR #88',
})
const summaryBoard = renderBoardFromProjection(summaryProj)
assert.match(summaryBoard, /Issue other\/repo#77: https:\/\/github\.com\/other\/repo\/issues\/77/)
assert.match(summaryBoard, /PR acme\/demo#88: https:\/\/github\.com\/acme\/demo\/pull\/88/)

const skillText = readFileSync(join(sourceRoot, 'ai/skills/universal/orchestrate/SKILL.md'), 'utf8')
const statusBoardSection = skillText.split('### Status board')[1]?.split('\n\nResolve the shared run directory')[0] ?? ''
assert.match(statusBoardSection, /assets\/status-board\.mjs/)
assert.match(statusBoardSection, /dev-flow-monitor\.sh resume/)
assert.match(statusBoardSection, /unchanged/)
assert.match(statusBoardSection, /cadence interval/)
assert.match(statusBoardSection, /every lane state change/)
assert.match(statusBoardSection, /status_board_cadence_minutes/)
assert.match(statusBoardSection, /`30` minutes/)
assert.match(statusBoardSection, /Needs you: none/)
assert.doesNotMatch(statusBoardSection, /--style|cards-only|table-only|attention cards/i)
pass('projection helpers and orchestrate SKILL.md reduced-board contract verified')

console.log('=== All status-board tests passed ===')
NODE
