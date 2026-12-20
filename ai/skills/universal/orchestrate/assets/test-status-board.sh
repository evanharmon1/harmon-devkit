#!/usr/bin/env bash
# Offline snapshot and invariant tests for the read-only status board renderer.
set -euo pipefail

asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$asset_dir/../../../../.." && pwd -P)"
update_snapshots="${UPDATE_STATUS_BOARD_SNAPSHOTS:-0}"

node --input-type=module - "$asset_dir" "$repo_root" "$update_snapshots" <<'NODE'
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { execFileSync, spawnSync } from 'node:child_process'
import {
  mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { join, relative } from 'node:path'
import { pathToFileURL } from 'node:url'

const [assetDir, repoRoot, updateFlag] = process.argv.slice(2)
const updateSnapshots = updateFlag === '1'
const boardScript = join(assetDir, 'status-board.mjs')
const resumeScript = join(assetDir, 'resume-slate.mjs')
const fixturesDir = join(assetDir, 'fixtures', 'status-board')
const supportDir = join(assetDir, '..', '..', 'dev-flow-support', 'assets')

const {
  ATTENTION_RULES,
  GLYPHS,
  LANE_TABLE_COLUMNS,
  PART_ORDER,
  SESSION_DEFAULTS,
  STYLES,
  projectStatusBoard,
  renderStatusBoard,
  resolveSessionDefaults,
} = await import(pathToFileURL(boardScript))
const { chainDigest } = await import(pathToFileURL(join(supportDir, 'run-record.mjs')))

const EMOJI_RE = /\p{Extended_Pictographic}|\uFE0F|\u200D/u
const SHA_A = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
const SHA_B = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
const SHA_C = 'cccccccccccccccccccccccccccccccccccccccc'

function git(cwd, ...args) {
  return execFileSync('git', ['-C', cwd, ...args], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  }).trim()
}

function makeTempRepo() {
  const dir = mkdtempSync(join(tmpdir(), 'status-board-test-'))
  git(dir, 'init', '-b', 'main')
  git(dir, 'config', 'user.email', 'test@example.com')
  git(dir, 'config', 'user.name', 'Test User')
  writeFileSync(join(dir, 'README.md'), 'fixture\n')
  git(dir, 'add', 'README.md')
  git(dir, 'commit', '-m', 'chore: init')
  const baseSha = git(dir, 'rev-parse', 'HEAD')
  const stateDir = join(dir, '.git', 'dev-flow-v2')
  mkdirSync(stateDir, { recursive: true })
  return { dir, baseSha, stateDir }
}

function writeJson(file, value) {
  mkdirSync(join(file, '..'), { recursive: true })
  writeFileSync(file, `${JSON.stringify(value, null, 2)}\n`)
}

function writePlan(stateDir, slateId, createdAt, plan) {
  const normalizedPlan = {
    overlaps: [],
    ...plan,
    dispatcher: {
      kind: 'interactive',
      foreman_max_parallel: null,
      parallel_cap: plan.dispatcher?.parallel_cap ?? 3,
      ...plan.dispatcher,
    },
    issues: plan.issues.map(entry => ({
      ...entry,
      candidate_files: entry.verdict === 'done'
        ? (entry.candidate_files ?? [])
        : (entry.candidate_files?.length ? entry.candidate_files : [`docs/issue-${entry.number}.md`]),
    })),
    lanes: plan.lanes.map(lane => ({
      expansions: [],
      ...lane,
      fence: [`docs/issue-${lane.issue}.md`],
    })),
  }
  const planFile = join(stateDir, 'slates', slateId, 'plan.json')
  const revision = {
    seq: 0,
    prev_digest: 'genesis',
    at: createdAt,
    reason: 'initial slate',
    plan: normalizedPlan,
  }
  revision.digest = chainDigest(revision, 'genesis')
  writeJson(planFile, {
    schema: 1,
    slate_id: slateId,
    revisions: [revision],
  })
}

function makeTransitions(startedAt, targetStage, targetEnteredAt, targetExit = null, skipChallenge = false) {
  const fullOrder = skipChallenge
    ? ['kickoff', 'claim', 'implement', 'verify', 'review', 'security', 'integration']
    : ['kickoff', 'claim', 'implement', 'verify', 'challenge', 'review', 'security', 'integration']
  const idx = fullOrder.indexOf(targetStage)
  assert.ok(idx >= 0, `unknown targetStage: ${targetStage}`)
  const startMs = Date.parse(startedAt)
  const list = []
  for (let i = 0; i <= idx; i += 1) {
    const stage = fullOrder[i]
    const entered = i === idx ? targetEnteredAt : new Date(startMs + i * 60000).toISOString().replace('.000Z', 'Z')
    const entry = { stage, entered_at: entered }
    if (i < idx) entry.exit = 'completed'
    else if (targetExit) entry.exit = targetExit
    list.push(entry)
  }
  return list
}

