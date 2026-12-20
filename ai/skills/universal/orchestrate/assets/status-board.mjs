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
  track: Object.freeze({
    done: '●',
    current: '◉',
    pending: '○',
  }),
  progress: Object.freeze({
    filled: '▰',
    empty: '▱',
  }),
})

export const PART_ORDER = Object.freeze([
  'slate-bar',
  'lane-table',
  'links',
  'needs-you',
])

export const LANE_TABLE_COLUMNS = Object.freeze([
  'Lane',
  'Stage',
  'Track',
  'PR',
  'Next',
])

export const SESSION_DEFAULTS = Object.freeze({
  cadence_min: 30,
})

const PROGRESS_BAR_WIDTH = 12
const TITLE_MAX_LEN = 48
const TRACK_ORDER = ['implement', 'verify', 'challenge', 'review', 'security', 'integration']
const PRE_IMPLEMENT_STAGES = new Set(['kickoff', 'claim', 'explore', 'plan'])
const UNRELIABLE_CONDITIONS = new Set(['status-stage-mismatch', 'stale-head', 'unverifiable-head'])
const EMOJI_RE = /\p{Extended_Pictographic}|\uFE0F|\u200D/gu

function sanitizeInline(value, fallback = '') {
  if (value === null || value === undefined) return fallback
  const text = String(value).replace(/[\r\n\t]+/g, ' ').replace(/\s+/g, ' ').trim()
  return text === '' ? fallback : text
}

function stripEmoji(value) {
  return sanitizeInline(value).replace(EMOJI_RE, '').replace(/\s+/g, ' ').trim()
}

function escapeTableCell(value) {
  return sanitizeInline(value, '-').replace(/\|/g, '\\|')
}

function truncateText(value, maxLen) {
  const clean = sanitizeInline(value)
  if (clean.length <= maxLen) return clean
  return `${clean.slice(0, Math.max(1, maxLen - 1)).trimEnd()}…`
}

function shortenTitle(title, fallback) {
  const stripped = stripEmoji(title).replace(/^\([^)]+\):\s*/, '').trim()
  const base = stripped || stripEmoji(fallback) || 'lane'
  return truncateText(base, TITLE_MAX_LEN)
}

function positiveInt(value) {
  return typeof value === 'number' && Number.isSafeInteger(value) && value > 0 ? value : null
}

function nonNegativeInt(value) {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 ? value : null
}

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
  if (done === null || total === null || total <= 0) {
    return GLYPHS.progress.empty.repeat(width)
  }
  const clamped = Math.max(0, Math.min(total, done))
  const filled = Math.round((clamped / total) * width)
  return GLYPHS.progress.filled.repeat(filled) + GLYPHS.progress.empty.repeat(width - filled)
}

function parseRepoFromUrl(url) {
  if (typeof url !== 'string') return null
  const match = url.match(/^(https?:\/\/[^/]+)\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/(?:issues|pull)\/([1-9][0-9]*)/)
  if (!match) return null
  return { host: match[1], repo: match[2], number: Number(match[3]) }
}

function normalizeTrackStage(stage) {
  if (typeof stage !== 'string' || stage === '') return null
  if (PRE_IMPLEMENT_STAGES.has(stage)) return 'implement'
  return stage
}

function stageGlyph(stage) {
  if (PRE_IMPLEMENT_STAGES.has(stage) || stage === 'implement') return GLYPHS.stages.implement
  if (stage === 'verify') return GLYPHS.stages.verify
  if (stage === 'challenge') return GLYPHS.stages.challenge
  if (stage === 'review') return GLYPHS.stages.review
  if (stage === 'security') return GLYPHS.stages.security
  if (stage === 'integration') return GLYPHS.stages.integration
  return GLYPHS.status.waiting
}

function buildStageList(caps, visitedStages) {
  if (!caps || typeof caps !== 'object') return null
  const list = []
  for (const stage of TRACK_ORDER) {
    if (stage === 'implement' || stage === 'verify' || stage === 'security') {
      list.push(stage)
      continue
    }
    const cap = caps[stage]
    if (cap !== 0 || visitedStages.has(stage)) {
      list.push(stage)
    }
  }
  return list
}

