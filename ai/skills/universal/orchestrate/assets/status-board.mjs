#!/usr/bin/env node
// Read-only status board renderer for /orchestrate.
// Renders a fixed 4-part board strictly from `dev-flow-monitor.sh resume` projection JSON.
import { spawnSync } from 'node:child_process'
import { realpathSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseFlags, requireId } from '../../dev-flow-support/assets/run-record.mjs'

// Glyph legend as structured data matching AGENTS.md § "Stage Ledger".
export const GLYPHS = Object.freeze({
  stages: Object.freeze({
    implement: '🔨',
    verify: '🧪',
    challenge: '⚔️',
    review: '🔍',
    security: '🛡️',
    ci: '🏗️',
    integration: '🚢',
  }),
  status: Object.freeze({
    clean: '✅',
    p0_p1_open: '🔴',
    p2_deferred: '🟡',
    p3_noted: '⚪',
    waiting: '⏳',
    blocked: '⛔',
    converged: '🏁',
  }),
  track: Object.freeze({ done: '●', current: '◉', pending: '○' }),
  progress: Object.freeze({ filled: '▰', empty: '▱' }),
})

export const PART_ORDER = Object.freeze(['slate-bar', 'lane-table', 'links', 'needs-you'])
export const LANE_TABLE_COLUMNS = Object.freeze(['Lane', 'Stage', 'Track', 'PR', 'Next'])
export const SESSION_DEFAULTS = Object.freeze({ cadence_min: 30 })

const PROGRESS_BAR_WIDTH = 12
const TITLE_MAX_LEN = 48
const TRACK_ORDER = ['implement', 'verify', 'challenge', 'review', 'security', 'integration']
const PRE_IMPLEMENT_STAGES = new Set(['kickoff', 'claim', 'explore', 'plan'])
const EMOJI_RE = /\p{Extended_Pictographic}|\uFE0F|\u200D/gu

function sanitizeInline(value, fallback = '') {
  if (value === null || value === undefined) return fallback
  const text = String(value).replace(/[\r\n\t]+/g, ' ').replace(/\s+/g, ' ').trim()
  return text === '' ? fallback : text
}

function stripEmoji(value) {
  return sanitizeInline(value).replace(EMOJI_RE, '').replace(/\s+/g, ' ').trim()
}