function writeRun(stateDir, slateId, runId, branch, opts = {}) {
  const runDir = join(stateDir, 'runs', runId)
  mkdirSync(runDir, { recursive: true })
  writeFileSync(join(runDir, 'owner-slate'), `${slateId}\n`)
  writeJson(join(runDir, 'branch.json'), { version: 1, run_id: runId, branch })
  const startedAt = opts.started_at ?? '2026-12-20T04:00:00Z'
  const stageTransitions = opts.stage_transitions ?? makeTransitions(
    startedAt,
    opts.stage ?? 'implement',
    opts.stage_entered_at ?? startedAt,
    opts.stage_exit ?? null,
    Boolean(opts.skip_challenge),
  )
  const receipts = stageTransitions
    .filter(t => ['challenge', 'review', 'integration'].includes(t.stage))
    .map(t => ({ kind: 'transition', stage: t.stage, entered_at: t.entered_at }))
  const pr = opts.pr ?? null
  const prBindings = []
  if (pr) {
    const boundAt = opts.pr_bound_at ?? stageTransitions.at(-1).entered_at
    const fields = { number: pr.number, url: pr.url, bound_at: boundAt }
    prBindings.push({ seq: 0, ...fields, prev_digest: 'genesis', digest: chainDigest(fields, 'genesis') })
  }
  const outcome = opts.outcome ?? null
  const outcomeTransitions = []
  if (outcome) {
    const at = opts.outcome_at ?? stageTransitions.at(-1).entered_at
    const fields = { outcome, at }
    outcomeTransitions.push({ seq: 0, ...fields, prev_digest: 'genesis', digest: chainDigest(fields, 'genesis') })
  }
  const doc = {
    schema: 2,
    run_id: runId,
    initiated_by: 'human',
    started_at: startedAt,
    stage_transitions: stageTransitions,
    receipts,
    interventions: [],
    outcome,
    pr,
    evidence_comments: [],
    evidence_registrations: [],
    pr_bindings: prBindings,
    outcome_transitions: outcomeTransitions,
    settlements: opts.settlements ?? [],
    promotion: opts.promotion ?? null,
  }
  if (opts.checker_cycle_receipts) doc.checker_cycle_receipts = opts.checker_cycle_receipts
  writeJson(join(runDir, 'run.json'), doc)
  return runDir
}

function writeBrief(stateDir, slateId, runId, nonce, facts) {
  const file = join(stateDir, 'slates', slateId, 'orchestrator', runId, nonce, 'lane-brief.md')
  mkdirSync(join(file, '..'), { recursive: true })
  const content = [
    `# Lane brief — ${runId}`,
    '',
    '<!-- BEGIN SCHEMA-BOUND ENVELOPE FACTS -->',
    '',
    '```json',
    JSON.stringify(facts),
    '```',
    '',
    '<!-- END SCHEMA-BOUND ENVELOPE FACTS -->',
    '',
  ].join('\n')
  writeFileSync(file, content)
}

function writeLaneStatus(runDir, nonce, doc) {
  writeJson(join(runDir, `lane-status-${nonce}.json`), {
    state: 'working',
    seq: 1,
    request_id: null,
    stage: 'implement',
    round: 0,
    head: SHA_A,
    updated_at: '2026-12-20T07:00:00Z',
    summary: 'in progress',
    ...doc,
  })
}

function writeAdjudication(runDir, runId, stage, round, entries) {
  writeJson(join(runDir, 'adjudications', `${stage}-r${round}.json`), {
    schema: 2,
    run_id: runId,
    stage,
    round,
    reviewed_head: SHA_A,
    adjudications: entries,
  })
}

function writePass(runDir, filename, doc) {
  writeJson(join(runDir, 'passes', filename), doc)
}

function makePolicy(overrides = {}) {
  return {
    rigor: 'standard',
    rigor_source: 'default',
    caps: {
      challenge: 3,
      review: 3,
      integration: 3,
      remediation: 3,
      min_rounds: 1,
      wall_clock_min: 360,
    },
    breadth: {
      max_agent_runs: 12,
      max_parallel_agents: 3,
      max_in_flight: 9,
    },
    strategy: 'plan',
    strategy_source: 'default_strategy',
    role_tiers: {
      orchestrator: 'apex',
      implementer: 'standard',
      challenger: 'standard',
      reviewer: 'standard',
      integrator: 'economy',
    },
    operator_pins: [],
    ...overrides,
  }
}

function snapshotTree(rootDir) {
  const out = new Map()
  function walk(dir) {
    for (const name of readdirSync(dir).sort()) {
      const full = join(dir, name)
      const st = statSync(full)
      if (st.isDirectory()) {
        walk(full)
      } else {
        const hash = createHash('sha256').update(readFileSync(full)).digest('hex')
        out.set(relative(rootDir, full), `${st.size}:${hash}`)
      }
    }
  }
  walk(rootDir)
  return out
}

function parseBoardParts(output) {
  const blocks = output.trimEnd().split('\n\n')
  const located = []
  let idx = 0
  for (const block of blocks) {
    if (idx === 0 && !block.startsWith('| ') && !block.startsWith('╭─') && !block.startsWith('Links') && !block.startsWith('Needs you')) {
      located.push({ kind: 'slate-bar', block })
    } else if (block.startsWith('| ')) {
      located.push({ kind: 'lane-table', block })
    } else if (block.startsWith('╭─ ')) {
      const firstLine = block.split('\n')[0]
      const isAttention = ATTENTION_RULES.some(rule => firstLine.startsWith(`╭─ ${rule}: `))
      located.push({ kind: isAttention ? 'attention-cards' : 'lane-cards', block })
    } else if (block.startsWith('Links\n') || block === 'Links') {
      located.push({ kind: 'links', block })
    } else if (block.startsWith('Needs you:')) {
      located.push({ kind: 'needs-you', block })
    } else {
      throw new Error(`unrecognized board block:\n${block}`)
    }
    idx += 1
  }
  return located
}

