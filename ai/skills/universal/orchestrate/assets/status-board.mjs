#!/usr/bin/env node
// Read-only status board renderer for /orchestrate.
// Renders a board of fixed parts (the cards only where a lane needs one) strictly from `dev-flow-monitor.sh resume` projection JSON.
import { spawnSync } from 'node:child_process'
import { realpathSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { glyphsById } from '../../dev-flow-support/assets/lib/glyph-legend.mjs'
import { parseFlags, requireId } from '../../dev-flow-support/assets/run-record.mjs'

// Stage and status glyphs come from the shared legend; the track and progress
// characters are plain text for this board only.
export const GLYPHS = Object.freeze({
  stages: glyphsById('stages'),
  status: glyphsById('status'),
  lanes: glyphsById('lanes'),
  track: Object.freeze({ done: '●', current: '◉', pending: '○', skipped: '–' }),
  progress: Object.freeze({ filled: '▰', empty: '▱' }),
})

export const PART_ORDER = Object.freeze(['slate-bar', 'lane-table', 'attention-cards', 'links', 'needs-you'])
export const LANE_TABLE_COLUMNS = Object.freeze(['Lane', 'Model', 'Stage', 'Track', 'PR', 'CI', 'Review', 'Findings', 'Next'])
export const SESSION_DEFAULTS = Object.freeze({ cadence_min: 30 })

const PROGRESS_BAR_WIDTH = 12
const TITLE_MAX_LEN = 48
const CARD_WIDTH = 76 // with what colours the line
const CARD_TEXT_MAX_LEN = 2000 // a lane status has no bound; the longest stored reason has 124 characters
const TRACK_ORDER = ['implement', 'verify', 'challenge', 'review', 'security', 'integration']
const PRE_IMPLEMENT_STAGES = new Set(['kickoff', 'claim', 'explore', 'plan'])
const EMOJI_RE = /\p{Extended_Pictographic}|\uFE0F|\u200D/gu

// The one gate for a printed text: one line, and no control or format character that a terminal or a viewer would obey.
function sanitizeInline(value, fallback = '') {
  if (value === null || value === undefined) return fallback
  const text = String(value).replace(/[\p{Cc}\p{Cf}]+/gu, ' ').replace(/\s+/g, ' ').trim()
  return text === '' ? fallback : text
}

export function stripEmoji(value) {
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

// Text for a card. It stands in a code fence, where Markdown needs no escape, and beside a drawn edge: so nothing that
// could end the fence, hide text or draw a glyph, only characters that are one column wide in every terminal, and no
// character reference, which some viewers decode in code as well.
const NOT_DRAWN_RE = /[`\p{Extended_Pictographic}\p{Emoji_Modifier}\p{Regional_Indicator}\p{M}]/gu
const OTHER_WIDTH_RE = /[^ -~\p{Script=Latin}\p{Script=Greek}\p{Script=Cyrillic}–—‘’“”«»§°·•…×±←→≤≥≠≈]|[\u{10000}-\u{10FFFF}]/gu
function plainText(value) {
  const clean = sanitizeInline(String(value ?? '').normalize('NFKC').replace(/[\p{Cc}\p{Cf}\p{Z}]/gu, ' ').replace(NOT_DRAWN_RE, '').replace(OTHER_WIDTH_RE, '?').replace(/&(?=#[\dxX]|\w+;)/g, '& '))
  return clean.length > CARD_TEXT_MAX_LEN ? `${truncateText(clean, CARD_TEXT_MAX_LEN)} (the rest is in the lane status file)` : clean
}
function wrapLines(text, width) { // whole words, and a word longer than a line in pieces
  const lines = []
  for (const word of text.split(' ').flatMap(word => word.match(new RegExp(`.{1,${width}}`, 'gu')) ?? [])) {
    if (lines.length > 0 && lines.at(-1).length + word.length < width) lines.push(`${lines.pop()} ${word}`)
    else lines.push(word)
  }
  return lines
}

// Truncate without cutting mid-token so a truncated title prints no partial reference.
function truncateText(value, maxLen) {
  const clean = sanitizeInline(value)
  if (clean.length <= maxLen) return clean
  let cut = clean.slice(0, Math.max(1, maxLen - 1))
  if (/\S/.test(clean[cut.length] ?? '')) {
    const lastSpace = cut.lastIndexOf(' ')
    if (lastSpace > 0) cut = cut.slice(0, lastSpace)
    // One word that is cut: an address or a reference goes whole, since a part of its number names another one.
    else if (/:\/\/|#[0-9]/.test(clean.split(' ')[0])) cut = ''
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

// The one gate for a printed address: a whole issue or pull request address whose host, repository, kind (`issues` or `pull`)
// and number are those the row expects. Its `url` is printed; a refused address is `unknown` and decides nothing else.
function parseRepoFromUrl(url, expected = {}) {
  if (typeof url !== 'string') return null
  const match = url.match(/^(https?:\/\/[A-Za-z0-9.-]+(?::[0-9]+)?)\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/(issues|pull)\/([1-9][0-9]*)\/?$/)
  if (!match) return null
  const found = { host: match[1], repo: match[2], kind: match[3], number: Number(match[4]) }
  if (Object.keys(found).some(key => expected[key] != null && String(expected[key]).toLowerCase() !== String(found[key]).toLowerCase())) return null
  return { ...found, url: `${match[1]}/${match[2]}/${match[3]}/${match[4]}` }
}

function normalizeTrackStage(stage) {
  if (typeof stage !== 'string' || stage === '') return null
  return PRE_IMPLEMENT_STAGES.has(stage) ? 'implement' : stage
}

const isPromoted = lane => lane.facts?.slot?.state === 'promoted'

function stageGlyph(stage) {
  const slot = normalizeTrackStage(stage)
  return GLYPHS.stages[slot] ?? GLYPHS.status.waiting
}

// The projection states whether a lane's saved status is reliable; where it does not say so, it is not.
const isLaneUnreliable = checkpoint => Boolean(checkpoint) && checkpoint.status_reliable !== true

// The projection's cards (harmon-devkit#2526): what each condition is called and how its box looks, then what it states
// and asks for. The fence's language colours a line by how it begins, cyan also by how it ends; the title says the same in
// words. A quote or a backslash in the text could end cyan, so `safe` swaps them there; red and grey need no swap.
const RED = { fence: 'diff', start: '- ', end: '', safe: line => line }
const CYAN = { fence: 'json', start: '"', end: '":', safe: line => line.replace(/"/g, "'").replace(/\\/g, '/') }
const GREY = { fence: 'glsl', start: '# ', end: '', safe: line => line }
export const CARD_LOOKS = Object.freeze({
  blocked: { title: 'BLOCKED', ...RED },
  question: { title: 'QUESTION', ...CYAN },
  'findings-at-cap': { title: 'OPEN AT CAP', ...RED },
  'past-deadline': { title: 'PAST DEADLINE', ...RED },
  stalled: { title: 'STALLED', ...GREY },
  'usage-paused': { title: 'USAGE PAUSED', ...GREY },
})
function cardFacts(card, evaluatedMs) {
  const at = iso => { // the date only where it is not the board's own
    const [time, now] = [iso, evaluatedMs].map(value => new Date(value).toISOString())
    return `${time.slice(0, 10) === now.slice(0, 10) ? '' : `${time.slice(0, 10)} `}${time.slice(11, 16)} UTC`
  }
  const where = `in ${card.stage}${card.round > 0 ? ` round ${card.round}` : ''}, since`
  switch (card.kind) {
    case 'blocked': return [plainText(card.summary), `${where} ${at(card.since)}`]
    case 'question': return card.request_id === null ? [`its pane waits for input since ${at(card.since)}`]
      : [plainText(`${card.request_id}: ${card.summary}`), `${where} ${at(card.since)}`, ...(card.pane_since ? ['its pane waits for input as well'] : [])]
    case 'findings-at-cap': return card.stages.map(entry => `${severityText(entry).join(', ')} open in ${entry.stage}, cap reached at ${entry.used} of ${entry.ceiling} ${entry.stage === 'integration' ? 'cycles' : 'rounds'}`)
    case 'past-deadline': return [`deadline ${at(card.deadline)} passed (limit ${card.wall_clock_min}m)`]
    case 'stalled': return [`no pane change for ${formatDuration(evaluatedMs - Date.parse(card.since))} (limit ${card.threshold_minutes}m)`]
    case 'usage-paused': return ['the usage limit of its model is reached']
  }
}
const cardStep = (card, clean) => ({
  blocked: 'answer the lane (live check)', question: card.request_id ? `answer ${clean(card.request_id)} (live check)` : 'answer the prompt in its pane',
  'findings-at-cap': 'decide: more rounds, split, or stop', 'past-deadline': 'decide: more time, or stop',
  stalled: 'one nudge, then relaunch from the brief', 'usage-paused': 'wait for the limit to reset, or decide on another model',
})[card.kind]

function drawCard({ cards, ref, title, model, next, evaluatedMs }) {
  const { fence, start, end, safe } = CARD_LOOKS[cards[0].kind]
  const width = CARD_WIDTH - start.length - end.length
  const words = cards.map(card => CARD_LOOKS[card.kind].title).join(' · ')
  const named = `${words} · ${ref}`
  // Beside the conditions stand the issue, its title and the model while they fit; else the issue gets a line of its own.
  const tag = model && named.length + model.length + 2 < width - 6 ? ` ${model} ` : ''
  const room = width - 7 - tag.length
  const head = named.length > room ? words : room - named.length > 8 ? `${named} ${truncateText(title, room - named.length - 1)}`.trim() : named
  const lines = [...(named.length > room ? [`${ref} ${title}`] : []), ...cards.flatMap(card => cardFacts(card, evaluatedMs)), `next: ${next}`]
  const box = [`╭─ ${head} ${'─'.repeat(width - 6 - head.length - tag.length)}${tag}─╮`,
    ...lines.flatMap(line => wrapLines(line, width - 4)).map(line => `│ ${line.padEnd(width - 4)} │`), `╰${'─'.repeat(width - 2)}╯`]
  return [`\`\`\`${fence}`, ...box.map(line => `${start}${safe(line)}${end}`), '```'].join('\n')
}

// Null when a card of the lane already says all of it.
function unreliableReasons(checkpoint, cards) {
  const carded = cond => cards.some(card => (cond.kind === 'wall-clock-expired' && card.kind === 'past-deadline') ||
    (cond.kind === 'budget-exhausted' && card.stages?.some(entry => entry.stage === cond.stage)))
  const parts = []
  const seen = new Set()
  const add = label => { if (label && !seen.has(label)) { seen.add(label); parts.push(label) } }
  for (const cond of (Array.isArray(checkpoint?.conditions) ? checkpoint.conditions : [])) {
    if (carded(cond)) continue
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
  return parts.length > 0 ? parts.join(', ') : checkpoint?.conditions?.some(carded) ? null : 'verify-live-state'
}

// The projection's facts, printed as they are stated. A missing fact is `unknown` and a
// result for an older head is `stale`; neither depends on whether the lane status is reliable.
function factCell(fact, render) {
  if (!fact || fact.status === 'missing') return 'unknown'
  return fact.status === 'stale' ? 'stale' : render(fact)
}

const severityText = (counts, suffix = '') => ['P0', 'P1', 'P2', 'P3'].filter(priority => counts?.[priority] > 0).map(priority => `${counts[priority]} ${priority}${suffix}`)

function factCells(facts) {
  // A received finding nobody has decided yet is never silent, also where the open ones cannot be read.
  const undecided = factCell(facts?.undecided, fact => fact.count)
  return {
    model: factCell(facts?.model, fact => escapeUntrusted(stripEmoji(fact.model), 'unknown')),
    ci: factCell(facts?.ci, fact => ({ pass: `${GLYPHS.status.clean} pass`, pending: `${GLYPHS.status.waiting} pending`, fail: 'fail', skipped: 'skipped' })[fact.state] ?? 'unknown'),
    review: factCell(facts?.review, fact => {
      const text = { clean: `${GLYPHS.status.clean} clean`, pending: `${GLYPHS.status.waiting} pending`, findings: 'findings', escalate: `${GLYPHS.status.blocked} escalate` }[fact.verdict]
      return text === undefined ? 'unknown' : `${text}${fact.carried ? ` ${GLYPHS.lanes.carried}` : ''}`
    }),
    findings: facts?.findings?.status === 'missing' && undecided > 0 ? `unknown · ${undecided} undecided` : factCell(facts?.findings, fact => {
      const parts = [...severityText(fact.open), ...severityText(fact.reported_only, ' reported')]
      if (parts.length === 0) parts.push('none')
      if (undecided !== 0) parts.push(`${undecided} undecided`)
      return `${[fact.open, fact.reported_only].some(counts => counts?.P0 > 0 || counts?.P1 > 0) ? `${GLYPHS.status.p0_p1_open} ` : ''}${parts.join(' · ')}`
    }),
  }
}

// Track draws the projection's stage list as it is stated: six stages, one character each.
function buildTrack({ kind, lane, hasBlocker, unreliable }) {
  if (kind === 'blocker' || hasBlocker || unreliable) return 'unknown'
  if (kind === 'undispatched') return GLYPHS.track.pending.repeat(TRACK_ORDER.length)
  const drawn = (Array.isArray(lane.stages?.list) ? lane.stages.list : []).map(entry => GLYPHS.track[entry?.state])
  return drawn.length === TRACK_ORDER.length && drawn.every(Boolean) ? drawn.join('') : 'unknown'
}

function formatStageCell({ kind, lane, checkpoint, hasBlocker, unreliable }) {
  if (kind === 'blocker') return `${GLYPHS.status.blocked} blocked`
  if (kind === 'undispatched') return `${GLYPHS.status.waiting} queued`
  if (hasBlocker) {
    return lane.outcome != null
      ? `${GLYPHS.status.blocked} ended (${escapeUntrusted(lane.outcome, 'unknown')})`
      : `${GLYPHS.status.blocked} blocked`
  }
  if (lane.facts?.slot?.state === 'pending-fix') return `${GLYPHS.lanes.fix_round} fix pending`
  if (lane.facts?.slot?.state === 'back-in-draft') return 'back in draft'
  if (isPromoted(lane)) return `${GLYPHS.status.converged} promoted`
  if (lane.outcome !== null && lane.outcome !== undefined) return `${GLYPHS.status.blocked} ended (${escapeUntrusted(lane.outcome, 'unknown')})`
  if (lane.facts?.slot?.state === 'parked') return `${GLYPHS.lanes.parked} parked`
  if (unreliable) return 'unknown'
  const stage = sanitizeInline(lane.stage)
  if (!stage) return 'unknown'
  if (stage === 'challenge' || stage === 'review' || stage === 'integration') {
    const budget = checkpoint?.budgets?.[stage]
    if (stage === 'integration' && nonNegativeInt(budget?.charged) !== null && positiveInt(budget.authorized_ceiling) !== null) {
      return `${stageGlyph(stage)} ${stage} · ${budget.charged}/${budget.authorized_ceiling} cycles`
    }
    if (budget && nonNegativeInt(budget.adjudicated_rounds) !== null && positiveInt(budget.authorized_ceiling) !== null) {
      const open = positiveInt(lane.facts?.round_in_progress?.round)
      return `${stageGlyph(stage)} ${stage} · ${budget.adjudicated_rounds}/${budget.authorized_ceiling} adjudicated${open === null ? '' : ` · round ${open} open`}`
    }
    if (budget?.status === 'disabled' || (stage === 'integration' && budget?.cap === 0)) {
      return `${stageGlyph(stage)} ${stage} · ${nonNegativeInt(budget.charged) ?? 0}/0 ${stage === 'integration' ? 'cycles' : 'adjudicated'}`
    }
    return `${stageGlyph(stage)} ${stage} unknown`
  }
  return `${stageGlyph(stage)} ${stage}`
}

const DECIDED_NEXT = { 'record-merge': 'record the merge in the plan', 'maintainer-decision': 'maintainer decides on the closed PR', 'close-abandoned': 'close the run as abandoned' }

// A lane with a card has one next step, here and on the card: what its most urgent condition asks for. Only a step that
// has to come before any answer stands, and a stall or a usage pause changes nothing but waiting, not a live check.
const BEFORE_A_CARD = new Set(['reconcile-reservation', 'reactivate-lane', 'check-draft'])
const WAITING = new Set(['await-lane', 'await-merge-queue', 'unknown'])
const QUEUE_TURN = 'its turn in the merge queue (live handoff check)'

function formatNextCell({ kind, lane, checkpoint, hasBlocker, unreliable, cards: [card] = [], clean = escapeUntrusted }) {
  if (kind === 'blocker' || hasBlocker) return 'resolve blocker (live check)'
  if (kind === 'undispatched') {
    // A reactivated lane holds its slot already: it waits for no ready set, only for its fresh run.
    if (lane.next) return DECIDED_NEXT[lane.next.action] ?? 'start its fresh run'
    const [reason] = lane.readiness?.state === 'waiting' ? lane.readiness.reasons : []
    return reason ? `waits: ${escapeUntrusted(truncateText(stripEmoji(reason), TITLE_MAX_LEN))}` : 'check the ready set'
  }
  const action = checkpoint?.next?.action
  if (DECIDED_NEXT[action]) return DECIDED_NEXT[action]
  if (card && !BEFORE_A_CARD.has(action) && ((WAITING.has(action) && !unreliable) || !['stalled', 'usage-paused'].includes(card.kind))) return cardStep(card, clean)
  if (unreliable) return 'verify live state'
  const detail = escapeUntrusted(checkpoint?.next?.detail)
  switch (action) {
    case 'observe-pr':
      return isPromoted(lane)
        ? "waits for the maintainer's merge (live check)"
        : `check ended run (${escapeUntrusted(lane.outcome, 'unknown')})`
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
    case 'reactivate-lane':
      return 'reactivate for the fix'
    case 'check-draft': return 'back in draft (live check)'
    case 'take-queue-turn': return QUEUE_TURN
    case 'await-merge-queue':
      return 'wait in the merge queue'
    case 'await-lane':
      return 'await lane (live check)'
    default:
      return 'unknown (live check)'
  }
}

// The recorded counts and the Codex total come from the projection; only the caps they stand against are read here.
function slateCounts(projection) {
  const plan = projection.checkpoint?.plan ?? {}
  const breadth = plan.breadth ?? {}
  const maxParallel = positiveInt(breadth.max_parallel_agents)
  const dispatcherCap = positiveInt(plan.parallel_cap)
  const parallelCap = maxParallel !== null && dispatcherCap !== null
    ? Math.min(maxParallel, dispatcherCap)
    : (dispatcherCap ?? maxParallel)
  const maxInFlight = positiveInt(breadth.max_in_flight) ?? maxParallel ?? dispatcherCap

  const recorded = projection.checkpoint?.recorded_counts
  const cycles = projection.checkpoint?.codex_cycles
  const spent = nonNegativeInt(cycles?.charged)
  const known = nonNegativeInt(cycles?.known?.charged)
  return {
    working: nonNegativeInt(recorded?.working) ?? 'unknown',
    parallelCap: parallelCap ?? 'unknown',
    inFlight: nonNegativeInt(recorded?.in_flight) ?? 'unknown',
    maxInFlight: maxInFlight ?? 'unknown',
    codex: spent !== null ? `${spent}${cycles.exempt > 0 ? ` (+${cycles.exempt} exempt)` : ''}`
      : `unknown${known === null ? '' : ` (${known} known)`}`,
  }
}

// Invariant: bare #N resolves only in its own row's repository; only owner/repo#N resolves elsewhere.
function collectLinks(projection, rawFragments, seededEntries, multiRepo) {
  const plan = projection.checkpoint?.plan ?? {}
  const planRepo = typeof plan.repo === 'string' && plan.repo !== '' ? plan.repo : null
  const issueByRepoNum = new Map()
  const prByRepoNum = new Map()

  // Repository names differ in case from one text to the next; a reference is looked up without it.
  const keyOf = (repo, number) => `${repo.toLowerCase()}#${number}`
  const registerIssue = issue => {
    const parsed = parseRepoFromUrl(issue?.url, { kind: 'issues', number: issue?.number })
    if (!issue?.number || !parsed) return
    issueByRepoNum.set(keyOf(issue.repo ?? parsed.repo, issue.number), parsed.url)
    if (positiveInt(issue.pr) !== null) {
      prByRepoNum.set(keyOf(parsed.repo, issue.pr), `${parsed.host}/${parsed.repo}/pull/${issue.pr}`)
    }
  }

  for (const entry of (Array.isArray(plan.issue_index) ? plan.issue_index : [])) registerIssue(entry)
  // What the rows bind is known by the links they seeded, which passed the gate; a refused address is known nowhere.
  for (const seed of seededEntries) {
    if (seed.url !== 'unknown' && seed.repo) (seed.kind === 'PR' ? prByRepoNum : issueByRepoNum).set(keyOf(seed.repo, seed.number), seed.url)
  }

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
        return { kind: 'PR', repo, number, url: prByRepoNum.get(keyOf(repo, number)) ?? `https://github.com/${repo}/pull/${number}` }
      }
      const knownIssue = issueByRepoNum.get(keyOf(repo, number))
      if (knownIssue) return { kind: 'Issue', repo, number, url: knownIssue }
      const knownPr = prByRepoNum.get(keyOf(repo, number))
      if (knownPr) return { kind: 'PR', repo, number, url: knownPr }
      return { kind: 'Issue', repo, number, url: `https://github.com/${repo}/issues/${number}` }
    }
    const ctx = rowHostRepo(context)
    if (kindHint === 'pr') {
      const prCtx = context?.prUrl ? parseRepoFromUrl(context.prUrl) : null
      const prRepo = prCtx?.repo ?? ctx?.repo ?? null
      const prHost = prCtx?.host ?? ctx?.host ?? 'https://github.com'
      const url = prRepo ? (prByRepoNum.get(keyOf(prRepo, number)) ?? `${prHost}/${prRepo}/pull/${number}`) : 'unknown'
      return { kind: 'PR', repo: prRepo, number, url }
    }
    if (!ctx) return { kind: 'Issue', repo: null, number, url: 'unknown' }
    // A bare number that is a known pull request of the row's repository links as one.
    const knownPr = issueByRepoNum.has(keyOf(ctx.repo, number)) ? undefined : prByRepoNum.get(keyOf(ctx.repo, number))
    if (knownPr) return { kind: 'PR', repo: ctx.repo, number, url: knownPr }
    const url = issueByRepoNum.get(keyOf(ctx.repo, number)) ?? `${ctx.host}/${ctx.repo}/issues/${number}`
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
    // References are read from the text as it is printed, after the gate for a text.
    const text = sanitizeInline(fragment?.text)
    if (text === '') continue
    const occupied = []
    const overlaps = (start, end) => occupied.some(([a, b]) => start < b && end > a)

    for (const match of text.matchAll(/https?:\/\/[^\s)>\]"'`,;]+\/(issues|pull)\/([1-9][0-9]*)/g)) {
      occupied.push([match.index, match.index + match[0].length])
      const parsed = parseRepoFromUrl(match[0])
      if (parsed) addLink({ kind: match[1] === 'pull' ? 'PR' : 'Issue', repo: parsed.repo, number: parsed.number, url: parsed.url })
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

  const allRepos = new Set(links.map(entry => entry.repo?.toLowerCase()).filter(Boolean))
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
  for (const entry of [...blockerOnly, ...undispatched, ...(projection.deliveries_without_lane ?? [])]) {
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
  const deliveries = Array.isArray(projection.deliveries_without_lane) ? projection.deliveries_without_lane : []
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
  const counts = slateCounts(projection)
  const startedMs = Date.parse(projection.checkpoint.started_at)
  const evaluatedMs = Date.parse(projection.checkpoint.evaluated_at)
  const elapsed = Number.isFinite(startedMs) && Number.isFinite(evaluatedMs) && evaluatedMs >= startedMs
    ? formatDuration(evaluatedMs - startedMs)
    : 'unknown'
  const slateBarLine = `${slateId} ${bar} ${doneText} · lanes ${counts.working}/${counts.parallelCap} recorded · in-flight ${counts.inFlight}/${counts.maxInFlight} recorded · ${elapsed} · Codex ${counts.codex} · watcher ${factCell(projection.checkpoint.watcher_health, fact => `${fact.state} (last heartbeat ${formatDuration(fact.age_seconds * 1000)} ago)`)}`
  const unwatchedPanes = [...lanes, ...blockerOnly].filter(lane => !lane.outcome && !lane.facts?.pane?.agent).map(lane => stripEmoji(lane.lane).replace(/`/g, ''))
  const coverage = projection.checkpoint.watcher_health?.state === 'healthy' && unwatchedPanes.length
    ? `, pane not watched: ${unwatchedPanes.join(', ')}` : ''
  const slateBarBlock = ['```text', slateBarLine + coverage, '```'].join('\n')

  // Part 2: Lane table, one cell per LANE_TABLE_COLUMNS entry
  const tableLines = [
    `| ${LANE_TABLE_COLUMNS.join(' | ')} |`,
    `| ${LANE_TABLE_COLUMNS.map(() => '---').join(' | ')} |`,
  ]
  const addRow = ({ label, facts, stage, track, pr, next }) => {
    const { model, ci, review, findings } = facts
    tableLines.push(`| ${[label, model, stage, track, pr, ci, review, findings, next].join(' | ')} |`)
  }
  const noFacts = { model: '-', ci: '-', review: '-', findings: '-' }
  const prCellOf = (pr, repo, state) => {
    const ended = ['closed', 'merged'].includes(state?.state) ? ` ${state.state}` : ''
    return pr?.number ? `${formatRef(parseRepoFromUrl(pr.url)?.repo ?? repo, pr.number)}${ended}` : 'none'
  }
  const rawFragments = []
  const seededLinks = []
  const needsYouItems = []
  const seenNeedsYou = new Set()
  const cards = Array.isArray(projection.checkpoint.cards) ? projection.checkpoint.cards : []
  const boxes = new Map()

  const addNeedsYou = (displayText, rawText, context) => {
    const clean = stripEmoji(displayText)
    if (!clean || seenNeedsYou.has(clean)) return
    seenNeedsYou.add(clean)
    needsYouItems.push(clean)
    if (typeof rawText === 'string' && rawText !== '') {
      rawFragments.push({ text: rawText, repo: context?.repo ?? planRepo, url: context?.url ?? null, prUrl: context?.prUrl ?? null })
    }
  }

  const addClosed = (state, ref, laneRef, url, ctx) => {
    if (state?.state === 'closed') addNeedsYou(`closed PR ${ref} (${laneRef}): closed without a merge, decide what happens to it — ${url}`, '', ctx)
  }

  // Each seeds the link of a row and returns the address that may be printed for it, else `unknown`.
  const seedIssueLink = issue => {
    if (!issue?.number) return 'unknown'
    const repo = issue.repo ?? parseRepoFromUrl(issue.url)?.repo ?? planRepo
    const url = parseRepoFromUrl(issue.url, { repo, kind: 'issues', number: issue.number })?.url ?? 'unknown'
    seededLinks.push({ kind: 'Issue', repo, number: issue.number, url })
    return url
  }
  // `row` is what the row expects of a pull request's address: the host of its issue's address and its repository.
  const seedPrLink = (pr, row) => {
    if (!pr?.number) return 'unknown'
    const url = parseRepoFromUrl(pr.url, { ...row, kind: 'pull', number: pr.number })?.url ?? 'unknown'
    seededLinks.push({ kind: 'PR', repo: parseRepoFromUrl(pr.url)?.repo ?? row.repo ?? planRepo, number: pr.number, url })
    return url
  }
  const rowOf = (issue, repo) => ({ host: parseRepoFromUrl(issue?.url)?.host, repo })

  for (const lane of lanes) {
    const checkpoint = lane.checkpoint && lane.checkpoint.status !== 'missing' ? lane.checkpoint : null
    const laneBlockers = blockers.filter(entry => entry.run_id === lane.run_id)
    const conditions = Array.isArray(checkpoint?.conditions) ? checkpoint.conditions : []
    const conflicts = Array.isArray(checkpoint?.conflicts) ? checkpoint.conflicts : []
    const hasBlocker = checkpoint === null || laneBlockers.length > 0 || conditions.some(entry => entry.kind === 'resume-blocked')
    const unreliable = !hasBlocker && isLaneUnreliable(checkpoint)
    const issueDisputed = unreliable && conflicts.some(entry => entry?.field === 'issue')

    const issue = lane.issue ?? null
    const issueRepo = issue?.repo ?? parseRepoFromUrl(issue?.url)?.repo ?? planRepo
    const effectivePr = lane.pr ?? lane.plan_pr ?? null
    const prRepo = parseRepoFromUrl(effectivePr?.url)?.repo ?? issueRepo
    // The plan and the run each bind a pull request and the projection says that they differ: both are shown.
    const otherPr = conflicts.some(entry => entry?.field === 'pr') ? lane.plan_pr : null
    const laneNameEsc = escapeUntrusted(stripEmoji(lane.lane), 'unknown')
    const laneRef = !issueDisputed && issue?.number ? formatRef(issueRepo, issue.number) : laneNameEsc
    const laneLabel = issueDisputed
      ? `${laneNameEsc} (unknown)`
      : (issue?.number ? `${laneRef} ${formatTitle(issue.title, lane.lane)}` : laneNameEsc)
    const stageCell = formatStageCell({ kind: 'lane', lane, checkpoint, hasBlocker, unreliable })
    const trackCell = buildTrack({ kind: 'lane', lane, hasBlocker, unreliable })
    const laneCards = cards.filter(card => card.run_id === lane.run_id)
    const step = { kind: 'lane', lane, checkpoint, hasBlocker, unreliable, cards: laneCards }
    const nextCell = formatNextCell(step)
    addRow({ label: laneLabel, facts: factCells(lane.facts), stage: stageCell, track: trackCell,
      pr: `${prCellOf(effectivePr, issueRepo, lane.facts?.pr_state)}${otherPr ? ` (run) · ${prCellOf(otherPr, issueRepo)} (plan)` : ''}`, next: nextCell })

    const issueUrl = seedIssueLink(issue)
    const prUrl = seedPrLink(effectivePr, rowOf(issue, issueRepo))
    seedPrLink(otherPr, rowOf(issue, issueRepo))
    const ctx = { repo: issueRepo, url: issue?.url ?? null, prUrl: prUrl === 'unknown' ? null : prUrl }
    if (typeof issue?.title === 'string' && issue.title !== '') rawFragments.push({ text: issue.title, ...ctx })

    // A disputed issue number never supplies the target of a line.
    const targetUrl = effectivePr ? prUrl : issueDisputed ? 'unknown' : issueUrl
    if (otherPr) addNeedsYou(`pull request bindings differ (${laneRef}): run ${prCellOf(effectivePr, issueRepo)}, plan ${prCellOf(otherPr, issueRepo)}, live check required — ${targetUrl}`, '', ctx)
    const carded = new Set(laneCards.map(card => card.kind))
    if (laneCards.length > 0) {
      const named = !issueDisputed && issue?.number
      boxes.set(lane.run_id, drawCard({ cards: laneCards, ref: named ? laneRef : plainText(lane.lane), title: named ? plainText(issue.title).replace(/^\([^)]+\):\s*/, '') : '',
        model: plainText(lane.facts?.model?.model), next: formatNextCell({ ...step, clean: plainText }), evaluatedMs }))
      for (const card of laneCards) rawFragments.push({ text: `${card.request_id ?? ''} ${card.summary ?? ''}`, ...ctx })
      addNeedsYou(`see the card (${laneRef}) — ${targetUrl}`, '', ctx)
    }
    addClosed(lane.facts?.pr_state, formatRef(prRepo, effectivePr?.number), laneRef, targetUrl, ctx)

    if (hasBlocker) {
      for (const blocker of laneBlockers) {
        addNeedsYou(`blocked (${laneRef}): ${escapeUntrusted(blocker.reason, 'resume blocked')} — ${targetUrl}`, blocker.reason, ctx)
      }
      if (laneBlockers.length === 0) {
        const reason = lane.checkpoint?.reason ?? 'checkpoint missing'
        addNeedsYou(`blocked (${laneRef}): ${escapeUntrusted(reason, 'checkpoint missing')} — ${targetUrl}`, reason, ctx)
      }
    } else if (unreliable) {
      // Invariant: an unreliable lane prints only its cards and its live-check line, and nothing else.
      const reasons = unreliableReasons(checkpoint, laneCards)
      // Differing bindings have their own line above: one line, not two that say the same.
      if (reasons !== null && reasons !== 'conflict (pr)') addNeedsYou(`live check required (${laneRef}): ${reasons} — ${targetUrl}`, '', ctx)
    } else {
      const unwatched = (projection.unwatched ?? []).some(entry => entry.lane === lane.lane)
      if (DECIDED_NEXT[checkpoint.next?.action]) { /* Next says the one thing left to do, and a closed one has its line above */ }
      else if (nextCell === QUEUE_TURN) addNeedsYou(`first in the queue PR ${formatRef(prRepo, effectivePr?.number)} (${laneRef}): catch up if behind, live handoff check, then promote — ${targetUrl}`, '', ctx)
      else if (isPromoted(lane) || checkpoint.next?.action === 'check-draft') {
        const word = checkpoint.next?.action === 'check-draft' ? 'back in draft' : 'promoted'
        const prTag = effectivePr?.number ? `${word} PR ${formatRef(prRepo, effectivePr.number)} (${laneRef})` : `${word} (${laneRef})`
        addNeedsYou(`${prTag}: live check required${unwatched ? ', in no watcher command' : ''} — ${targetUrl}`, '', ctx)
      } else if (lane.outcome !== null && lane.outcome !== undefined && lane.facts?.slot?.state !== 'pending-fix') {
        addNeedsYou(`ended (${escapeUntrusted(lane.outcome)}) (${laneRef}): check outcome${unwatched ? ', in no watcher command' : ''} — ${targetUrl}`, '', ctx)
      }
      // A spent budget that no card names is stated; it is no reason to doubt the lane's status.
      const spent = conditions.filter(entry => lane.outcome == null && entry.kind === 'budget-exhausted' && !laneCards.some(card => card.stages?.some(item => item.stage === entry.stage))).map(entry => escapeUntrusted(entry.stage, 'unknown'))
      if (spent.length > 0) addNeedsYou(`budget spent (${laneRef}): ${spent.join(', ')} — ${targetUrl}`, '', ctx)
      for (const pending of (Array.isArray(checkpoint?.pending_decisions) ? checkpoint.pending_decisions : [])) {
        if (carded.has({ 'decision-request': 'question', 'lane-blocked': 'blocked' }[pending.kind])) continue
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
    addRow({ label: laneLabel, facts: factCells(blocker.facts), stage: formatStageCell({ kind: 'blocker' }), track: buildTrack({ kind: 'blocker' }),
      pr: 'unknown', next: formatNextCell({ kind: 'blocker' }) })

    const ctx = { repo: issueRepo, url: issue?.url ?? null }
    const issueUrl = seedIssueLink(issue)
    if (typeof issue?.title === 'string' && issue.title !== '') rawFragments.push({ text: issue.title, ...ctx })
    addNeedsYou(`blocked (${laneRef}): ${escapeUntrusted(blocker.reason, 'resume blocked')} — ${issueUrl}`, blocker.reason, ctx)
  }

  for (const entry of undispatched) {
    const issue = entry.issue ?? null
    const issueRepo = issue?.repo ?? parseRepoFromUrl(issue?.url)?.repo ?? planRepo
    const laneRef = issue?.number ? formatRef(issueRepo, issue.number) : escapeUntrusted(stripEmoji(entry.lane), 'unknown')
    const laneLabel = issue?.number ? `${laneRef} ${formatTitle(issue.title, entry.lane)}` : escapeUntrusted(stripEmoji(entry.lane), 'unknown')
    addRow({ label: laneLabel, facts: noFacts, stage: formatStageCell({ kind: 'undispatched' }), track: buildTrack({ kind: 'undispatched' }),
      pr: prCellOf(entry.plan_pr, issueRepo, entry.pr_state), next: formatNextCell({ kind: 'undispatched', lane: entry }) })
    const prUrl = seedPrLink(entry.plan_pr, rowOf(issue, issueRepo))
    addClosed(entry.pr_state, prCellOf(entry.plan_pr, issueRepo), laneRef, prUrl, { repo: issueRepo, url: issue?.url ?? null })
    if ((projection.unwatched ?? []).some(item => item.lane === entry.lane)) addNeedsYou(`reactivated PR ${prCellOf(entry.plan_pr, issueRepo)} (${laneRef}): in no watcher command — ${prUrl}`, '', {})

    const ctx = { repo: issueRepo, url: issue?.url ?? null }
    seedIssueLink(issue)
    if (typeof issue?.title === 'string' && issue.title !== '') rawFragments.push({ text: issue.title, ...ctx })
    for (const reason of (entry.readiness?.reasons ?? []).slice(0, 1)) rawFragments.push({ text: reason, ...ctx })
  }

  for (const entry of deliveries) {
    const { issue, pr } = entry
    const issueRepo = issue?.repo ?? parseRepoFromUrl(issue?.url)?.repo ?? planRepo
    const laneRef = formatRef(issueRepo, issue.number)
    addRow({ label: `${laneRef} ${formatTitle(issue.title, laneRef)}`, facts: factCells(null), stage: 'no lane entry', track: 'unknown',
      pr: prCellOf(pr, issueRepo, entry.pr_state), next: DECIDED_NEXT[entry.next?.action] ?? 'check the delivery (live check)' })
    seedIssueLink(issue)
    addClosed(entry.pr_state, prCellOf(pr, issueRepo), laneRef, seedPrLink(pr, rowOf(issue, issueRepo)), { repo: issueRepo, url: issue.url ?? null })
    if (typeof issue.title === 'string' && issue.title !== '') rawFragments.push({ text: issue.title, repo: issueRepo, url: issue.url ?? null })
  }

  if (tableLines.length === 2) addRow({ label: '(none)', facts: noFacts, stage: '-', track: '-', pr: 'none', next: 'none' })

  const laneTableBlock = tableLines.join('\n')
  const linksBlock = collectLinks(projection, rawFragments, seededLinks, multiRepo)
  // Without a watcher that is known to run, a missing card says nothing about a working lane.
  if (projection.checkpoint.watcher_health?.state !== 'healthy' && lanes.some(lane => lane.facts?.slot?.holds_working_slot)) {
    addNeedsYou('stalled, usage and pane-prompt cards are not known: no watcher is known to run, arm it', '', {})
  }
  const needsYouBlock = needsYouItems.length === 0
    ? 'Needs you: none'
    : ['Needs you:', ...needsYouItems.map(item => `- ${item}`)].join('\n')
  // One box for each lane with a card, in the order of the projection: by its most urgent condition.
  const drawn = [...new Set(cards.map(card => card.run_id))].map(id => boxes.get(id)).filter(Boolean)

  return [slateBarBlock, laneTableBlock, ...drawn, linksBlock, needsYouBlock].join('\n\n')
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