function buildTrack({ kind, lane, caps, hasBlocker, statusUnreliable }) {
  if (kind === 'blocker' || hasBlocker || statusUnreliable) return 'unknown'
  if (kind === 'undispatched') {
    const stages = buildStageList(caps, new Set())
    return stages ? GLYPHS.track.pending.repeat(stages.length) : 'unknown'
  }
  const transitions = Array.isArray(lane.stages_visited) ? lane.stages_visited : []
  const visitedSet = new Set()
  const exitedSet = new Set()
  for (const entry of transitions) {
    const slot = normalizeTrackStage(entry?.stage)
    if (!slot) continue
    visitedSet.add(slot)
    if (entry?.exited === true) exitedSet.add(slot)
  }
  const currentSlot = normalizeTrackStage(lane.stage)
  if (currentSlot) visitedSet.add(currentSlot)
  const stages = buildStageList(caps, visitedSet)
  if (!stages) return 'unknown'
  if (lane.outcome === 'ready-for-review') {
    return GLYPHS.track.done.repeat(stages.length)
  }
  if (!currentSlot) return 'unknown'
  const currentIdx = stages.indexOf(currentSlot)
  if (currentIdx === -1) return 'unknown'
  return stages.map((stage, idx) => {
    if (idx === currentIdx) return GLYPHS.track.current
    if (idx < currentIdx && (exitedSet.has(stage) || visitedSet.has(stage))) return GLYPHS.track.done
    return GLYPHS.track.pending
  }).join('')
}

function formatStageCell({ kind, lane, checkpoint, hasBlocker, statusUnreliable }) {
  if (kind === 'blocker') return `${GLYPHS.status.blocked} blocked`
  if (kind === 'undispatched') return `${GLYPHS.status.waiting} queued`
  if (hasBlocker) {
    if (lane.outcome !== null && lane.outcome !== undefined) {
      return `${GLYPHS.status.blocked} ended (${sanitizeInline(lane.outcome, 'unknown')})`
    }
    return `${GLYPHS.status.blocked} blocked`
  }
  if (lane.outcome !== null && lane.outcome !== undefined) {
    if (lane.outcome === 'ready-for-review') return `${GLYPHS.status.converged} promoted`
    return `${GLYPHS.status.blocked} ended (${sanitizeInline(lane.outcome, 'unknown')})`
  }
  if (statusUnreliable) return 'unknown'
  const stage = sanitizeInline(lane.stage)
  if (!stage) return 'unknown'
  if (stage === 'challenge' || stage === 'review' || stage === 'integration') {
    const budget = checkpoint?.budgets?.[stage]
    if (budget && nonNegativeInt(budget.adjudicated_rounds) !== null && positiveInt(budget.authorized_ceiling) !== null) {
      return `${stageGlyph(stage)} ${stage} ${budget.adjudicated_rounds}/${budget.authorized_ceiling}`
    }
    if (budget?.status === 'disabled') {
      return `${stageGlyph(stage)} ${stage} 0/0`
    }
    return `${stageGlyph(stage)} ${stage} unknown`
  }
  return `${stageGlyph(stage)} ${stage}`
}

function formatNextCell({ kind, lane, checkpoint, hasBlocker }) {
  if (kind === 'blocker' || hasBlocker) return 'resolve blocker (live check)'
  if (kind === 'undispatched') return 'dispatch (live check)'
  const next = checkpoint?.next
  const action = next?.action
  const detail = sanitizeInline(next?.detail)
  switch (action) {
    case 'observe-pr':
      if (lane.outcome === 'ready-for-review') return 'live check promoted PR'
      return `check ended PR (${sanitizeInline(lane.outcome, 'unknown')})`
    case 'none':
      if (lane.outcome !== null && lane.outcome !== undefined) {
        return `check ended run (${sanitizeInline(lane.outcome, 'unknown')})`
      }
      return 'verify live state'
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
    const key = issueIdentityKey(entry, '')
    verdictByKey.set(key, entry.verdict)
    if (entry.repo && entry.number) verdictByKey.set(`${entry.repo}#${entry.number}`, entry.verdict)
  }

  let workingCount = 0
  const inFlightKeys = new Set()
  for (const lane of lanes) {
    const retainedState = lane.retained_state ?? lane.checkpoint?.position?.retained_state ?? null
    const isWorking = lane.outcome === null && retainedState !== 'idle' && retainedState !== 'pending'
    const key = issueIdentityKey(lane.issue, lane.lane)
    const verdict = verdictByKey.get(key) ?? (lane.issue?.repo && lane.issue?.number ? verdictByKey.get(`${lane.issue.repo}#${lane.issue.number}`) : null)
    if (isWorking) {
      workingCount += 1
      inFlightKeys.add(key)
    } else if (lane.pr?.number && verdict !== 'done') {
      inFlightKeys.add(key)
    }
  }
  for (const entry of issueIndex) {
    if (entry.verdict === 'handed-off') {
      inFlightKeys.add(issueIdentityKey(entry, ''))
    }
  }
  if (Array.isArray(plan.merge_queue)) {
    for (const item of plan.merge_queue) {
      const repo = item.repo ?? plan.repo ?? null
      const match = issueIndex.find(entry => entry.number === item.issue && (repo === null || entry.repo === repo))
      if (match && match.verdict !== 'done') {
        inFlightKeys.add(issueIdentityKey(match, ''))
      }
    }
  }

  return {
    working: workingCount,
    parallelCap: parallelCap ?? 'unknown',
    inFlight: inFlightKeys.size,
    maxInFlight: maxInFlight ?? 'unknown',
  }
}