function assertPartOrder(output, style) {
  const parts = parseBoardParts(output)
  assert.ok(parts.length >= 3, 'board must have at least slate-bar, links, needs-you')
  assert.equal(parts[0].kind, 'slate-bar', 'slate-bar must be first')
  assert.equal(parts.at(-1).kind, 'needs-you', 'needs-you must be last')
  const orderMap = {
    'slate-bar': 0,
    'lane-table': 1,
    'lane-cards': 1,
    'attention-cards': 2,
    'links': 3,
    'needs-you': 4,
  }
  let prevRank = -1
  let sawTable = false
  let sawLaneCards = false
  let sawAttention = false
  let sawLinks = false
  for (const part of parts) {
    const rank = orderMap[part.kind]
    assert.ok(rank >= prevRank, `part ${part.kind} appeared out of fixed order`)
    if (part.kind === 'slate-bar' || part.kind === 'lane-table' || part.kind === 'links' || part.kind === 'needs-you') {
      assert.ok(rank > prevRank, `duplicate singleton part ${part.kind}`)
    }
    prevRank = rank
    if (part.kind === 'lane-table') sawTable = true
    if (part.kind === 'lane-cards') sawLaneCards = true
    if (part.kind === 'attention-cards') sawAttention = true
    if (part.kind === 'links') sawLinks = true
  }
  assert.ok(sawLinks, 'links part must be present')
  if (style === 'table-only') {
    assert.ok(sawTable, 'table-only must include lane-table')
    assert.ok(!sawLaneCards, 'table-only must not include lane-cards')
    assert.ok(!sawAttention, 'table-only must not include attention-cards')
  } else if (style === 'cards-only') {
    assert.ok(!sawTable, 'cards-only must not include lane-table')
    assert.ok(sawLaneCards, 'cards-only must include lane-cards')
  } else {
    assert.ok(sawTable, 'combined must include lane-table')
    assert.ok(!sawLaneCards, 'combined must not include lane-cards')
  }
  assert.doesNotMatch(output, /since the last board/i, 'must not contain a "since the last board" section')
  return parts
}