// One escaping function for every piece of untrusted text the board prints.
export function escapeUntrusted(value, fallback = '') {
  const clean = sanitizeInline(value, fallback)
  if (!clean) return fallback
  return clean
    .replace(/\\/g, '\\\\')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/([|`*_~[\]()!])/g, '\\$1')
}

// Truncate without cutting mid-token so a truncated title prints no partial reference.
function truncateText(value, maxLen) {
  const clean = sanitizeInline(value)
  if (clean.length <= maxLen) return clean
  let cut = clean.slice(0, Math.max(1, maxLen - 1))
  if (/\S/.test(clean[cut.length] ?? '')) {
    const lastSpace = cut.lastIndexOf(' ')
    if (lastSpace > 0) cut = cut.slice(0, lastSpace)
    else cut = cut.replace(/(?:[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)?#[0-9]*$/, '')
  }
  return `${cut.trimEnd()}…`
}

function formatTitle(title, fallback) {
  const stripped = stripEmoji(title).replace(/^\([^)]+\):\s*/, '').trim()
  const base = stripped || stripEmoji(fallback) || 'lane'
  return escapeUntrusted(truncateText(base, TITLE_MAX_LEN), 'lane')
}

const positiveInt = value => (typeof value === 'number' && Number.isSafeInteger(value) && value > 0 ? value : null)
const nonNegativeInt = value => (typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 ? value : null)

function formatDuration(ms) {
  if (!Number.isFinite(ms) || ms < 0) return 'unknown'
  const totalMinutes = Math.floor(ms / 60000)
  if (totalMinutes < 1) return '0m'
  const days = Math.floor(totalMinutes / 1440)
  const hours = Math.floor((totalMinutes % 1440) / 60)
  const minutes = totalMinutes % 60
  if (days > 0) return hours > 0 ? `${days}d${hours}h` : `${days}d`
  if (hours > 0) return minutes > 0 ? `${hours}h${minutes}m` : `${hours}h`
  return `${minutes}m`
}

function formatProgressBar(done, total, width = PROGRESS_BAR_WIDTH) {
  if (done === null || total === null || total <= 0) return GLYPHS.progress.empty.repeat(width)
  const filled = Math.round((Math.max(0, Math.min(total, done)) / total) * width)
  return GLYPHS.progress.filled.repeat(filled) + GLYPHS.progress.empty.repeat(width - filled)
}

function parseRepoFromUrl(url) {
  if (typeof url !== 'string') return null
  const match = url.match(/^(https?:\/\/[^/]+)\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/(?:issues|pull)\/([1-9][0-9]*)/)
  return match ? { host: match[1], repo: match[2], number: Number(match[3]) } : null
}

function normalizeTrackStage(stage) {
  if (typeof stage !== 'string' || stage === '') return null
  return PRE_IMPLEMENT_STAGES.has(stage) ? 'implement' : stage
}

function stageGlyph(stage) {
  const slot = normalizeTrackStage(stage)
  return GLYPHS.stages[slot] ?? GLYPHS.status.waiting
}

// Single reliability predicate shared by the lane table and Needs you.
function isLaneUnreliable(lane, checkpoint) {
  if (lane.outcome !== null && lane.outcome !== undefined) return false
  if (!checkpoint) return false
  const conditions = Array.isArray(checkpoint.conditions) ? checkpoint.conditions : []
  const conflicts = Array.isArray(checkpoint.conflicts) ? checkpoint.conflicts : []
  return conditions.length > 0 || conflicts.length > 0 || checkpoint.next?.action === 'verify-live-state'
}

function unreliableReasons(checkpoint) {
  const parts = []
  const seen = new Set()
  const add = label => { if (label && !seen.has(label)) { seen.add(label); parts.push(label) } }
  for (const cond of (Array.isArray(checkpoint?.conditions) ? checkpoint.conditions : [])) {
    if (cond.kind === 'scope-changed' && Array.isArray(cond.fields) && cond.fields.length > 0) {
      add(`scope-changed (${cond.fields.map(field => escapeUntrusted(field)).join(', ')})`)
    } else if (cond.kind) {
      add(escapeUntrusted(cond.kind))
    }
  }
  if (parts.length === 0) {
    for (const conflict of (Array.isArray(checkpoint?.conflicts) ? checkpoint.conflicts : [])) {
      if (conflict?.field) add(`conflict (${escapeUntrusted(conflict.field)})`)
    }
  }
  return parts.length > 0 ? parts.join(', ') : 'verify-live-state'
}

// Invariant: Track always shows the full fixed stage list (cap 0 disables only the review cycle).
function buildTrack({ kind, lane, hasBlocker, unreliable }) {
  if (kind === 'blocker' || hasBlocker || unreliable) return 'unknown'
  if (kind === 'undispatched') return GLYPHS.track.pending.repeat(TRACK_ORDER.length)
  if (lane.outcome === 'ready-for-review') return GLYPHS.track.done.repeat(TRACK_ORDER.length)
  const currentSlot = normalizeTrackStage(lane.stage)
  const currentIdx = TRACK_ORDER.indexOf(currentSlot)
  if (currentIdx === -1) return 'unknown'
  const visited = new Set()
  for (const entry of (Array.isArray(lane.stages_visited) ? lane.stages_visited : [])) {
    const slot = normalizeTrackStage(entry?.stage)
    if (slot) visited.add(slot)
  }
  return TRACK_ORDER.map((stage, idx) => {
    if (idx === currentIdx) return GLYPHS.track.current
    if (idx < currentIdx && visited.has(stage)) return GLYPHS.track.done
    return GLYPHS.track.pending
  }).join('')
}

function formatStageCell({ kind, lane, checkpoint, hasBlocker, unreliable }) {
  if (kind === 'blocker') return `${GLYPHS.status.blocked} blocked`
  if (kind === 'undispatched') return `${GLYPHS.status.waiting} queued`
  if (hasBlocker) {
    return lane.outcome != null
      ? `${GLYPHS.status.blocked} ended (${escapeUntrusted(lane.outcome, 'unknown')})`
      : `${GLYPHS.status.blocked} blocked`
  }
  if (lane.outcome !== null && lane.outcome !== undefined) {
    return lane.outcome === 'ready-for-review'
      ? `${GLYPHS.status.converged} promoted`
      : `${GLYPHS.status.blocked} ended (${escapeUntrusted(lane.outcome, 'unknown')})`
  }
  if (unreliable) return 'unknown'
  const stage = sanitizeInline(lane.stage)
  if (!stage) return 'unknown'
  if (stage === 'challenge' || stage === 'review' || stage === 'integration') {
    const budget = checkpoint?.budgets?.[stage]
    if (budget && nonNegativeInt(budget.adjudicated_rounds) !== null && positiveInt(budget.authorized_ceiling) !== null) {
      return `${stageGlyph(stage)} ${stage} · ${budget.adjudicated_rounds}/${budget.authorized_ceiling} adjudicated`
    }
    if (budget?.status === 'disabled') {
      return `${stageGlyph(stage)} ${stage} · 0/0 adjudicated`
    }
    return `${stageGlyph(stage)} ${stage} unknown`
  }
  return `${stageGlyph(stage)} ${stage}`
}

function formatNextCell({ kind, lane, checkpoint, hasBlocker, unreliable }) {
  if (kind === 'blocker' || hasBlocker) return 'resolve blocker (live check)'
  if (kind === 'undispatched') return 'check the ready set'
  if (unreliable) return 'verify live state'
  const action = checkpoint?.next?.action
  const detail = escapeUntrusted(checkpoint?.next?.detail)
  switch (action) {
    case 'observe-pr':
      return lane.outcome === 'ready-for-review'
        ? 'live check promoted PR'
        : `check ended PR (${escapeUntrusted(lane.outcome, 'unknown')})`
    case 'none':
      return lane.outcome != null
        ? `check ended run (${escapeUntrusted(lane.outcome, 'unknown')})`
        : 'verify live state'
    case 'report-deadline-blocker':
      return 'wall-clock expired (live check)'
    case 'reconcile-reservation':
      return 'reconcile reservation (live check)'
    case 'verify-live-state':
      return 'verify live state'
    case 'answer-decision-request':
      return detail ? `answer ${detail} (live check)` : 'answer question (live check)'
    case 'resolve-blocker':
      return 'resolve blocker (live check)'
    case 'run-integration':
      return 'run integration (live check)'
    case 'await-lane':
      return 'await lane (live check)'
    default:
      return 'unknown (live check)'
  }
}

function issueIdentityKey(issue, fallbackLane) {
  if (typeof issue?.url === 'string' && issue.url !== '') return issue.url.replace(/\/$/, '')
  if (issue?.number) return `${issue.repo ?? ''}#${issue.number}`
  return `lane:${fallbackLane}`
}

function computeSlateCounts(projection, lanes, blockerOnly) {
  const plan = projection.checkpoint?.plan ?? {}
  const breadth = plan.breadth ?? {}
  const maxParallel = positiveInt(breadth.max_parallel_agents)
  const dispatcherCap = positiveInt(plan.parallel_cap)
  const parallelCap = maxParallel !== null && dispatcherCap !== null
    ? Math.min(maxParallel, dispatcherCap)
    : (dispatcherCap ?? maxParallel)
  const maxInFlight = positiveInt(breadth.max_in_flight) ?? maxParallel ?? dispatcherCap

  if (blockerOnly.length > 0) {
    return {
      working: 'unknown',
      parallelCap: parallelCap ?? 'unknown',
      inFlight: 'unknown',
      maxInFlight: maxInFlight ?? 'unknown',
    }
  }

  const issueIndex = Array.isArray(plan.issue_index) ? plan.issue_index : []
  const verdictByKey = new Map()
  for (const entry of issueIndex) {
    verdictByKey.set(issueIdentityKey(entry, ''), entry.verdict)
    if (entry.repo && entry.number) verdictByKey.set(`${entry.repo}#${entry.number}`, entry.verdict)
  }

  let workingCount = 0
  const inFlightKeys = new Set()
  for (const lane of lanes) {
    const retainedState = lane.retained_state ?? lane.checkpoint?.position?.retained_state ?? null
    const isWorking = lane.outcome === null && retainedState !== 'idle' && retainedState !== 'pending'
    const key = issueIdentityKey(lane.issue, lane.lane)
    const verdict = verdictByKey.get(key)
      ?? (lane.issue?.repo && lane.issue?.number ? verdictByKey.get(`${lane.issue.repo}#${lane.issue.number}`) : null)
    const effectivePr = lane.pr ?? lane.plan_pr ?? null
    if (isWorking) {
      workingCount += 1
      inFlightKeys.add(key)
    } else if (effectivePr?.number && verdict !== 'done') {
      inFlightKeys.add(key)
    }
  }
  for (const entry of issueIndex) {
    if (entry.verdict === 'handed-off') inFlightKeys.add(issueIdentityKey(entry, ''))
  }
  if (Array.isArray(plan.merge_queue)) {
    for (const item of plan.merge_queue) {
      const repo = item.repo ?? plan.repo ?? null
      const match = issueIndex.find(entry => entry.number === item.issue && (repo === null || entry.repo === repo))
      if (match && match.verdict !== 'done') inFlightKeys.add(issueIdentityKey(match, ''))
    }
  }

  return {
    working: workingCount,
    parallelCap: parallelCap ?? 'unknown',
    inFlight: inFlightKeys.size,
    maxInFlight: maxInFlight ?? 'unknown',
  }
}

// Invariant: bare #N resolves only in its own row's repository; only owner/repo#N resolves elsewhere.
function collectLinks(projection, rawFragments, seededEntries, multiRepo) {
  const plan = projection.checkpoint?.plan ?? {}
  const planRepo = typeof plan.repo === 'string' && plan.repo !== '' ? plan.repo : null
  const issueByRepoNum = new Map()
  const prByRepoNum = new Map()

  const registerIssue = issue => {
    if (!issue?.number || typeof issue.url !== 'string' || issue.url === '') return
    const parsed = parseRepoFromUrl(issue.url)
    const repo = issue.repo ?? parsed?.repo ?? planRepo
    if (repo) issueByRepoNum.set(`${repo}#${issue.number}`, issue.url)
    if (positiveInt(issue.pr) !== null && parsed) {
      prByRepoNum.set(`${parsed.repo}#${issue.pr}`, `${parsed.host}/${parsed.repo}/pull/${issue.pr}`)
    }
  }
  const registerPr = pr => {
    if (!pr?.number || typeof pr.url !== 'string' || pr.url === '') return
    const parsed = parseRepoFromUrl(pr.url)
    if (parsed) prByRepoNum.set(`${parsed.repo}#${pr.number}`, pr.url)
  }

  for (const entry of (Array.isArray(plan.issue_index) ? plan.issue_index : [])) registerIssue(entry)
  for (const lane of (Array.isArray(projection.lanes) ? projection.lanes : [])) {
    registerIssue(lane.issue)
    registerPr(lane.pr)
    registerPr(lane.plan_pr)
  }
  for (const entry of (Array.isArray(projection.undispatched) ? projection.undispatched : [])) registerIssue(entry.issue)
  for (const entry of (Array.isArray(projection.blockers) ? projection.blockers : [])) registerIssue(entry.issue)

  const rowHostRepo = context => {
    const parsed = parseRepoFromUrl(context?.url)
    if (parsed) return { host: parsed.host, repo: parsed.repo }
    if (context?.repo) return { host: 'https://github.com', repo: context.repo }
    if (planRepo) return { host: 'https://github.com', repo: planRepo }
    return null
  }

  const resolveRef = ({ kindHint, repo, number, context }) => {
    if (repo) {
      if (kindHint === 'pr') {
        return { kind: 'PR', repo, number, url: prByRepoNum.get(`${repo}#${number}`) ?? `https://github.com/${repo}/pull/${number}` }
      }
      const knownIssue = issueByRepoNum.get(`${repo}#${number}`)
      if (knownIssue) return { kind: 'Issue', repo, number, url: knownIssue }
      const knownPr = prByRepoNum.get(`${repo}#${number}`)
      if (knownPr) return { kind: 'PR', repo, number, url: knownPr }
      return { kind: 'Issue', repo, number, url: `https://github.com/${repo}/issues/${number}` }
    }
    const ctx = rowHostRepo(context)
    if (kindHint === 'pr') {
      const prCtx = context?.prUrl ? parseRepoFromUrl(context.prUrl) : null
      const prRepo = prCtx?.repo ?? ctx?.repo ?? null
      const prHost = prCtx?.host ?? ctx?.host ?? 'https://github.com'
      const url = prRepo ? (prByRepoNum.get(`${prRepo}#${number}`) ?? `${prHost}/${prRepo}/pull/${number}`) : 'unknown'
      return { kind: 'PR', repo: prRepo, number, url }
    }
    if (!ctx) return { kind: 'Issue', repo: null, number, url: 'unknown' }
    const url = issueByRepoNum.get(`${ctx.repo}#${number}`) ?? `${ctx.host}/${ctx.repo}/issues/${number}`
    return { kind: 'Issue', repo: ctx.repo, number, url }
  }

  const links = []
  const seen = new Set()
  const addLink = entry => {
    if (!entry) return
    const key = entry.url !== 'unknown' ? `url:${entry.url}` : `unknown:${entry.kind}:${entry.repo ?? ''}:${entry.number}`
    if (seen.has(key)) return
    seen.add(key)
    links.push(entry)
  }

  for (const seed of seededEntries) addLink(seed)

  for (const fragment of rawFragments) {
    const text = fragment?.text
    if (typeof text !== 'string' || text === '') continue
    const occupied = []
    const overlaps = (start, end) => occupied.some(([a, b]) => start < b && end > a)

    for (const match of text.matchAll(/https?:\/\/[^\s)>\]"'`,;]+\/(issues|pull)\/([1-9][0-9]*)/g)) {
      occupied.push([match.index, match.index + match[0].length])
      const parsed = parseRepoFromUrl(match[0])
      addLink({ kind: match[1] === 'pull' ? 'PR' : 'Issue', repo: parsed?.repo ?? null, number: Number(match[2]), url: match[0] })
    }
    for (const match of text.matchAll(/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)#([1-9][0-9]*)/g)) {
      const start = match.index
      const end = start + match[0].length
      if (overlaps(start, end)) continue
      occupied.push([start, end])
      const kindHint = /\b(?:pr|pull)\s+$/i.test(text.slice(Math.max(0, start - 10), start)) ? 'pr' : 'issue'
      addLink(resolveRef({ kindHint, repo: match[1], number: Number(match[2]), context: fragment }))
    }
    for (const match of text.matchAll(/(?<![A-Za-z0-9_.-/])#([1-9][0-9]*)/g)) {
      const start = match.index
      const end = start + match[0].length
      if (overlaps(start, end)) continue
      const kindHint = /\b(?:pr|pull)\s+$/i.test(text.slice(Math.max(0, start - 10), start)) ? 'pr' : 'issue'
      addLink(resolveRef({ kindHint, repo: null, number: Number(match[1]), context: fragment }))
    }
  }

  const allRepos = new Set(links.map(entry => entry.repo).filter(Boolean))
  const qualifyLinks = multiRepo || allRepos.size > 1
  links.sort((a, b) => (a.kind !== b.kind ? (a.kind === 'Issue' ? -1 : 1)
    : (a.repo ?? '').localeCompare(b.repo ?? '') || (a.number - b.number) || a.url.localeCompare(b.url)))

  if (links.length === 0) return 'Links: none'
  return ['Links:', ...links.map(entry => {
    const ref = qualifyLinks && entry.repo ? `${entry.repo}#${entry.number}` : `#${entry.number}`
    return `- ${entry.kind} ${ref}: ${entry.url}`
  })].join('\n')
}

function detectMultiRepo(projection, lanes, blockerOnly, undispatched) {
  const plan = projection.checkpoint?.plan ?? {}
  const repos = new Set()
  const add = repo => { if (typeof repo === 'string' && repo !== '') repos.add(repo) }
  add(plan.repo)
  for (const entry of (Array.isArray(plan.issue_index) ? plan.issue_index : [])) {
    add(entry.repo ?? parseRepoFromUrl(entry.url)?.repo)
  }
  for (const lane of lanes) {
    add(lane.issue?.repo ?? parseRepoFromUrl(lane.issue?.url)?.repo)
    add(parseRepoFromUrl(lane.pr?.url)?.repo)
    add(parseRepoFromUrl(lane.plan_pr?.url)?.repo)
  }
  for (const entry of [...blockerOnly, ...undispatched]) {
    add(entry.issue?.repo ?? parseRepoFromUrl(entry.issue?.url)?.repo)
  }
  return repos.size > 1
}

export function renderBoardFromProjection(projection) {
  if (!projection || typeof projection !== 'object' || typeof projection.slate !== 'string' || !projection.checkpoint) {
    throw new Error('projection must be a valid resume-slate JSON object')
  }

  const slateId = stripEmoji(projection.slate).replace(/`/g, '') || 'unknown'
  const lanes = Array.isArray(projection.lanes) ? projection.lanes : []
  const undispatched = Array.isArray(projection.undispatched) ? projection.undispatched : []
  const blockers = Array.isArray(projection.blockers) ? projection.blockers : []
  const plan = projection.checkpoint.plan ?? {}
  const planRepo = typeof plan.repo === 'string' && plan.repo !== '' ? plan.repo : null

  const loadedRunIds = new Set(lanes.map(lane => lane.run_id))
  const blockerOnly = []
  const seenBlockerOnly = new Set()
  for (const blocker of blockers) {
    const key = blocker.run_id ?? blocker.lane
    if (loadedRunIds.has(blocker.run_id) || seenBlockerOnly.has(key)) continue
    seenBlockerOnly.add(key)
    blockerOnly.push(blocker)
  }

  const multiRepo = detectMultiRepo(projection, lanes, blockerOnly, undispatched)
  const formatRef = (repo, number) => (multiRepo && repo ? `${repo}#${number}` : `#${number}`)

  // Part 1: Slate bar (code-fenced plain characters, zero emoji, recorded counts labeled)
  const doneCount = nonNegativeInt(projection.checkpoint.issues?.done)
  const totalCount = nonNegativeInt(projection.checkpoint.issues?.total)
  const bar = formatProgressBar(doneCount, totalCount, PROGRESS_BAR_WIDTH)
  const doneText = doneCount !== null && totalCount !== null ? `${doneCount}/${totalCount} done` : 'unknown done'
  const counts = computeSlateCounts(projection, lanes, blockerOnly)
  const startedMs = Date.parse(projection.checkpoint.started_at)
  const evaluatedMs = Date.parse(projection.checkpoint.evaluated_at)
  const elapsed = Number.isFinite(startedMs) && Number.isFinite(evaluatedMs) && evaluatedMs >= startedMs
    ? formatDuration(evaluatedMs - startedMs)
    : 'unknown'
  const slateBarLine = `${slateId} ${bar} ${doneText} · lanes ${counts.working}/${counts.parallelCap} recorded · in-flight ${counts.inFlight}/${counts.maxInFlight} recorded · ${elapsed}`
  const slateBarBlock = ['```text', slateBarLine, '```'].join('\n')

  // Part 2: Lane table (exact 5 columns: Lane, Stage, Track, PR, Next)
  const tableLines = [
    `| ${LANE_TABLE_COLUMNS.join(' | ')} |`,
    `| ${LANE_TABLE_COLUMNS.map(() => '---').join(' | ')} |`,
  ]
  const rawFragments = []
  const seededLinks = []
  const needsYouItems = []
  const seenNeedsYou = new Set()

  const addNeedsYou = (displayText, rawText, context) => {
    const clean = stripEmoji(displayText)
    if (!clean || seenNeedsYou.has(clean)) return
    seenNeedsYou.add(clean)
    needsYouItems.push(clean)
    if (typeof rawText === 'string' && rawText !== '') {
      rawFragments.push({ text: rawText, repo: context?.repo ?? planRepo, url: context?.url ?? null, prUrl: context?.prUrl ?? null })
    }
  }

  const seedIssueLink = issue => {
    if (!issue?.number) return
    const url = typeof issue.url === 'string' && issue.url !== '' ? issue.url : 'unknown'
    seededLinks.push({ kind: 'Issue', repo: issue.repo ?? parseRepoFromUrl(url)?.repo ?? planRepo, number: issue.number, url })
  }

  const seedPrLink = pr => {
    if (!pr?.number) return
    const url = typeof pr.url === 'string' && pr.url !== '' ? pr.url : 'unknown'
    seededLinks.push({ kind: 'PR', repo: parseRepoFromUrl(url)?.repo ?? planRepo, number: pr.number, url })
  }

  for (const lane of lanes) {
    const checkpoint = lane.checkpoint && lane.checkpoint.status !== 'missing' ? lane.checkpoint : null
    const laneBlockers = blockers.filter(entry => entry.run_id === lane.run_id)
    const conditions = Array.isArray(checkpoint?.conditions) ? checkpoint.conditions : []
    const conflicts = Array.isArray(checkpoint?.conflicts) ? checkpoint.conflicts : []
    const hasBlocker = checkpoint === null || laneBlockers.length > 0 || conditions.some(entry => entry.kind === 'resume-blocked')
    const unreliable = !hasBlocker && isLaneUnreliable(lane, checkpoint)
    const issueDisputed = unreliable && conflicts.some(entry => entry?.field === 'issue')

    const issue = lane.issue ?? null
    const issueRepo = issue?.repo ?? parseRepoFromUrl(issue?.url)?.repo ?? planRepo
    const effectivePr = lane.pr ?? lane.plan_pr ?? null
    const prRepo = parseRepoFromUrl(effectivePr?.url)?.repo ?? issueRepo
    const laneNameEsc = escapeUntrusted(stripEmoji(lane.lane), 'unknown')
    const laneRef = !issueDisputed && issue?.number ? formatRef(issueRepo, issue.number) : laneNameEsc
    const laneLabel = issueDisputed
      ? `${laneNameEsc} (unknown)`
      : (issue?.number ? `${laneRef} ${formatTitle(issue.title, lane.lane)}` : laneNameEsc)
    const stageCell = formatStageCell({ kind: 'lane', lane, checkpoint, hasBlocker, unreliable })
    const trackCell = buildTrack({ kind: 'lane', lane, hasBlocker, unreliable })
    const prCell = effectivePr?.number ? formatRef(prRepo, effectivePr.number) : 'none'
    const nextCell = formatNextCell({ kind: 'lane', lane, checkpoint, hasBlocker, unreliable })
    tableLines.push(`| ${[laneLabel, stageCell, trackCell, prCell, nextCell].join(' | ')} |`)

    const ctx = { repo: issueRepo, url: issue?.url ?? null, prUrl: effectivePr?.url ?? null }
    seedIssueLink(issue)
    seedPrLink(effectivePr)
    if (typeof issue?.title === 'string' && issue.title !== '') rawFragments.push({ text: issue.title, ...ctx })

    const targetUrl = sanitizeInline(effectivePr?.url ?? issue?.url, 'unknown')
    const isPromoted = lane.outcome === 'ready-for-review' || (lane.outcome == null && Boolean(lane.promotion))

    if (hasBlocker) {
      for (const blocker of laneBlockers) {
        addNeedsYou(`blocked (${laneRef}): ${escapeUntrusted(blocker.reason, 'resume blocked')} — ${targetUrl}`, blocker.reason, ctx)
      }
      if (laneBlockers.length === 0) {
        const reason = lane.checkpoint?.reason ?? 'checkpoint missing'
        addNeedsYou(`blocked (${laneRef}): ${escapeUntrusted(reason, 'checkpoint missing')} — ${targetUrl}`, reason, ctx)
      }
    } else if (unreliable) {
      // Invariant: an unreliable lane prints only its live-check line and nothing else.
      addNeedsYou(`live check required (${laneRef}): ${unreliableReasons(checkpoint)} — ${targetUrl}`, '', ctx)
    } else {
      if (isPromoted) {
        const prTag = effectivePr?.number ? `promoted PR ${formatRef(prRepo, effectivePr.number)} (${laneRef})` : `promoted (${laneRef})`
        addNeedsYou(`${prTag}: live check required — ${targetUrl}`, '', ctx)
      } else if (lane.outcome !== null && lane.outcome !== undefined) {
        addNeedsYou(`ended (${escapeUntrusted(lane.outcome)}) (${laneRef}): check outcome — ${targetUrl}`, '', ctx)
      }
      for (const pending of (Array.isArray(checkpoint?.pending_decisions) ? checkpoint.pending_decisions : [])) {
        if (pending.kind === 'decision-request') {
          addNeedsYou(
            `question (${laneRef}): ${escapeUntrusted(pending.request_id, 'decision-request')} (stage ${escapeUntrusted(pending.stage, 'unknown')}, round ${pending.round ?? 'unknown'}) — ${targetUrl}`,
            pending.request_id,
            ctx,
          )
        } else if (pending.kind === 'lane-blocked') {
          addNeedsYou(`blocked (${laneRef}): ${escapeUntrusted(pending.summary, 'lane blocked')} — ${targetUrl}`, pending.summary, ctx)
        } else if (pending.kind === 'unreconciled-reservation') {
          addNeedsYou(`unreconciled reservation (${laneRef}): ${escapeUntrusted(pending.event, 'unknown')} (${escapeUntrusted(pending.action, 'unknown')}) — ${targetUrl}`, pending.event, ctx)
        } else if (pending.kind === 'retained-lane-pending-fix') {
          addNeedsYou(`pending fix (${laneRef}): retained lane awaits reactivation — ${targetUrl}`, '', ctx)
        }
      }
    }
  }

  for (const blocker of blockerOnly) {
    const issue = blocker.issue ?? null
    const issueRepo = issue?.repo ?? parseRepoFromUrl(issue?.url)?.repo ?? planRepo
    const laneRef = issue?.number ? formatRef(issueRepo, issue.number) : escapeUntrusted(stripEmoji(blocker.lane), 'unknown')
    const laneLabel = issue?.number ? `${laneRef} ${formatTitle(issue.title, blocker.lane)}` : escapeUntrusted(stripEmoji(blocker.lane), 'unknown')
    tableLines.push(`| ${[laneLabel, formatStageCell({ kind: 'blocker' }), buildTrack({ kind: 'blocker' }), 'unknown', formatNextCell({ kind: 'blocker' })].join(' | ')} |`)

    const ctx = { repo: issueRepo, url: issue?.url ?? null }
    seedIssueLink(issue)
    if (typeof issue?.title === 'string' && issue.title !== '') rawFragments.push({ text: issue.title, ...ctx })
    addNeedsYou(`blocked (${laneRef}): ${escapeUntrusted(blocker.reason, 'resume blocked')} — ${sanitizeInline(issue?.url, 'unknown')}`, blocker.reason, ctx)
  }

  for (const entry of undispatched) {
    const issue = entry.issue ?? null
    const issueRepo = issue?.repo ?? parseRepoFromUrl(issue?.url)?.repo ?? planRepo
    const laneRef = issue?.number ? formatRef(issueRepo, issue.number) : escapeUntrusted(stripEmoji(entry.lane), 'unknown')
    const laneLabel = issue?.number ? `${laneRef} ${formatTitle(issue.title, entry.lane)}` : escapeUntrusted(stripEmoji(entry.lane), 'unknown')
    tableLines.push(`| ${[laneLabel, formatStageCell({ kind: 'undispatched' }), buildTrack({ kind: 'undispatched' }), 'none', formatNextCell({ kind: 'undispatched' })].join(' | ')} |`)

    const ctx = { repo: issueRepo, url: issue?.url ?? null }
    seedIssueLink(issue)
    if (typeof issue?.title === 'string' && issue.title !== '') rawFragments.push({ text: issue.title, ...ctx })
  }

  if (lanes.length === 0 && blockerOnly.length === 0 && undispatched.length === 0) {
    tableLines.push('| (none) | - | - | none | none |')
  }

  const laneTableBlock = tableLines.join('\n')
  const linksBlock = collectLinks(projection, rawFragments, seededLinks, multiRepo)
  const needsYouBlock = needsYouItems.length === 0
    ? 'Needs you: none'
    : ['Needs you:', ...needsYouItems.map(item => `- ${item}`)].join('\n')

  return [slateBarBlock, laneTableBlock, linksBlock, needsYouBlock].join('\n\n')
}

export function loadSlateProjection({ slateId, repoRoot = process.cwd(), now, monitorPath } = {}) {
  const slate = requireId('slate', slateId)
  const resolvedRoot = resolve(repoRoot)
  const assetsDir = dirname(realpathSync(fileURLToPath(import.meta.url)))
  const monitor = monitorPath ? resolve(monitorPath) : join(assetsDir, 'dev-flow-monitor.sh')
  const argv = [monitor, 'resume', '--slate-id', slate, '--repo-root', resolvedRoot]
  if (now !== undefined) argv.push('--now', now)

  const res = spawnSync('bash', argv, { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 })
  if (res.error) throw new Error(`failed to execute dev-flow-monitor.sh resume: ${res.error.message}`)

  const stdout = (res.stdout ?? '').trim()
  const stderr = (res.stderr ?? '').trim()
  if (!stdout) throw new Error(stderr || `dev-flow-monitor.sh resume failed with exit ${res.status}`)

  let projection
  try {
    projection = JSON.parse(stdout)
  } catch {
    throw new Error(stderr || `dev-flow-monitor.sh resume emitted invalid JSON (exit ${res.status})`)
  }
  if (!projection || typeof projection !== 'object' || projection.slate !== slate || !projection.checkpoint) {
    throw new Error(`dev-flow-monitor.sh resume emitted unexpected projection for slate ${slate}`)
  }
  const isBlockerProjection = res.status === 1 && Array.isArray(projection.blockers) && projection.blockers.length > 0
  if (res.status !== 0 && !isBlockerProjection) {
    throw new Error(stderr || `dev-flow-monitor.sh resume failed with exit ${res.status}`)
  }
  return projection
}

export function renderStatusBoard({ slateId, repoRoot = process.cwd(), now, monitorPath } = {}) {
  return renderBoardFromProjection(loadSlateProjection({ slateId, repoRoot, now, monitorPath }))
}

function main(argv = process.argv.slice(2)) {
  const args = parseFlags(argv, new Set(['slate', 'repo-root', 'now']), new Set(['help']))
  if (args.help) {
    console.log('Usage: status-board.mjs --slate <slate-id> [--repo-root <path>] [--now <utc-iso>]')
    return
  }
  console.log(renderStatusBoard({ slateId: args.slate, repoRoot: args['repo-root'] ?? process.cwd(), now: args.now }))
}

function isMainModule() {
  if (!process.argv[1]) return false
  try {
    return realpathSync(resolve(process.argv[1])) === realpathSync(fileURLToPath(import.meta.url))
  } catch {
    return false
  }
}

if (isMainModule()) {
  try {
    main()
  } catch (error) {
    console.error(`status-board: ${error.message}`)
    process.exitCode = 1
  }
}