function buildReferenceResolver(projection) {
  const plan = projection.checkpoint?.plan ?? {}
  const planRepo = typeof plan.repo === 'string' && plan.repo !== '' ? plan.repo : null
  const issueByRepoNum = new Map()
  const issueByNum = new Map()
  const prByRepoNum = new Map()
  const prByNum = new Map()

  const addMapSet = (map, key, value) => {
    if (!map.has(key)) map.set(key, new Set())
    map.get(key).add(value)
  }

  const registerIssue = (issue) => {
    if (!issue || !issue.number || typeof issue.url !== 'string' || issue.url === '') return
    const parsed = parseRepoFromUrl(issue.url)
    const repo = issue.repo ?? parsed?.repo ?? planRepo
    if (repo) issueByRepoNum.set(`${repo}#${issue.number}`, issue.url)
    addMapSet(issueByNum, issue.number, issue.url)
    if (positiveInt(issue.pr) !== null && parsed) {
      const prUrl = `${parsed.host}/${parsed.repo}/pull/${issue.pr}`
      prByRepoNum.set(`${parsed.repo}#${issue.pr}`, prUrl)
      addMapSet(prByNum, issue.pr, prUrl)
    }
  }

  const registerPr = (pr) => {
    if (!pr || !pr.number || typeof pr.url !== 'string' || pr.url === '') return
    const parsed = parseRepoFromUrl(pr.url)
    if (parsed) prByRepoNum.set(`${parsed.repo}#${pr.number}`, pr.url)
    addMapSet(prByNum, pr.number, pr.url)
  }

  for (const entry of (Array.isArray(plan.issue_index) ? plan.issue_index : [])) registerIssue(entry)
  for (const lane of (Array.isArray(projection.lanes) ? projection.lanes : [])) {
    registerIssue(lane.issue)
    registerPr(lane.pr)
  }
  for (const entry of (Array.isArray(projection.undispatched) ? projection.undispatched : [])) registerIssue(entry.issue)
  for (const entry of (Array.isArray(projection.blockers) ? projection.blockers : [])) registerIssue(entry.issue)

  const uniqueOf = (map, num) => {
    const set = map.get(num)
    return set && set.size === 1 ? [...set][0] : null
  }

  function contextHostRepo(context) {
    const parsed = parseRepoFromUrl(context?.url)
    if (parsed) return { host: parsed.host, repo: parsed.repo }
    if (context?.repo) return { host: 'https://github.com', repo: context.repo }
    if (planRepo) return { host: 'https://github.com', repo: planRepo }
    return null
  }

  function resolveRef({ kindHint, repo, number, context }) {
    if (repo) {
      if (kindHint === 'pr') {
        const known = prByRepoNum.get(`${repo}#${number}`)
        return { kind: 'PR', repo, number, url: known ?? `https://github.com/${repo}/pull/${number}` }
      }
      const knownIssue = issueByRepoNum.get(`${repo}#${number}`)
      if (knownIssue) return { kind: 'Issue', repo, number, url: knownIssue }
      const knownPr = prByRepoNum.get(`${repo}#${number}`)
      if (knownPr) return { kind: 'PR', repo, number, url: knownPr }
      return { kind: 'Issue', repo, number, url: `https://github.com/${repo}/issues/${number}` }
    }
    const ctx = contextHostRepo(context)
    if (kindHint === 'pr') {
      const prCtx = context?.prUrl ? parseRepoFromUrl(context.prUrl) : null
      const prRepo = prCtx?.repo ?? ctx?.repo ?? null
      const prHost = prCtx?.host ?? ctx?.host ?? 'https://github.com'
      const byPrCtx = prRepo ? prByRepoNum.get(`${prRepo}#${number}`) : null
      const unique = uniqueOf(prByNum, number)
      const url = byPrCtx ?? unique ?? (prRepo ? `${prHost}/${prRepo}/pull/${number}` : 'unknown')
      const resolvedRepo = parseRepoFromUrl(url)?.repo ?? prRepo
      return { kind: 'PR', repo: resolvedRepo, number, url }
    }
    const byCtx = ctx ? issueByRepoNum.get(`${ctx.repo}#${number}`) : null
    if (byCtx) return { kind: 'Issue', repo: parseRepoFromUrl(byCtx)?.repo ?? ctx?.repo ?? null, number, url: byCtx }
    const uniqueIssue = uniqueOf(issueByNum, number)
    if (uniqueIssue) return { kind: 'Issue', repo: parseRepoFromUrl(uniqueIssue)?.repo ?? null, number, url: uniqueIssue }
    if (ctx) return { kind: 'Issue', repo: ctx.repo, number, url: `${ctx.host}/${ctx.repo}/issues/${number}` }
    return { kind: 'Issue', repo: null, number, url: 'unknown' }
  }

  return { planRepo, resolveRef }
}