function assertBoardInvariants(output, style, expectedLaneCount) {
  const parts = assertPartOrder(output, style)
  // No emoji in any aligned fixed-width block (slate bar, lane cards, attention cards).
  for (const part of parts) {
    if (part.kind === 'slate-bar' || part.kind === 'lane-cards' || part.kind === 'attention-cards') {
      assert.ok(!EMOJI_RE.test(part.block), `emoji found inside fixed-width ${part.kind}:\n${part.block}`)
    }
    if (part.kind === 'lane-cards' || part.kind === 'attention-cards') {
      const lines = part.block.split('\n')
      const widths = new Set(lines.map(l => [...l].length))
      assert.equal(widths.size, 1, `misaligned box widths in ${part.kind}:\n${part.block}`)
    }
  }
  // Exact 11 columns in lane table whenever table is rendered.
  const tablePart = parts.find(p => p.kind === 'lane-table')
  if (tablePart) {
    const rows = tablePart.block.split('\n')
    assert.equal(rows.length, expectedLaneCount + 2, 'table must have header, divider, and one row per lane')
    const splitCells = row => row.slice(2, -2).split(' | ')
    assert.deepEqual(splitCells(rows[0]), [...LANE_TABLE_COLUMNS], 'lane table columns must match fixed 11-column order')
    for (const row of rows.slice(2)) {
      const cells = splitCells(row)
      assert.equal(cells.length, 11, `expected 11 cells, got ${cells.length}: ${row}`)
      // Track column (index 3) uses only ●, ◉, ○ and never shows %.
      assert.match(cells[3], /^[●◉○]+$/, `invalid track cell: ${cells[3]}`)
      assert.ok(!cells[3].includes('%'), `track must never show percentage: ${cells[3]}`)
    }
  }
  // Every #N named anywhere before Links must have a matching full URL in Links.
  const linksPart = parts.find(p => p.kind === 'links')
  const linksMap = new Map()
  for (const line of linksPart.block.split('\n').slice(1)) {
    const m = line.match(/^  (#\d+) (https:\/\/\S+)$/)
    if (m) linksMap.set(m[1], m[2])
  }
  const beforeLinks = parts.filter(p => p.kind !== 'links' && p.kind !== 'needs-you').map(p => p.block).join('\n')
  for (const match of beforeLinks.matchAll(/(?:^|[^A-Za-z0-9/])(#\d+)\b/g)) {
    assert.ok(linksMap.has(match[1]), `reference ${match[1]} missing full URL in Links:\n${linksPart.block}`)
  }
  // Every non-empty Needs you entry carries a full URL on the same line.
  const needsPart = parts.find(p => p.kind === 'needs-you')
  if (needsPart.block !== 'Needs you: none') {
    const needLines = needsPart.block.startsWith('Needs you:\n')
      ? needsPart.block.split('\n').slice(1)
      : [needsPart.block]
    for (const line of needLines) {
      assert.match(line, /https:\/\/\S+/, `needs-you line missing full URL: ${line}`)
    }
  }
}

function assertSnapshot(name, actual) {
  const file = join(fixturesDir, `${name}.snap.txt`)
  if (updateSnapshots) {
    mkdirSync(fixturesDir, { recursive: true })
    writeFileSync(file, actual)
    return
  }
  const expected = readFileSync(file, 'utf8')
  assert.equal(actual, expected, `snapshot mismatch for ${name} (${file})`)
}

// ---------------------------------------------------------------------------
// Fixture 1: Standard 3-lane slate (ready PR, integration w/ 2 P2, stalled)
// ---------------------------------------------------------------------------
function buildStandardSlate(repo) {
  const { baseSha, stateDir } = repo
  const slateId = 'm7m2-v3'
  const ownerRepo = 'example/devkit'
  const policy = makePolicy()
  writePlan(stateDir, slateId, '2026-12-20T04:00:00Z', {
    repo: ownerRepo,
    base_sha: baseSha,
    policy,
    dispatcher: { parallel_cap: 3 },
    issues: [
      { number: 2230, title: '(ci): Pin action SHAs', url: `https://github.com/${ownerRepo}/issues/2230`, verdict: 'done', candidate_files: [], blocked_by: [] },
      { number: 2238, title: '(foreman): Fleet pin alignment', url: `https://github.com/${ownerRepo}/issues/2238`, verdict: 'valid', candidate_files: [], blocked_by: [] },
      { number: 2272, title: '(run-record): Lock recovery hardening', url: `https://github.com/${ownerRepo}/issues/2272`, verdict: 'valid', candidate_files: [], blocked_by: [] },
      { number: 872, title: '(docs): Doc map refresh', url: `https://github.com/${ownerRepo}/issues/872`, verdict: 'valid', candidate_files: [], blocked_by: [] },
    ],
    lanes: [
      { lane: 'lane-2238', issue: 2238, branch: 'feat/2238-fleet-pin', run_id: 'run-2238', fence: ['README.md'] },
      { lane: 'lane-2272', issue: 2272, branch: 'fix/2272-lock-recovery', run_id: 'run-2272', fence: ['README.md'] },
      { lane: 'lane-872', issue: 872, branch: 'docs/872-doc-map', run_id: 'run-872', fence: ['README.md'] },
    ],
  })

  // Lane 1: ready PR #2496 (0 behind main), Sol model
  const run1 = writeRun(stateDir, slateId, 'run-2238', 'feat/2238-fleet-pin', {
    started_at: '2026-12-20T04:05:00Z',
    stage: 'integration',
    stage_entered_at: '2026-12-20T05:10:00Z',
    stage_exit: 'ready-for-review',
    outcome: 'ready-for-review',
    pr: { number: 2496, url: `https://github.com/${ownerRepo}/pull/2496` },
    promotion: { head: SHA_A, promoted_at: '2026-12-20T05:10:00Z', gate_fingerprint: 'fp-1' },
    checker_cycle_receipts: [{ digest: '0'.repeat(64), at: '2026-12-20T05:00:00Z' }],
  })
  writeBrief(stateDir, slateId, 'run-2238', 'a1', {
    run_id: 'run-2238', branch: 'feat/2238-fleet-pin', generation: 1, harness: 'claude-code',
    model: 'claude-sol-4', sentinels: { attempt_nonce: 'a1' },
  })
  writePass(run1, 'challenge-r1-codex.json', { role: 'challenger', stage: 'challenge', round: 1, slot: 'codex', producer: { harness: 'codex-cli', model: 'gpt-5.4' } })
  writePass(run1, 'review-r1-codex.json', { role: 'reviewer', stage: 'review', round: 1, slot: 'codex', producer: { harness: 'codex-cli', model: 'gpt-5.4' } })

  // Lane 2: integration 1/3, PR #2501, 2 P2 deferred, Opus model
  const run2 = writeRun(stateDir, slateId, 'run-2272', 'fix/2272-lock-recovery', {
    started_at: '2026-12-20T05:30:00Z',
    stage: 'integration',
    stage_entered_at: '2026-12-20T06:58:00Z',
    pr: { number: 2501, url: `https://github.com/${ownerRepo}/pull/2501` },
    checker_cycle_receipts: [{ digest: '1'.repeat(64), at: '2026-12-20T07:01:00Z' }],
  })
  writeBrief(stateDir, slateId, 'run-2272', 'a1', {
    run_id: 'run-2272', branch: 'fix/2272-lock-recovery', generation: 1, harness: 'claude-code',
    model: 'claude-opus-4-6', sentinels: { attempt_nonce: 'a1' },
  })
  writeLaneStatus(run2, 'a1', {
    state: 'working', stage: 'integration', round: 1, updated_at: '2026-12-20T07:09:00Z', summary: 'awaiting codex',
  })
  writeAdjudication(run2, 'run-2272', 'review', 1, [
    {
      finding_id: 'review-r1-codex-1', reviewer_priority: 'P2', adjudicated_priority: 'P2',
      disposition: 'defer', reason: 'non-blocking polish', evidence: 'verified', override: null,
    },
    {
      finding_id: 'review-r1-codex-2', reviewer_priority: 'P2', adjudicated_priority: 'P2',
      disposition: 'defer', reason: 'edge hardening', evidence: 'verified', override: null,
    },
  ])
  writePass(run2, 'review-r1-codex.json', { role: 'reviewer', stage: 'review', round: 1, slot: 'codex', producer: { harness: 'codex-cli', model: 'gpt-5.4' } })

  // Lane 3: implement, quiet 31m (>30m stall threshold), Opus model
  const run3 = writeRun(stateDir, slateId, 'run-872', 'docs/872-doc-map', {
    started_at: '2026-12-20T06:35:00Z',
    stage: 'implement',
    stage_entered_at: '2026-12-20T06:39:00Z',
  })
  writeBrief(stateDir, slateId, 'run-872', 'a1', {
    run_id: 'run-872', branch: 'docs/872-doc-map', generation: 1, harness: 'claude-code',
    model: 'claude-opus-4-6', sentinels: { attempt_nonce: 'a1' },
  })
  writeLaneStatus(run3, 'a1', {
    state: 'working', stage: 'implement', round: 0, updated_at: '2026-12-20T06:39:00Z', summary: 'editing doc map',
  })

  // Watcher state for standard slate
  const nowSec = Math.floor(Date.parse('2026-12-20T07:10:00Z') / 1000)
  const watchLines = [
    `HEARTBEAT\trun\t${nowSec - 60}\t\t`,
    `CI\t${ownerRepo}#2496\t${SHA_A}:[{"name":"verify","conclusion":"SUCCESS"}]\t`,
    `BEHIND\t${ownerRepo}#2496\t${SHA_B}:${SHA_A}:0\t`,
    `CI\t${ownerRepo}#2501\t${SHA_B}:[{"name":"verify","conclusion":"SUCCESS"}]\t`,
    `PROGRESS\tlane-2272:a1\tfp1\t${nowSec - 60}\t0`,
    `PROGRESS\tlane-872:a1\tfp2\t${nowSec - 31 * 60}\t1`,
  ]
  writeFileSync(join(stateDir, 'slates', slateId, 'lane-watch.state'), `${watchLines.join('\n')}\n`)
  return { slateId, now: '2026-12-20T07:10:00Z' }
}

// ---------------------------------------------------------------------------
// Fixture 2: 6-lane slate with long titles, emoji in titles, all 5 attention rules
// ---------------------------------------------------------------------------
function buildSixLaneSlate(repo) {
  const { baseSha, stateDir } = repo
  const slateId = 'orch-ux-six-lanes'
  const ownerRepo = 'example/devkit'
  const policy = makePolicy({
    rigor: 'deep',
    rigor_source: 'operator',
    caps: { challenge: 2, review: 2, integration: 3, remediation: 3, min_rounds: 1, wall_clock_min: 120 },
    breadth: { max_agent_runs: 20, max_parallel_agents: 6, max_in_flight: 6 },
  })
  writePlan(stateDir, slateId, '2026-12-20T04:00:00Z', {
    repo: ownerRepo,
    base_sha: baseSha,
    policy,
    dispatcher: { parallel_cap: 6 },
    issues: [
      {
        number: 2511,
        title: '(devflow-policy): Add a comprehensive session-defaults configuration table for orchestrate intake answers 🚀',
        url: `https://github.com/${ownerRepo}/issues/2511`,
        verdict: 'valid', candidate_files: [], blocked_by: [],
      },
      {
        number: 2512,
        title: '(kickoff): Share one unified session preflight with orchestrate and report all blockers before asking',
        url: `https://github.com/${ownerRepo}/issues/2512`,
        verdict: 'valid', candidate_files: [], blocked_by: [],
      },
      {
        number: 2513,
        title: '(orchestrate): Show a complete file-overlap matrix preview | before the operator picks a parallel lane count',
        url: `https://github.com/${ownerRepo}/issues/2513`,
        verdict: 'valid', candidate_files: [], blocked_by: [],
      },
      {
        number: 2514,
        title: '(orchestrate): Ask the operator for session settings interactively when the slash command starts',
        url: `https://github.com/${ownerRepo}/issues/2514`,
        verdict: 'valid', candidate_files: [], blocked_by: [],
      },
      {
        number: 2515,
        title: '(orchestrate): Render the operator status board from durable slate state in one fixed layout with URLs',
        url: `https://github.com/${ownerRepo}/issues/2515`,
        verdict: 'valid', candidate_files: [], blocked_by: [],
      },
      {
        number: 2516,
        title: '(dev-loop): Extend the status glyph legend and add diff-colored event banners for operator milestones',
        url: `https://github.com/${ownerRepo}/issues/2516`,
        verdict: 'valid', candidate_files: [], blocked_by: [],
      },
    ],
    lanes: [
      { lane: 'lane-2511', issue: 2511, branch: 'feat/2511-session-defaults', run_id: 'run-2511', fence: ['README.md'] },
      { lane: 'lane-2512', issue: 2512, branch: 'feat/2512-preflight', run_id: 'run-2512', fence: ['README.md'] },
      { lane: 'lane-2513', issue: 2513, branch: 'feat/2513-overlap-preview', run_id: 'run-2513', fence: ['README.md'] },
      { lane: 'lane-2514', issue: 2514, branch: 'feat/2514-intake-questions', run_id: 'run-2514', fence: ['README.md'] },
      { lane: 'lane-2515', issue: 2515, branch: 'feat/2515-status-board', run_id: 'run-2515', fence: ['README.md'] },
      { lane: 'lane-2516', issue: 2516, branch: 'feat/2516-glyphs-banners', run_id: 'run-2516', fence: ['README.md'] },
    ],
  })

  // 1. Ready-to-merge PR #2601 (emoji in title stripped from fixed-width blocks!)
  writeRun(stateDir, slateId, 'run-2511', 'feat/2511-session-defaults', {
    started_at: '2026-12-20T04:05:00Z',
    stage: 'integration',
    stage_entered_at: '2026-12-20T06:00:00Z',
    stage_exit: 'ready-for-review',
    outcome: 'ready-for-review',
    pr: { number: 2601, url: `https://github.com/${ownerRepo}/pull/2601` },
    promotion: { head: SHA_A, promoted_at: '2026-12-20T06:00:00Z', gate_fingerprint: 'fp-2511' },
  })
  writeBrief(stateDir, slateId, 'run-2511', 'a1', {
    run_id: 'run-2511', branch: 'feat/2511-session-defaults', generation: 1, harness: 'antigravity',
    model: 'gemini-4-neon-high', sentinels: { attempt_nonce: 'a1' },
  })

  // 2. Stalled lane (quiet 45m > 30m)
  const r2 = writeRun(stateDir, slateId, 'run-2512', 'feat/2512-preflight', {
    started_at: '2026-12-20T05:30:00Z',
    stage: 'implement',
    stage_entered_at: '2026-12-20T05:35:00Z',
  })
  writeBrief(stateDir, slateId, 'run-2512', 'a1', {
    run_id: 'run-2512', branch: 'feat/2512-preflight', generation: 1, harness: 'claude-code',
    model: 'claude-opus-4-6', sentinels: { attempt_nonce: 'a1' },
  })
  writeLaneStatus(r2, 'a1', { state: 'working', stage: 'implement', round: 0, updated_at: '2026-12-20T06:25:00Z', summary: 'working' })

  // 3. Blocked lane (also has pipe `|` in issue title!)
  const r3 = writeRun(stateDir, slateId, 'run-2513', 'feat/2513-overlap-preview', {
    started_at: '2026-12-20T06:00:00Z',
    stage: 'verify',
    stage_entered_at: '2026-12-20T06:40:00Z',
  })
  writeBrief(stateDir, slateId, 'run-2513', 'a1', {
    run_id: 'run-2513', branch: 'feat/2513-overlap-preview', generation: 1, harness: 'codex-cli',
    model: 'gpt-5.4', sentinels: { attempt_nonce: 'a1' },
  })
  writeLaneStatus(r3, 'a1', { state: 'blocked', stage: 'verify', round: 0, updated_at: '2026-12-20T07:05:00Z', summary: 'fence expansion required for validator 🔥' })

  // 4. Past-deadline lane (started 04:00, wall_clock_min 120 -> deadline 06:00, now 07:10 = 1h10m overdue)
  const r4 = writeRun(stateDir, slateId, 'run-2514', 'feat/2514-intake-questions', {
    started_at: '2026-12-20T04:00:00Z',
    stage: 'review',
    stage_entered_at: '2026-12-20T06:50:00Z',
  })
  writeBrief(stateDir, slateId, 'run-2514', 'a1', {
    run_id: 'run-2514', branch: 'feat/2514-intake-questions', generation: 1, harness: 'claude-code',
    model: 'claude-sonnet-4-6', sentinels: { attempt_nonce: 'a1' },
  })
  writeLaneStatus(r4, 'a1', { state: 'working', stage: 'review', round: 1, updated_at: '2026-12-20T07:08:00Z', summary: 'fixing review feedback' })

  // 5. Cap reached with P1 still open (challenge cap=2, round=2, 1 P1 open)
  const r5 = writeRun(stateDir, slateId, 'run-2515', 'feat/2515-status-board', {
    started_at: '2026-12-20T06:10:00Z',
    stage: 'challenge',
    stage_entered_at: '2026-12-20T06:40:00Z',
  })
  writeBrief(stateDir, slateId, 'run-2515', 'a1', {
    run_id: 'run-2515', branch: 'feat/2515-status-board', generation: 1, harness: 'antigravity',
    model: 'gemini-4-neon-high', sentinels: { attempt_nonce: 'a1' },
  })
  writeLaneStatus(r5, 'a1', {
    state: 'working', stage: 'challenge', round: 2, updated_at: '2026-12-20T07:05:00Z', summary: 'challenge cap reached',
  })
  writeAdjudication(r5, 'run-2515', 'challenge', 1, [
    {
      finding_id: 'challenge-r1-codex-1', reviewer_priority: 'P1', adjudicated_priority: 'P1',
      disposition: 'fix', reason: 'initial defect', evidence: 'status-board.mjs:10', override: null,
    },
  ])
  writeAdjudication(r5, 'run-2515', 'challenge', 2, [
    {
      finding_id: 'challenge-r2-codex-1', reviewer_priority: 'P1', adjudicated_priority: 'P1',
      disposition: 'fix', reason: 'missing null check', evidence: 'status-board.mjs:42', override: null,
    },
  ])
  writePass(r5, 'challenge-r1-codex.json', { role: 'challenger', stage: 'challenge', round: 1, slot: 'codex', producer: { harness: 'codex-cli', model: 'gpt-5.4' } })
  writePass(r5, 'challenge-r2-codex.json', { role: 'challenger', stage: 'challenge', round: 2, slot: 'codex', producer: { harness: 'codex-cli', model: 'gpt-5.4' } })

  // 6. Question waiting on operator (decision-request)
  const r6 = writeRun(stateDir, slateId, 'run-2516', 'feat/2516-glyphs-banners', {
    started_at: '2026-12-20T06:30:00Z',
    stage: 'implement',
    stage_entered_at: '2026-12-20T06:35:00Z',
  })
  writeBrief(stateDir, slateId, 'run-2516', 'a1', {
    run_id: 'run-2516', branch: 'feat/2516-glyphs-banners', generation: 1, harness: 'claude-code',
    model: 'claude-fable-5-2', sentinels: { attempt_nonce: 'a1' },
  })
  writeLaneStatus(r6, 'a1', {
    state: 'decision-request', request_id: 'DR-2516-1', stage: 'implement', round: 0,
    updated_at: '2026-12-20T07:06:00Z', summary: 'confirm banner width limit before coding',
  })

  const nowSec = Math.floor(Date.parse('2026-12-20T07:10:00Z') / 1000)
  const watchLines = [
    `HEARTBEAT\trun\t${nowSec - 30}\t\t`,
    `CI\t${ownerRepo}#2601\t${SHA_A}:[{"name":"verify","conclusion":"SUCCESS"}]\t`,
    `BEHIND\t${ownerRepo}#2601\t${SHA_C}:${SHA_A}:1\t`,
    `CI\t${ownerRepo}#2605\t${SHA_B}:[{"name":"verify","conclusion":"FAILURE"}]\t`,
    `PROGRESS\tlane-2512:a1\tfp12\t${nowSec - 45 * 60}\t1`,
    `PROGRESS\tlane-2513:a1\tfp13\t${nowSec - 5 * 60}\t0`,
    `PROGRESS\tlane-2514:a1\tfp14\t${nowSec - 2 * 60}\t0`,
    `PROGRESS\tlane-2516:a1\tfp16\t${nowSec - 4 * 60}\t0`,
  ]
  writeFileSync(join(stateDir, 'slates', slateId, 'lane-watch.state'), `${watchLines.join('\n')}\n`)
  return { slateId, now: '2026-12-20T07:10:00Z' }
}

// ===========================================================================
// Run tests
// ===========================================================================
const repo1 = makeTempRepo()
const repo2 = makeTempRepo()
const repoQuiet = makeTempRepo()
try {
  // 1. Standard slate snapshots & read-only CLI proof (AC1, AC2, AC3, AC4, AC6, AC8, AC9)
  const std = buildStandardSlate(repo1)
  const beforeTree = snapshotTree(repo1.dir)
  for (const style of STYLES) {
    const child = spawnSync(process.execPath, [
      boardScript, '--slate', std.slateId, '--repo-root', repo1.dir, '--now', std.now, '--style', style,
    ], { encoding: 'utf8' })
    assert.equal(child.status, 0, `CLI failed for standard ${style}: ${child.stderr}`)
    assertBoardInvariants(child.stdout, style, 3)
    assertSnapshot(`standard-${style}`, child.stdout)
  }
  const afterTree = snapshotTree(repo1.dir)
  assert.deepEqual(afterTree, beforeTree, 'renderer must be strictly read-only and write nothing')

  // 2. Six-lane slate with long titles & all 5 attention rules (AC5, AC6, AC8, AC9)
  const six = buildSixLaneSlate(repo2)
  const sixProj = projectStatusBoard({ slate: six.slateId, repoRoot: repo2.dir, now: six.now })
  const seenRules = new Set(sixProj.attention_cards.map(c => c.rule))
  assert.deepEqual([...seenRules].sort(), [...ATTENTION_RULES].sort(), `all five attention rules must be covered; got cards: ${JSON.stringify(sixProj.attention_cards)}`)
  for (const style of STYLES) {
    const child = spawnSync(process.execPath, [
      boardScript, '--slate', six.slateId, '--repo-root', repo2.dir, '--now', six.now, '--style', style,
    ], { encoding: 'utf8' })
    assert.equal(child.status, 0, `CLI failed for six-lanes ${style}: ${child.stderr}`)
    assertBoardInvariants(child.stdout, style, 6)
    assertSnapshot(`six-lanes-${style}`, child.stdout)
  }

  // 3. Part-order test MUST fail when any part moves (AC2)
  const baseline = renderStatusBoard(sixProj, 'combined')
  const blocks = baseline.trimEnd().split('\n\n')
  const swapped = [...blocks.slice(0, -2), blocks.at(-1), blocks.at(-2)].join('\n\n') + '\n'
  assert.throws(() => assertPartOrder(swapped, 'combined'), /needs-you must be last|out of fixed order/)

  // 4. Healthy slate: ZERO attention cards and explicit "Needs you: none" (AC5 negative, AC7)
  const cleanSlate = 'clean-slate'
  const cleanRepo = 'example/clean'
  writePlan(repoQuiet.stateDir, cleanSlate, '2026-12-20T06:50:00Z', {
    repo: cleanRepo,
    base_sha: repoQuiet.baseSha,
    policy: makePolicy({ caps: { challenge: 0, review: 2, integration: 2, remediation: 2, min_rounds: 1, wall_clock_min: 180 } }),
    dispatcher: { parallel_cap: 3 },
    issues: [
      { number: 10, title: '(core): Clean running lane', url: `https://github.com/${cleanRepo}/issues/10`, verdict: 'valid', candidate_files: [], blocked_by: [] },
      { number: 11, title: '(core): Queued lane', url: `https://github.com/${cleanRepo}/issues/11`, verdict: 'valid', candidate_files: [], blocked_by: [] },
    ],
    lanes: [
      { lane: 'lane-10', issue: 10, branch: 'feat/10-clean', run_id: 'run-10', fence: ['README.md'] },
      { lane: 'lane-11', issue: 11, branch: 'feat/11-queued', run_id: 'run-11', fence: ['README.md'] },
    ],
  })
  const cleanRun = writeRun(repoQuiet.stateDir, cleanSlate, 'run-10', 'feat/10-clean', {
    started_at: '2026-12-20T06:55:00Z',
    stage: 'review',
    stage_entered_at: '2026-12-20T07:05:00Z',
    skip_challenge: true,
  })
  writeBrief(repoQuiet.stateDir, cleanSlate, 'run-10', 'a1', {
    run_id: 'run-10', branch: 'feat/10-clean', generation: 1, harness: 'antigravity', sentinels: { attempt_nonce: 'a1' },
  })
  writeLaneStatus(cleanRun, 'a1', { state: 'working', stage: 'review', round: 1, updated_at: '2026-12-20T07:09:00Z', summary: 'reviewing' })
  // Only a P2 deferred at review cap (not P0/P1) must NOT trip cap-open-p0-p1!
  writeAdjudication(cleanRun, 'run-10', 'review', 2, [
    {
      finding_id: 'review-r2-codex-1', reviewer_priority: 'P2', adjudicated_priority: 'P2',
      disposition: 'defer', reason: 'minor', evidence: 'ok', override: null,
    },
  ])
  const cleanProj = projectStatusBoard({ slate: cleanSlate, repoRoot: repoQuiet.dir, now: '2026-12-20T07:10:00Z' })
  assert.deepEqual(cleanProj.attention_cards, [], 'healthy slate with only P2 at cap must emit zero attention cards')
  // Dynamic track length: challenge=0 omits challenge -> 7 stages (implement, verify, review, security, ci, integration, ready).
  assert.equal(cleanProj.lanes[0].track, '●●◉○○○○', 'track must reflect enabled stages out of total without %')
  assert.equal(cleanProj.lanes[1].track, '○○○○○○○', 'queued lane track must be all pending circles')
  const cleanRendered = renderStatusBoard(cleanProj, 'combined')
  assertBoardInvariants(cleanRendered, 'combined', 2)
  assert.ok(cleanRendered.trimEnd().endsWith('Needs you: none'), 'empty needs-you must state nothing is needed')
  assert.ok(!cleanRendered.includes('╭─ '), 'healthy combined board must emit zero cards')

  // 5. Session defaults resolution & fallback (AC10 + #2511 compatibility)
  const fallbackDefaults = resolveSessionDefaults([])
  assert.equal(fallbackDefaults.style, SESSION_DEFAULTS.style)
  assert.equal(fallbackDefaults.cadence_min, 30)
  const legacyIgnored = resolveSessionDefaults([{ source: 'legacy', policy: { session_defaults: { heartbeat_minutes: 10 } } }])
  assert.equal(legacyIgnored.style, 'combined')
  assert.equal(legacyIgnored.cadence_min, 30)
  const policyFile = join(repoQuiet.dir, 'policy-defaults.json')
  writeJson(policyFile, { session_defaults: { status_board_style: 'cards-only', status_board_cadence_minutes: 15 } })
  const fromPolicy = projectStatusBoard({
    slate: cleanSlate, repoRoot: repoQuiet.dir, now: '2026-12-20T07:10:00Z', policyPath: policyFile,
  })
  assert.equal(fromPolicy.defaults.style, 'cards-only')
  assert.equal(fromPolicy.defaults.cadence_min, 15)
  const cliOverride = projectStatusBoard({
    slate: cleanSlate, repoRoot: repoQuiet.dir, now: '2026-12-20T07:10:00Z', policyPath: policyFile, style: 'table-only',
  })
  assert.equal(cliOverride.defaults.style, 'table-only')

  // 6. Invalid style fails closed
  const badStyle = spawnSync(process.execPath, [
    boardScript, '--slate', cleanSlate, '--repo-root', repoQuiet.dir, '--style', 'bogus',
  ], { encoding: 'utf8' })
  assert.notEqual(badStyle.status, 0, 'invalid --style must exit non-zero')

  // 7. Glyph legend exported as data matching AGENTS.md § "Stage Ledger"
  assert.deepEqual(Object.keys(GLYPHS.stages), ['implement', 'verify', 'challenge', 'review', 'security', 'ci', 'integration'])
  assert.deepEqual(PART_ORDER, ['slate-bar', 'lane-table', 'attention-cards', 'links', 'needs-you'])

  // 8. Additive resume-slate.mjs fields stay intact
  const resumeOut = spawnSync(process.execPath, [
    resumeScript, '--slate', cleanSlate, '--repo-root', repoQuiet.dir, '--now', '2026-12-20T07:10:00Z',
  ], { encoding: 'utf8' })
  const resumeJson = JSON.parse(resumeOut.stdout)
  assert.equal(resumeJson.checkpoint.started_at, '2026-12-20T06:50:00Z')
  assert.deepEqual(resumeJson.checkpoint.issues, { total: 2, done: 0 })

  // 9. Orchestrate SKILL.md contract check (AC10)
  const skillText = readFileSync(join(repoRoot, 'ai', 'skills', 'universal', 'orchestrate', 'SKILL.md'), 'utf8')
  assert.match(skillText, /status-board\.mjs/, 'SKILL.md must reference status-board.mjs')
  assert.match(skillText, /unchanged/i, 'SKILL.md must require posting renderer output unchanged')
  assert.match(skillText, /cadence interval/i, 'SKILL.md must specify cadence interval')
  assert.match(skillText, /every lane state change/i, 'SKILL.md must trigger at every lane state change')
  assert.match(skillText, /resolved session defaults/i, 'SKILL.md must direct reading interval and style from resolved session defaults')

  console.log('ok: status-board snapshots and invariants passed')
} finally {
  rmSync(repo1.dir, { recursive: true, force: true })
  rmSync(repo2.dir, { recursive: true, force: true })
  rmSync(repoQuiet.dir, { recursive: true, force: true })
}
NODE