function collectLinks(projection, textFragments, seededEntries) {
  const resolver = buildReferenceResolver(projection)
  const links = []
  const seen = new Set()

  const addLink = (entry) => {
    if (!entry) return
    const key = entry.url !== 'unknown'
      ? `url:${entry.url}`
      : `unknown:${entry.kind}:${entry.repo ?? ''}:${entry.number}`
    if (seen.has(key)) return
    seen.add(key)
    links.push(entry)
  }

  for (const seed of seededEntries) addLink(seed)

  for (const fragment of textFragments) {
    const text = fragment?.text
    if (typeof text !== 'string' || text === '') continue
    const occupied = []

    const urlRe = /https?:\/\/[^\s)>\]"'`,;]+\/(issues|pull)\/([1-9][0-9]*)/g
    for (const match of text.matchAll(urlRe)) {
      const start = match.index
      const end = start + match[0].length
      occupied.push([start, end])
      const url = match[0]
      const kind = match[1] === 'pull' ? 'PR' : 'Issue'
      const number = Number(match[2])
      const parsed = parseRepoFromUrl(url)
      addLink({ kind, repo: parsed?.repo ?? null, number, url })
    }

    const overlaps = (start, end) => occupied.some(([a, b]) => start < b && end > a)

    const crossRe = /([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)#([1-9][0-9]*)/g
    for (const match of text.matchAll(crossRe)) {
      const start = match.index
      const end = start + match[0].length
      if (overlaps(start, end)) continue
      occupied.push([start, end])
      const prefix = text.slice(Math.max(0, start - 10), start)
      const kindHint = /\b(?:pr|pull)\s+$/i.test(prefix) ? 'pr' : 'issue'
      addLink(resolver.resolveRef({ kindHint, repo: match[1], number: Number(match[2]), context: fragment }))
    }

    const bareRe = /(?<![A-Za-z0-9_.-/])#([1-9][0-9]*)/g
    for (const match of text.matchAll(bareRe)) {
      const start = match.index
      const end = start + match[0].length
      if (overlaps(start, end)) continue
      const prefix = text.slice(Math.max(0, start - 10), start)
      const kindHint = /\b(?:pr|pull)\s+$/i.test(prefix) ? 'pr' : 'issue'
      addLink(resolver.resolveRef({ kindHint, repo: null, number: Number(match[1]), context: fragment }))
    }
  }

  const repos = new Set(links.map(entry => entry.repo).filter(Boolean))
  const multiRepo = repos.size > 1

  links.sort((a, b) => {
    if (a.kind !== b.kind) return a.kind === 'Issue' ? -1 : 1
    const repoCmp = (a.repo ?? '').localeCompare(b.repo ?? '')
    if (repoCmp !== 0) return repoCmp
    if (a.number !== b.number) return a.number - b.number
    return a.url.localeCompare(b.url)
  })

  if (links.length === 0) return 'Links: none'
  const lines = links.map(entry => {
    const ref = multiRepo && entry.repo ? `${entry.repo}#${entry.number}` : `#${entry.number}`
    return `- ${entry.kind} ${ref}: ${entry.url}`
  })
  return ['Links:', ...lines].join('\n')
}

export function renderBoardFromProjection(projection) {
  if (!projection || typeof projection !== 'object' || typeof projection.slate !== 'string' || !projection.checkpoint) {
    throw new Error('projection must be a valid resume-slate JSON object')
  }

  const slateId = stripEmoji(projection.slate) || 'unknown'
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

  // Part 1: Slate bar (aligned fixed-width block -> wrapped in code fence, zero emoji)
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
  const slateBarLine = `${slateId} ${bar} ${doneText} · lanes ${counts.working}/${counts.parallelCap} · in-flight ${counts.inFlight}/${counts.maxInFlight} · ${elapsed}`
  const slateBarBlock = ['```text', slateBarLine, '```'].join('\n')

  // Part 2: Lane table (exact 5 columns: Lane, Stage, Track, PR, Next)
  const tableLines = [
    `| ${LANE_TABLE_COLUMNS.join(' | ')} |`,
    `| ${LANE_TABLE_COLUMNS.map(() => '---').join(' | ')} |`,
  ]
  const textFragments = [{ text: slateBarLine, repo: planRepo, url: null }]
  const seededLinks = []
  const needsYouItems = []
  const seenNeedsYou = new Set()

  const addNeedsYou = (text, context) => {
    const clean = stripEmoji(text)
    if (!clean || seenNeedsYou.has(clean)) return
    seenNeedsYou.add(clean)
    needsYouItems.push(clean)
    textFragments.push({ text: clean, repo: context?.repo ?? planRepo, url: context?.url ?? null, prUrl: context?.prUrl ?? null })
  }

  const seedIssueLink = (issue) => {
    if (!issue?.number) return
    const url = typeof issue.url === 'string' && issue.url !== '' ? issue.url : 'unknown'
    const parsed = parseRepoFromUrl(url)
    seededLinks.push({ kind: 'Issue', repo: issue.repo ?? parsed?.repo ?? planRepo, number: issue.number, url })
  }

  const seedPrLink = (pr) => {
    if (!pr?.number) return
    const url = typeof pr.url === 'string' && pr.url !== '' ? pr.url : 'unknown'
    const parsed = parseRepoFromUrl(url)
    seededLinks.push({ kind: 'PR', repo: parsed?.repo ?? planRepo, number: pr.number, url })
  }

  for (const lane of lanes) {
    const checkpoint = lane.checkpoint && lane.checkpoint.status !== 'missing' ? lane.checkpoint : null
    const conditions = Array.isArray(checkpoint?.conditions) ? checkpoint.conditions : []
    const laneBlockers = blockers.filter(entry => entry.run_id === lane.run_id)
    const hasBlocker = checkpoint === null || laneBlockers.length > 0 || conditions.some(entry => entry.kind === 'resume-blocked')
    const statusUnreliable = !hasBlocker && lane.outcome === null && (
      conditions.some(entry => UNRELIABLE_CONDITIONS.has(entry.kind))
      || checkpoint?.next?.action === 'verify-live-state'
    )
    const caps = checkpoint?.constraints?.caps ?? plan.caps ?? null
    const issue = lane.issue ?? null
    const laneLabel = issue?.number
      ? `#${issue.number} ${shortenTitle(issue.title, lane.lane)}`
      : (stripEmoji(lane.lane) || 'unknown')
    const stageCell = formatStageCell({ kind: 'lane', lane, checkpoint, hasBlocker, statusUnreliable })
    const trackCell = buildTrack({ kind: 'lane', lane, caps, hasBlocker, statusUnreliable })
    const prCell = lane.pr?.number ? `#${lane.pr.number}` : 'none'
    const nextCell = formatNextCell({ kind: 'lane', lane, checkpoint, hasBlocker })

    tableLines.push(`| ${[laneLabel, stageCell, trackCell, prCell, nextCell].map(escapeTableCell).join(' | ')} |`)

    const ctx = { repo: issue?.repo ?? parseRepoFromUrl(issue?.url)?.repo ?? planRepo, url: issue?.url ?? null }
    seedIssueLink(issue)
    seedPrLink(lane.pr)
    const titlePortion = issue?.number ? shortenTitle(issue.title, lane.lane) : laneLabel
    textFragments.push({ text: titlePortion, ...ctx })
    if (typeof issue?.title === 'string' && issue.title !== '') {
      textFragments.push({ text: issue.title, ...ctx })
    }
    textFragments.push({ text: stageCell, ...ctx })
    textFragments.push({ text: nextCell, ...ctx })

    const laneRef = issue?.number ? `#${issue.number}` : (stripEmoji(lane.lane) || 'unknown')
    const targetUrl = lane.pr?.url ?? issue?.url ?? 'unknown'
    const needsCtx = { repo: ctx.repo, url: issue?.url ?? null, prUrl: lane.pr?.url ?? null }
    const isPromoted = lane.outcome === 'ready-for-review' || (lane.outcome == null && Boolean(lane.promotion))

    if (isPromoted) {
      if (lane.pr?.number) {
        addNeedsYou(`promoted PR #${lane.pr.number} (${laneRef}): live check required — ${targetUrl}`, needsCtx)
      } else {
        addNeedsYou(`promoted (${laneRef}): live check required — ${targetUrl}`, needsCtx)
      }
    } else if (lane.outcome !== null && lane.outcome !== undefined) {
      addNeedsYou(`ended (${sanitizeInline(lane.outcome)}) (${laneRef}): check outcome — ${targetUrl}`, needsCtx)
    }

    for (const blocker of laneBlockers) {
      addNeedsYou(`blocked (${laneRef}): ${sanitizeInline(blocker.reason, 'resume blocked')} — ${targetUrl}`, needsCtx)
    }
    if (checkpoint === null && laneBlockers.length === 0) {
      addNeedsYou(`blocked (${laneRef}): ${sanitizeInline(lane.checkpoint?.reason, 'checkpoint missing')} — ${targetUrl}`, needsCtx)
    }

    if (checkpoint) {
      for (const pending of (Array.isArray(checkpoint.pending_decisions) ? checkpoint.pending_decisions : [])) {
        if (pending.kind === 'decision-request') {
          addNeedsYou(`question (${laneRef}): ${sanitizeInline(pending.request_id, 'decision-request')} (stage ${sanitizeInline(pending.stage, 'unknown')}, round ${pending.round ?? 'unknown'}) — ${targetUrl}`, needsCtx)
        } else if (pending.kind === 'lane-blocked') {
          addNeedsYou(`blocked (${laneRef}): ${sanitizeInline(pending.summary, 'lane blocked')} — ${targetUrl}`, needsCtx)
        } else if (pending.kind === 'unreconciled-reservation') {
          addNeedsYou(`unreconciled reservation (${laneRef}): ${sanitizeInline(pending.event, 'unknown')} (${sanitizeInline(pending.action, 'unknown')}) — ${targetUrl}`, needsCtx)
        } else if (pending.kind === 'retained-lane-pending-fix') {
          addNeedsYou(`pending fix (${laneRef}): retained lane awaits reactivation — ${targetUrl}`, needsCtx)
        }
      }
      if (lane.outcome === null || lane.outcome === undefined) {
        for (const cond of conditions) {
          if (cond.kind === 'wall-clock-expired') {
            addNeedsYou(`deadline expired (${laneRef}): ${sanitizeInline(cond.deadline, 'expired')} — ${targetUrl}`, needsCtx)
          } else if (cond.kind === 'budget-exhausted') {
            addNeedsYou(`budget exhausted (${laneRef}): ${sanitizeInline(cond.stage, 'unknown')} — ${targetUrl}`, needsCtx)
          } else if (cond.kind === 'scope-changed') {
            const fields = Array.isArray(cond.fields) && cond.fields.length > 0 ? cond.fields.join(', ') : 'unknown'
            addNeedsYou(`scope changed (${laneRef}): ${fields} — ${targetUrl}`, needsCtx)
          } else if (UNRELIABLE_CONDITIONS.has(cond.kind)) {
            addNeedsYou(`live check required (${laneRef}): ${cond.kind} — ${targetUrl}`, needsCtx)
          }
        }
      }
    }
  }

  for (const blocker of blockerOnly) {
    const issue = blocker.issue ?? null
    const laneLabel = issue?.number
      ? `#${issue.number} ${shortenTitle(issue.title, blocker.lane)}`
      : (stripEmoji(blocker.lane) || 'unknown')
    const stageCell = formatStageCell({ kind: 'blocker' })
    const trackCell = buildTrack({ kind: 'blocker' })
    const prCell = 'unknown'
    const nextCell = formatNextCell({ kind: 'blocker' })
    tableLines.push(`| ${[laneLabel, stageCell, trackCell, prCell, nextCell].map(escapeTableCell).join(' | ')} |`)

    const ctx = { repo: issue?.repo ?? parseRepoFromUrl(issue?.url)?.repo ?? planRepo, url: issue?.url ?? null }
    seedIssueLink(issue)
    const titlePortion = issue?.number ? shortenTitle(issue.title, blocker.lane) : laneLabel
    textFragments.push({ text: titlePortion, ...ctx })
    if (typeof issue?.title === 'string' && issue.title !== '') {
      textFragments.push({ text: issue.title, ...ctx })
    }
    const laneRef = issue?.number ? `#${issue.number}` : (stripEmoji(blocker.lane) || 'unknown')
    const targetUrl = issue?.url ?? 'unknown'
    addNeedsYou(`blocked (${laneRef}): ${sanitizeInline(blocker.reason, 'resume blocked')} — ${targetUrl}`, ctx)
  }

  for (const entry of undispatched) {
    const issue = entry.issue ?? null
    const laneLabel = issue?.number
      ? `#${issue.number} ${shortenTitle(issue.title, entry.lane)}`
      : (stripEmoji(entry.lane) || 'unknown')
    const stageCell = formatStageCell({ kind: 'undispatched' })
    const trackCell = buildTrack({ kind: 'undispatched', caps: entry.caps ?? plan.caps ?? null })
    const prCell = 'none'
    const nextCell = formatNextCell({ kind: 'undispatched' })
    tableLines.push(`| ${[laneLabel, stageCell, trackCell, prCell, nextCell].map(escapeTableCell).join(' | ')} |`)

    const ctx = { repo: issue?.repo ?? parseRepoFromUrl(issue?.url)?.repo ?? planRepo, url: issue?.url ?? null }
    seedIssueLink(issue)
    const titlePortion = issue?.number ? shortenTitle(issue.title, entry.lane) : laneLabel
    textFragments.push({ text: titlePortion, ...ctx })
    if (typeof issue?.title === 'string' && issue.title !== '') {
      textFragments.push({ text: issue.title, ...ctx })
    }
  }

  if (lanes.length === 0 && blockerOnly.length === 0 && undispatched.length === 0) {
    tableLines.push('| (none) | - | - | none | none |')
  }

  const laneTableBlock = tableLines.join('\n')

  // Part 3: Links (full URL of every issue and PR referenced anywhere on the board)
  const linksBlock = collectLinks(projection, textFragments, seededLinks)

  // Part 4: Needs you (always last, always present, never tells operator to merge)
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
  if (!stdout) {
    throw new Error(stderr || `dev-flow-monitor.sh resume failed with exit ${res.status}`)
  }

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
  const projection = loadSlateProjection({ slateId, repoRoot, now, monitorPath })
  return renderBoardFromProjection(projection)
}

function usage() {
  return [
    'Usage: status-board.mjs --slate <slate-id> [--repo-root <path>] [--now <utc-iso>]',
    '',
    'Read-only operator status board renderer for /orchestrate.',
    'Reads lane state exclusively from `dev-flow-monitor.sh resume`.',
  ].join('\n')
}

function main(argv = process.argv.slice(2)) {
  const args = parseFlags(argv, new Set(['slate', 'repo-root', 'now']), new Set(['help']))
  if (args.help) {
    console.log(usage())
    return
  }
  const output = renderStatusBoard({
    slateId: args.slate,
    repoRoot: args['repo-root'] ?? process.cwd(),
    now: args.now,
  })
  console.log(output)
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
