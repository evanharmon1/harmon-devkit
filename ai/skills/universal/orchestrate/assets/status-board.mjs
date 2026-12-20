#!/usr/bin/env node
// Read-only status board renderer for /orchestrate.
// Reads durable slate state and prints a fixed-layout board without writing anything.
import { execFileSync } from 'node:child_process'
import { existsSync, readFileSync, readdirSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  issueKey, itemKey, itemRepository, parseFlags, readJson, requireId, stateRoot, validateFile,
} from '../../dev-flow-support/assets/run-record.mjs'
import { authorizedCeiling } from '../../dev-flow-support/assets/lib/cap-authorizations.mjs'

// Glyph legend as structured data matching AGENTS.md § "Stage Ledger".
// Extended glyphs and event banners are tracked separately so callers can extend this table.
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
  'attention-cards',
  'links',
  'needs-you',
])

export const LANE_TABLE_COLUMNS = Object.freeze([
  'Lane',
  'Model',
  'Stage',
  'Track',
  'PR',
  'CI',
  'Review',
  'Findings',
  'In stage',
  'Quiet',
  'Next',
])

export const STYLES = Object.freeze(['combined', 'table-only', 'cards-only'])

export const ATTENTION_RULES = Object.freeze([
  'stalled',
  'blocked',
  'past-deadline',
  'cap-open-p0-p1',
  'question',
])

export const SESSION_DEFAULTS = Object.freeze({
  style: 'combined',
  cadence_min: 30,
  stall_threshold_min: 30,
})

const PROGRESS_BAR_WIDTH = 12
const TITLE_MAX_LEN = 26
const CARD_MIN_INNER_WIDTH = 56
const PRE_CONFIDENCE_STAGES = new Set(['kickoff', 'claim', 'explore', 'plan', 'implement'])
const EMOJI_RE = /\p{Extended_Pictographic}|\uFE0F|\u200D/gu

const optionalJson = file => existsSync(file) ? readJson(file, file) : null
const listDir = dir => existsSync(dir) ? readdirSync(dir).sort() : []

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

function parsePositiveInt(name, value) {
  if (typeof value === 'number') {
    if (Number.isSafeInteger(value) && value > 0) return value
    throw new Error(`${name} must be a positive integer, got ${JSON.stringify(value)}`)
  }
  if (typeof value === 'string' && /^[1-9][0-9]*$/.test(value)) {
    const parsed = Number(value)
    if (Number.isSafeInteger(parsed) && parsed > 0) return parsed
  }
  throw new Error(`${name} must be a positive integer, got ${JSON.stringify(value)}`)
}

function parseIsoTimestamp(name, value) {
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$/.test(value)) {
    throw new Error(`${name} must be a UTC ISO-8601 timestamp, got ${JSON.stringify(value)}`)
  }
  const ms = Date.parse(value)
  if (!Number.isFinite(ms)) throw new Error(`${name} is not a valid timestamp: ${JSON.stringify(value)}`)
  return ms
}

function formatDuration(ms) {
  if (!Number.isFinite(ms) || ms < 0) return '-'
  const totalMinutes = Math.floor(ms / 60000)
  if (totalMinutes < 1) return '0m'
  const days = Math.floor(totalMinutes / 1440)
  const hours = Math.floor((totalMinutes % 1440) / 60)
  const minutes = totalMinutes % 60
  if (days > 0) return hours > 0 ? `${days}d${hours}h` : `${days}d`
  if (hours > 0) return minutes > 0 ? `${hours}h${minutes}m` : `${hours}h`
  return `${minutes}m`
}

function formatQuiet(ms) {
  if (!Number.isFinite(ms) || ms < 60000) return 'none'
  return formatDuration(ms)
}

function formatProgressBar(done, total, width = PROGRESS_BAR_WIDTH) {
  if (!Number.isFinite(total) || total <= 0) {
    return GLYPHS.progress.empty.repeat(width)
  }
  const clamped = Math.max(0, Math.min(total, done))
  const filled = Math.round((clamped / total) * width)
  return GLYPHS.progress.filled.repeat(filled) + GLYPHS.progress.empty.repeat(width - filled)
}

function extractSessionDefaultsTable(policyObj) {
  if (!policyObj || typeof policyObj !== 'object') return null
  const table = policyObj.session_defaults ?? policyObj.session ?? null
  if (!table || typeof table !== 'object' || Array.isArray(table)) return null
  return table
}

export function resolveSessionDefaults(policySources = [], overrides = {}) {
  let style = SESSION_DEFAULTS.style
  let cadenceMin = SESSION_DEFAULTS.cadence_min
  let stallThresholdMin = SESSION_DEFAULTS.stall_threshold_min
  let styleSource = 'fallback'
  let cadenceSource = 'fallback'

  for (const entry of policySources) {
    if (!entry || !entry.policy) continue
    const table = extractSessionDefaultsTable(entry.policy)
    if (!table) continue
    const candidateStyle = table.status_board_style
    if (candidateStyle !== undefined && candidateStyle !== null && styleSource === 'fallback') {
      style = String(candidateStyle)
      styleSource = entry.source
    }
    const candidateCadence = table.status_board_cadence_minutes
    if (candidateCadence !== undefined && candidateCadence !== null && cadenceSource === 'fallback') {
      cadenceMin = parsePositiveInt('status_board_cadence_minutes', candidateCadence)
      cadenceSource = entry.source
    }
    if (table.stall_threshold_min !== undefined && table.stall_threshold_min !== null) {
      stallThresholdMin = parsePositiveInt('stall_threshold_min', table.stall_threshold_min)
    }
  }

  if (overrides.style !== undefined) {
    style = String(overrides.style)
    styleSource = 'cli'
  }
  if (overrides.cadenceMin !== undefined) {
    cadenceMin = parsePositiveInt('--cadence-min', overrides.cadenceMin)
    cadenceSource = 'cli'
  }
  if (overrides.stallThresholdMin !== undefined) {
    stallThresholdMin = parsePositiveInt('--stall-threshold-min', overrides.stallThresholdMin)
  }

  if (!STYLES.includes(style)) {
    throw new Error(`--style must be one of ${STYLES.join(', ')}, got ${JSON.stringify(style)}`)
  }
  return {
    style,
    cadence_min: cadenceMin,
    stall_threshold_min: stallThresholdMin,
    sources: { style: styleSource, cadence_min: cadenceSource },
  }
}

export function parseWatchState(text) {
  const state = {
    present: true,
    agent: new Map(),
    progress: new Map(),
    prompt: new Map(),
    heartbeatSec: null,
    ci: new Map(),
    behind: new Map(),
    threads: new Map(),
    watching: new Map(),
    terminal: new Map(),
    openPr: new Map(),
    degrade: new Map(),
    rateUntilSec: null,
    usage: new Map(),
    wallclock: null,
  }
  for (const rawLine of text.split(/\r?\n/)) {
    if (!rawLine) continue
    const parts = rawLine.split('\t')
    const [kind, key = '', value = '', extra = '', detail = ''] = parts
    switch (kind) {
      case 'AGENT':
        state.agent.set(key, value)
        break
      case 'PROGRESS': {
        const changedSec = /^[0-9]+$/.test(extra) ? Number(extra) : null
        const stalled = /^[0-9]+$/.test(detail) ? Number(detail) : 0
        state.progress.set(key, { fingerprint: value, changedSec, stalled })
        break
      }
      case 'PROMPT': {
        const firstSec = /^[0-9]+$/.test(value) ? Number(value) : null
        const lastSec = /^[0-9]+$/.test(extra) ? Number(extra) : null
        state.prompt.set(key, { firstSec, lastSec, detail })
        break
      }
      case 'HEARTBEAT':
        if (key === 'run' && /^[0-9]+$/.test(value)) state.heartbeatSec = Number(value)
        break
      case 'CI': {
        const colon = value.indexOf(':')
        if (colon > 0) {
          const head = value.slice(0, colon)
          try {
            const checks = JSON.parse(value.slice(colon + 1))
            if (Array.isArray(checks)) state.ci.set(key, { head, checks })
          } catch {
            // Ignore malformed watcher snapshot row rather than crashing status rendering.
          }
        }
        break
      }
      case 'BEHIND': {
        const segs = value.split(':')
        if (segs.length >= 3 && /^[0-9]+$/.test(segs[2])) {
          state.behind.set(key, { base: segs[0], head: segs[1], behindBy: Number(segs[2]) })
        }
        break
      }
      case 'THREAD': {
        const idx = key.lastIndexOf(':')
        if (idx > 0) {
          const prKey = key.slice(0, idx)
          const id = key.slice(idx + 1)
          const resolved = value.startsWith('true:')
          const list = state.threads.get(prKey) ?? []
          list.push({ id, resolved })
          state.threads.set(prKey, list)
        }
        break
      }
      case 'WATCHING': {
        const [head, draft] = value.split(':')
        state.watching.set(key, { head, draft: draft === 'true' })
        break
      }
      case 'TERMINAL': {
        const [terminalState, head = ''] = value.split(':')
        state.terminal.set(key, { state: terminalState, head })
        break
      }
      case 'OPEN-PR':
        if (/^[1-9][0-9]*$/.test(value)) state.openPr.set(key, Number(value))
        break
      case 'DEGRADE':
        state.degrade.set(key, { firstFailure: value, notified: extra, detail })
        break
      case 'RATE':
        if (key === 'github' && /^[0-9]+$/.test(value)) state.rateUntilSec = Number(value)
        break
      case 'USAGE':
        state.usage.set(key, value === '1')
        break
      case 'WALLCLOCK':
        if (key === 'run') state.wallclock = { warned: value, deadlineSec: /^[0-9]+$/.test(extra) ? Number(extra) : null }
        break
      default:
        break
    }
  }
  return state
}

function emptyWatchState() {
  return {
    present: false,
    agent: new Map(),
    progress: new Map(),
    prompt: new Map(),
    heartbeatSec: null,
    ci: new Map(),
    behind: new Map(),
    threads: new Map(),
    watching: new Map(),
    terminal: new Map(),
    openPr: new Map(),
    degrade: new Map(),
    rateUntilSec: null,
    usage: new Map(),
    wallclock: null,
  }
}

function lookupLaneMap(map, laneLabel, nonce) {
  if (nonce && map.has(`${laneLabel}:${nonce}`)) return map.get(`${laneLabel}:${nonce}`)
  if (map.has(laneLabel)) return map.get(laneLabel)
  for (const [k, v] of map.entries()) {
    if (k.startsWith(`${laneLabel}:`)) return v
  }
  return null
}

function findLatestBriefFacts(root, slate, runId, runDir) {
  const candidates = []
  const ownerDir = join(root, 'slates', slate, 'orchestrator', runId)
  for (const nonce of listDir(ownerDir)) {
    const file = join(ownerDir, nonce, 'lane-brief.md')
    if (existsSync(file)) candidates.push({ nonce, file })
  }
  for (const name of listDir(runDir)) {
    const match = name.match(/^lane-brief-(.+)\.md$/)
    if (match) candidates.push({ nonce: match[1], file: join(runDir, name) })
  }
  let best = null
  for (const candidate of candidates) {
    try {
      const body = readFileSync(candidate.file, 'utf8')
      const start = body.split('<!-- BEGIN SCHEMA-BOUND ENVELOPE FACTS -->')[1]
      if (!start) continue
      const section = start.split('<!-- END SCHEMA-BOUND ENVELOPE FACTS -->')[0]
      const jsonMatch = section.match(/```json\s*([\s\S]*?)```/)
      if (!jsonMatch) continue
      const facts = JSON.parse(jsonMatch[1])
      if (!best || (facts.generation ?? 0) >= (best.facts.generation ?? 0)) {
        best = { file: candidate.file, nonce: facts?.sentinels?.attempt_nonce ?? candidate.nonce, facts }
      }
    } catch {
      // Ignore unreadable or malformed historical brief copies.
    }
  }
  return best
}

function formatModelLabel(rawModel, harness, roleTier) {
  const source = sanitizeInline(rawModel)
  if (source) {
    const lower = source.toLowerCase()
    if (lower.includes('opus')) return 'Opus'
    if (lower.includes('sonnet')) return 'Sonnet'
    if (lower.includes('haiku')) return 'Haiku'
    if (lower.includes('fable')) return 'Fable'
    if (lower.includes('neon')) return 'Neon'
    if (lower.includes('helium')) return 'Helium'
    if (lower.includes('sol')) return 'Sol'
    if (lower.includes('codex')) return 'Codex'
    const gptMatch = lower.match(/gpt-[0-9]+(?:\.[0-9]+)?/)
    if (gptMatch) return gptMatch[0].toUpperCase()
    if (lower.includes('gemini')) return 'Gemini'
    if (lower.includes('claude')) return 'Claude'
    return truncateText(stripEmoji(source), 14)
  }
  const h = sanitizeInline(harness).toLowerCase()
  if (h === 'antigravity') return 'Antigravity'
  if (h.startsWith('claude')) return 'Claude'
  if (h.startsWith('codex')) return 'Codex'
  if (h) return truncateText(stripEmoji(harness), 14)
  const tier = sanitizeInline(roleTier)
  return tier ? truncateText(stripEmoji(tier), 14) : '-'
}

function readPasses(runDir) {
  const passesDir = join(runDir, 'passes')
  const items = []
  for (const name of listDir(passesDir)) {
    if (!name.endsWith('.json')) continue
    try {
      const doc = readJson(join(passesDir, name), name)
      items.push({ name, doc })
    } catch {
      // Skip malformed pass files so board rendering remains resilient.
    }
  }
  return items
}

function readAdjudications(runDir) {
  const adjDir = join(runDir, 'adjudications')
  const items = []
  for (const name of listDir(adjDir)) {
    const match = name.match(/^(challenge|review|integration)-r([0-9]+)\.json$/)
    if (!match) continue
    try {
      const doc = readJson(join(adjDir, name), name)
      items.push({ stage: match[1], round: Number(match[2]), doc })
    } catch {
      // Skip malformed adjudication files.
    }
  }
  items.sort((a, b) => a.stage.localeCompare(b.stage) || a.round - b.round)
  return items
}

function computeFindings(run, adjudications) {
  const settledIds = new Set((run?.settlements ?? []).map(entry => entry.finding_id))
  const byStage = new Map()
  for (const item of adjudications) {
    const list = byStage.get(item.stage) ?? []
    list.push(item)
    byStage.set(item.stage, list)
  }
  const exitedStages = new Map()
  for (const tr of run?.stage_transitions ?? []) {
    if (typeof tr.exit === 'string') exitedStages.set(tr.stage, tr.exit)
  }

  let openP0 = 0
  let openP1 = 0
  let openP2 = 0
  let openP3 = 0
  const openP0P1ByStage = new Map()

  for (const [stage, rounds] of byStage.entries()) {
    const latest = rounds.at(-1)
    const stageExit = exitedStages.get(stage) ?? null
    const stageExitedClean = typeof stageExit === 'string' && !/cap|block|escalat/i.test(stageExit)
    const latestOpenBlocking = (latest?.doc?.adjudications ?? []).filter(entry =>
      !settledIds.has(entry.finding_id) &&
      entry.disposition !== 'decline' &&
      (entry.adjudicated_priority === 'P0' || entry.adjudicated_priority === 'P1'),
    )
    if (!stageExitedClean) {
      let stageBlocking = 0
      for (const entry of latestOpenBlocking) {
        if (entry.adjudicated_priority === 'P0') openP0 += 1
        if (entry.adjudicated_priority === 'P1') openP1 += 1
        stageBlocking += 1
      }
      if (stageBlocking > 0) openP0P1ByStage.set(stage, stageBlocking)
    }

    for (const roundDoc of rounds) {
      for (const entry of roundDoc.doc?.adjudications ?? []) {
        if (settledIds.has(entry.finding_id) || entry.disposition === 'decline') continue
        const isLatest = roundDoc === latest
        if (entry.adjudicated_priority === 'P2') {
          if (entry.disposition === 'defer' || (isLatest && !stageExitedClean && entry.disposition !== 'file' && entry.disposition !== 'split')) {
            openP2 += 1
          }
        } else if (entry.adjudicated_priority === 'P3') {
          if (entry.disposition === 'defer' || (isLatest && !stageExitedClean && entry.disposition !== 'file' && entry.disposition !== 'split')) {
            openP3 += 1
          }
        }
      }
    }
  }

  return { openP0, openP1, openP2, openP3, openP0P1ByStage }
}

function formatFindingsCell(findings) {
  const parts = []
  if (findings.openP0 > 0) parts.push(`${GLYPHS.status.p0_p1_open} ${findings.openP0} P0`)
  if (findings.openP1 > 0) parts.push(`${GLYPHS.status.p0_p1_open} ${findings.openP1} P1`)
  if (findings.openP2 > 0) parts.push(`${GLYPHS.status.p2_deferred} ${findings.openP2} P2`)
  if (findings.openP3 > 0) parts.push(`${GLYPHS.status.p3_noted} ${findings.openP3} P3`)
  return parts.length > 0 ? parts.join(' · ') : 'none'
}

function formatFindingsPlain(findings) {
  const parts = []
  if (findings.openP0 > 0) parts.push(`${findings.openP0} P0`)
  if (findings.openP1 > 0) parts.push(`${findings.openP1} P1`)
  if (findings.openP2 > 0) parts.push(`${findings.openP2} P2`)
  if (findings.openP3 > 0) parts.push(`${findings.openP3} P3`)
  return parts.length > 0 ? parts.join(', ') : 'none'
}

function computeCiStatus(watchCi, latestIntegratorPass, hasPr) {
  if (!hasPr) return { key: 'none', cell: '-', plain: '-' }
  const checks = watchCi?.checks ?? latestIntegratorPass?.payload?.checks ?? null
  if (!Array.isArray(checks) || checks.length === 0) return { key: 'none', cell: '-', plain: '-' }
  const conclusions = checks.map(c => String(c.conclusion ?? c.status ?? '').toUpperCase())
  if (conclusions.some(c => ['FAILURE', 'FAIL', 'TIMED_OUT', 'CANCELLED', 'ACTION_REQUIRED', 'ERROR', 'STARTUP_FAILURE', 'STALE'].includes(c))) {
    return { key: 'fail', cell: GLYPHS.status.p0_p1_open, plain: 'fail' }
  }
  if (conclusions.some(c => ['IN_PROGRESS', 'QUEUED', 'PENDING', 'EXPECTED', 'WAITING', 'REQUESTED', 'UNKNOWN', ''].includes(c))) {
    return { key: 'pending', cell: GLYPHS.status.waiting, plain: 'pending' }
  }
  return { key: 'ok', cell: GLYPHS.status.clean, plain: 'ok' }
}

function computeReviewStatus({ hasPr, isReadyOrMerged, stage, latestIntegratorPass, watchThreads, findings }) {
  if (!hasPr) return { key: 'none', cell: '-', plain: '-' }
  if (isReadyOrMerged) return { key: 'ok', cell: GLYPHS.status.clean, plain: 'ok' }
  const openThreads = (watchThreads ?? []).filter(t => !t.resolved).length
  const payload = latestIntegratorPass?.payload ?? null
  const unanswered = Array.isArray(payload?.unanswered_thread_roots) ? payload.unanswered_thread_roots.length : 0
  const verdict = String(payload?.verdict ?? '').toLowerCase()
  if (findings.openP0 + findings.openP1 > 0 && stage === 'integration') {
    return { key: 'blocked', cell: GLYPHS.status.p0_p1_open, plain: 'open P0/P1' }
  }
  if (verdict === 'blocked' || verdict === 'changes-requested' || verdict === 'fail') {
    return { key: 'blocked', cell: GLYPHS.status.p0_p1_open, plain: 'changes' }
  }
  if (openThreads > 0 || unanswered > 0) {
    return { key: 'threads', cell: GLYPHS.status.waiting, plain: 'threads' }
  }
  if (verdict === 'clean' || verdict === 'ready' || verdict === 'pass') {
    return { key: 'ok', cell: GLYPHS.status.clean, plain: 'ok' }
  }
  if (stage === 'integration' || stage === 'ci') {
    return { key: 'waiting', cell: GLYPHS.status.waiting, plain: 'waiting' }
  }
  return { key: 'none', cell: '-', plain: '-' }
}

function buildPipelineStages(caps) {
  const stages = ['implement', 'verify']
  if (caps?.challenge !== 0) stages.push('challenge')
  if (caps?.review !== 0) stages.push('review')
  stages.push('security', 'ci')
  if (caps?.integration !== 0) stages.push('integration')
  stages.push('ready')
  return stages
}

function renderTrack(stages, currentStage, stateKind) {
  if (stateKind === 'merged' || stateKind === 'ready') {
    return GLYPHS.track.done.repeat(stages.length)
  }
  if (stateKind === 'queued') {
    return GLYPHS.track.pending.repeat(stages.length)
  }
  const normalized = PRE_CONFIDENCE_STAGES.has(currentStage) ? 'implement' : currentStage
  const idx = stages.indexOf(normalized)
  if (idx < 0) return GLYPHS.track.current + GLYPHS.track.pending.repeat(Math.max(0, stages.length - 1))
  return GLYPHS.track.done.repeat(idx) + GLYPHS.track.current + GLYPHS.track.pending.repeat(stages.length - idx - 1)
}

function countCodexCycles(run, passes) {
  const checkerReceipts = Array.isArray(run?.checker_cycle_receipts) ? run.checker_cycle_receipts.length : 0
  let maxIntegratorCycle = 0
  let confidenceCodexPasses = 0
  for (const item of passes) {
    const doc = item.doc
    const role = doc?.role ?? ''
    if (role === 'integrator') {
      const cycle = Number(doc?.payload?.codex_cycle ?? doc?.payload?.integration_round ?? 0)
      if (Number.isFinite(cycle) && cycle > maxIntegratorCycle) maxIntegratorCycle = cycle
    } else if (role === 'challenger' || role === 'reviewer') {
      const slot = String(doc?.slot ?? item.name).toLowerCase()
      const harness = String(doc?.producer?.harness ?? '').toLowerCase()
      if (slot.includes('codex') || harness.includes('codex')) confidenceCodexPasses += 1
    }
  }
  return Math.max(checkerReceipts, maxIntegratorCycle) + confidenceCodexPasses
}

function computeWatcherHealth(watch, nowMs, cadenceMin) {
  if (!watch.present) return 'none'
  const nowSec = Math.floor(nowMs / 1000)
  if (watch.rateUntilSec !== null && watch.rateUntilSec > nowSec) return 'rate-limited'
  if (watch.degrade.size > 0) return 'degraded'
  if (watch.heartbeatSec === null) return 'ok'
  const staleLimitSec = Math.max(cadenceMin * 60 * 2, 1800)
  return (nowSec - watch.heartbeatSec) > staleLimitSec ? 'stale' : 'ok'
}

export function projectStatusBoard({
  slate,
  repoRoot = process.cwd(),
  now = null,
  policyPath = null,
  style = undefined,
  cadenceMin = undefined,
  stallThresholdMin = undefined,
}) {
  const slateId = requireId('slate', slate)
  const nowMs = now === null || now === undefined
    ? Math.floor(Date.now() / 1000) * 1000
    : parseIsoTimestamp('--now', now)
  const resolvedRoot = execFileSync('git', ['-C', resolve(repoRoot), 'rev-parse', '--show-toplevel'], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  }).trim()
  const { root } = stateRoot(resolvedRoot)
  const planFile = join(root, 'slates', slateId, 'plan.json')
  if (!existsSync(planFile)) throw new Error(`no durable plan for slate ${slateId}`)
  validateFile('plan', planFile, `slate ${slateId}'s ${planFile}`)
  const planDoc = readJson(planFile, planFile)
  if (planDoc.slate_id !== slateId) {
    throw new Error(`${planFile} records slate_id ${JSON.stringify(planDoc.slate_id)}, not ${slateId}`)
  }
  const plan = Array.isArray(planDoc.revisions) ? planDoc.revisions.at(-1)?.plan : null
  if (!Array.isArray(plan?.issues) || !Array.isArray(plan?.lanes)) {
    throw new Error(`plan has no readable issues and lanes: ${planFile}`)
  }

  const watchFile = join(root, 'slates', slateId, 'lane-watch.state')
  const watch = existsSync(watchFile) ? parseWatchState(readFileSync(watchFile, 'utf8')) : emptyWatchState()

  const cliPolicy = policyPath ? readJson(resolve(policyPath), policyPath) : null
  const policySources = []
  if (cliPolicy) policySources.push({ source: 'policy-file', policy: cliPolicy })
  if (plan.policy) policySources.push({ source: 'plan.policy', policy: plan.policy })

  const retainedEntries = new Map((plan.retained_lanes ?? []).map(entry => [entry.lane.run_id, entry]))
  const plannedLanes = []
  const seenRunIds = new Set()
  for (const lane of [...plan.lanes, ...(plan.retained_lanes ?? []).map(entry => entry.lane)]) {
    if (seenRunIds.has(lane.run_id)) continue
    seenRunIds.add(lane.run_id)
    plannedLanes.push(lane)
  }

  for (const lane of plannedLanes) {
    const lanePolicy = optionalJson(join(root, 'runs', lane.run_id, 'policy.json'))
    if (lanePolicy) {
      policySources.push({ source: `runs/${lane.run_id}/policy.json`, policy: lanePolicy })
      break
    }
  }

  const defaults = resolveSessionDefaults(policySources, {
    style,
    cadenceMin,
    stallThresholdMin,
  })

  const issuesByKey = new Map(plan.issues.map(entry => [itemKey(plan, entry), entry]))
  const defaultBase = plan.default_branch ?? 'main'
  const lanes = []
  const attentionCards = []
  const needsYou = []
  let totalCodexCycles = 0
  let activeWorkingLanes = 0
  let inFlightLanes = 0
  const mergedIssueKeys = new Set(
    plan.issues.filter(entry => entry.verdict === 'done').map(entry => itemKey(plan, entry)),
  )

  for (const lane of plannedLanes) {
    const runId = requireId('run-id', lane.run_id)
    const runDir = join(root, 'runs', runId)
    const runFile = join(runDir, 'run.json')
    const laneRepo = itemRepository(plan, lane) ?? plan.repo ?? null
    const iKey = issueKey(plan, lane.issue, laneRepo)
    const issueEntry = issuesByKey.get(iKey) ?? null
    const issueTitle = sanitizeInline(issueEntry?.title, lane.lane)
    const shortTitle = shortenTitle(issueTitle, lane.lane)
    const issueUrl = issueEntry?.url ?? (laneRepo ? `https://github.com/${laneRepo}/issues/${lane.issue}` : null)

    const profile = plan.lane_profiles?.find(entry => entry.lane === lane.lane)?.policy
    const retained = retainedEntries.get(runId) ?? null
    const lanePolicyFile = optionalJson(join(runDir, 'policy.json'))
    const policy = profile ?? retained?.policy ?? lanePolicyFile ?? plan.policy ?? {}
    const caps = policy?.caps ?? policy?.rounds ?? plan.policy?.caps ?? {}
    const rigor = typeof policy?.rigor === 'string' ? policy.rigor : (policy?.rigor?.level ?? plan.policy?.rigor ?? 'standard')

    let run = null
    let loadBlocker = null
    if (existsSync(runFile)) {
      try {
        validateFile('run', runFile, runFile)
        run = readJson(runFile, runFile)
      } catch (error) {
        loadBlocker = sanitizeInline(error.message, 'invalid run record')
      }
    }

    const briefInfo = findLatestBriefFacts(root, slateId, runId, runDir)
    const facts = briefInfo?.facts ?? null
    const nonce = briefInfo?.nonce ?? null

    let laneStatus = null
    if (nonce && existsSync(join(runDir, `lane-status-${nonce}.json`))) {
      const statusPath = join(runDir, `lane-status-${nonce}.json`)
      try {
        validateFile('lane-status', statusPath, statusPath)
        laneStatus = readJson(statusPath, statusPath)
      } catch (error) {
        loadBlocker = loadBlocker ?? sanitizeInline(error.message, 'invalid lane-status')
      }
    }

    const passes = run ? readPasses(runDir) : []
    const adjudications = run ? readAdjudications(runDir) : []
    const findings = computeFindings(run, adjudications)
    totalCodexCycles += countCodexCycles(run, passes)

    const implementerPass = [...passes].reverse().find(p => p.doc?.role === 'implementer')?.doc ?? null
    const latestIntegratorPass = [...passes].reverse().find(p => p.doc?.role === 'integrator')?.doc ?? null
    const rawModel = facts?.model ?? facts?.implementer_model ?? implementerPass?.producer?.model ?? null
    const model = formatModelLabel(rawModel, facts?.harness, policy?.role_tiers?.implementer ?? plan.policy?.role_tiers?.implementer)

    const watchOpenPr = lookupLaneMap(watch.openPr, lane.lane, nonce)
    const prNumber = run?.pr?.number ?? (typeof issueEntry?.pr === 'object' ? issueEntry?.pr?.number : issueEntry?.pr) ?? watchOpenPr ?? null
    const prUrl = run?.pr?.url ?? (typeof issueEntry?.pr === 'object' ? issueEntry?.pr?.url : null) ??
      (prNumber && laneRepo ? `https://github.com/${laneRepo}/pull/${prNumber}` : null)
    const prKey = prNumber && laneRepo ? `${laneRepo}#${prNumber}` : null

    const watchTerminal = prKey ? watch.terminal.get(prKey) : null
    const watchCi = prKey ? watch.ci.get(prKey) : null
    const watchBehind = prKey ? watch.behind.get(prKey) : null
    const watchThreads = prKey ? watch.threads.get(prKey) : null
    const watchProgress = lookupLaneMap(watch.progress, lane.lane, nonce)
    const watchPrompt = lookupLaneMap(watch.prompt, lane.lane, nonce)
    const watchAgent = watch.agent.get(lane.lane) ?? null

    const isMerged = watchTerminal?.state === 'MERGED' || issueEntry?.verdict === 'done'
    if (isMerged) mergedIssueKeys.add(iKey)
    const isClosed = watchTerminal?.state === 'CLOSED'
    const isReady = !isMerged && !isClosed && (run?.outcome === 'ready-for-review' || Boolean(run?.promotion))
    const isQueued = !run && !loadBlocker && !isMerged

    const transitions = run?.stage_transitions ?? []
    const latestTransition = transitions.at(-1) ?? null
    let rawStage = latestTransition?.stage ?? 'implement'
    if (laneStatus && run?.outcome === null) {
      const trMs = latestTransition?.entered_at ? Date.parse(latestTransition.entered_at) : 0
      const stMs = Date.parse(laneStatus.updated_at)
      if (!Number.isFinite(trMs) || stMs >= trMs) rawStage = laneStatus.stage
    }
    const normalizedStage = PRE_CONFIDENCE_STAGES.has(rawStage) ? 'implement' : rawStage

    const stateKind = isMerged ? 'merged' : isReady ? 'ready' : isQueued ? 'queued' : 'active'
    const pipeline = buildPipelineStages(caps)
    const track = renderTrack(pipeline, normalizedStage, stateKind)

    // Stage round / cap calculation
    const stageRounds = (stageName) => {
      const adjMax = adjudications.filter(a => a.stage === stageName).reduce((m, a) => Math.max(m, a.round), 0)
      const passMax = passes.filter(p => (p.doc?.stage ?? '') === stageName).reduce((m, p) => Math.max(m, Number(p.doc?.round ?? 0)), 0)
      const statusRound = laneStatus?.stage === stageName ? laneStatus.round : 0
      if (stageName === 'integration') {
        const integCycles = Math.max(
          run?.checker_cycle_receipts?.length ?? 0,
          passes.filter(p => p.doc?.role === 'integrator').reduce((m, p) => Math.max(m, Number(p.doc?.payload?.integration_round ?? p.doc?.payload?.codex_cycle ?? 0)), 0),
        )
        return Math.max(adjMax, passMax, statusRound, integCycles)
      }
      return Math.max(adjMax, passMax, statusRound)
    }

    const stageCap = (stageName) => {
      const baseCap = caps?.[stageName]
      if (!Number.isInteger(baseCap) || baseCap <= 0) return null
      return run ? authorizedCeiling(run, stageName, baseCap) : baseCap
    }

    const isActiveRun = Boolean(run) && run.outcome === null && !isMerged && !isClosed
    if (isActiveRun) activeWorkingLanes += 1
    if (!isMerged && !isClosed && (isActiveRun || isReady || Boolean(prNumber))) inFlightLanes += 1

    const ci = computeCiStatus(watchCi, latestIntegratorPass, Boolean(prNumber))
    const review = computeReviewStatus({
      hasPr: Boolean(prNumber),
      isReadyOrMerged: isReady || isMerged,
      stage: normalizedStage,
      latestIntegratorPass,
      watchThreads,
      findings,
    })

    // In-stage duration
    const stageStartIso = latestTransition?.entered_at ?? run?.started_at ?? null
    const stageStartMs = stageStartIso ? Date.parse(stageStartIso) : NaN
    const inStageStr = isQueued || !Number.isFinite(stageStartMs) ? '-' : formatDuration(Math.max(0, nowMs - stageStartMs))

    // Quiet duration
    let quietMs = NaN
    if (isActiveRun) {
      const candidatesMs = []
      if (watchProgress?.changedSec !== null && watchProgress?.changedSec !== undefined) {
        candidatesMs.push(watchProgress.changedSec * 1000)
      }
      if (laneStatus?.updated_at) {
        const parsed = Date.parse(laneStatus.updated_at)
        if (Number.isFinite(parsed)) candidatesMs.push(parsed)
      }
      if (candidatesMs.length === 0 && Number.isFinite(stageStartMs)) {
        candidatesMs.push(stageStartMs)
      }
      if (candidatesMs.length > 0) {
        quietMs = Math.max(0, nowMs - Math.max(...candidatesMs))
      }
    }
    const quietStr = isQueued ? '-' : (isReady || isMerged || isClosed ? 'none' : formatQuiet(quietMs))

    // Deadline calculation
    const startedMs = run?.started_at ? Date.parse(run.started_at) : NaN
    const wallClockMin = caps?.wall_clock_min
    let deadlineMs = null
    if (Number.isFinite(startedMs) && Number.isFinite(wallClockMin)) {
      deadlineMs = startedMs + wallClockMin * 60000
    } else if (facts?.deadline) {
      const parsed = Date.parse(facts.deadline)
      if (Number.isFinite(parsed)) deadlineMs = parsed
    }
    const deadlineIso = deadlineMs !== null ? new Date(deadlineMs).toISOString().replace('.000Z', 'Z') : null

    // Evaluate the EXACT FIVE attention rules:
    // 1. stalled  2. blocked  3. past-deadline  4. cap-open-p0-p1  5. question
    const tripped = []
    const stallThresholdMs = defaults.stall_threshold_min * 60000

    // Rule 1: stalled
    if (isActiveRun && ((Number.isFinite(quietMs) && quietMs > stallThresholdMs) || watchProgress?.stalled === 1)) {
      const paneNote = watchPrompt ? 'pane shows a prompt' : 'pane shows no prompt'
      const quietLabel = Number.isFinite(quietMs) ? formatDuration(quietMs) : `>${defaults.stall_threshold_min}m`
      tripped.push({
        rule: 'stalled',
        detail: `no write for ${quietLabel} (threshold ${defaults.stall_threshold_min}m); ${paneNote}`,
        next: 'one nudge, then relaunch from the brief',
      })
    }

    // Rule 2: blocked
    const isBlocked = Boolean(loadBlocker) ||
      laneStatus?.state === 'blocked' ||
      run?.outcome === 'escalated' ||
      (watchAgent === 'blocked' && laneStatus?.state !== 'decision-request' && !watchPrompt) ||
      watchTerminal?.state === 'UNREADABLE'
    if (isBlocked) {
      const reason = stripEmoji(
        loadBlocker ??
        (laneStatus?.state === 'blocked' ? laneStatus.summary : null) ??
        (run?.outcome === 'escalated' ? latestTransition?.exit : null) ??
        (watchTerminal?.state === 'UNREADABLE' ? `PR #${prNumber} unreadable` : null) ??
        'lane reported blocked',
      )
      tripped.push({
        rule: 'blocked',
        detail: reason,
        next: 'inspect blocker evidence and unblock or re-brief',
      })
    }

    // Rule 3: past-deadline
    if (isActiveRun && deadlineMs !== null && nowMs > deadlineMs) {
      const overdue = formatDuration(nowMs - deadlineMs)
      tripped.push({
        rule: 'past-deadline',
        detail: `deadline ${deadlineIso} passed (${overdue} overdue)`,
        next: 'record terminal deadline blocker and stop lane',
      })
    }

    // Rule 4: cap-open-p0-p1
    let capBlockingStage = null
    let capBlockingRound = 0
    let capBlockingCeiling = 0
    let capBlockingCount = 0
    for (const s of ['challenge', 'review', 'integration']) {
      const openBlocking = findings.openP0P1ByStage.get(s) ?? 0
      if (openBlocking <= 0) continue
      const ceil = stageCap(s)
      const round = stageRounds(s)
      if ((ceil !== null && round >= ceil) || (run?.outcome === 'capped' && normalizedStage === s)) {
        capBlockingStage = s
        capBlockingRound = round
        capBlockingCeiling = ceil ?? round
        capBlockingCount = openBlocking
        break
      }
    }
    if (capBlockingStage !== null) {
      tripped.push({
        rule: 'cap-open-p0-p1',
        detail: `${capBlockingStage} cap reached (${capBlockingRound}/${capBlockingCeiling}) with ${capBlockingCount} P0/P1 still open`,
        next: 'escalate to operator for cap or scope decision',
      })
    }

    // Rule 5: question
    const hasQuestion = laneStatus?.state === 'decision-request' || Boolean(watchPrompt)
    if (hasQuestion) {
      const reqId = laneStatus?.state === 'decision-request' ? laneStatus.request_id : null
      const qDetail = stripEmoji(
        (laneStatus?.state === 'decision-request' ? laneStatus.summary : null) ??
        (watchPrompt?.detail || 'operator input requested in pane'),
      )
      tripped.push({
        rule: 'question',
        detail: reqId ? `${reqId}: ${qDetail}` : qDetail,
        next: 'answer operator question to resume lane',
      })
    }

    for (const item of tripped) {
      attentionCards.push({
        rule: item.rule,
        lane: lane.lane,
        issueNumber: lane.issue,
        shortTitle,
        model,
        rigor,
        detail: item.detail,
        next: item.next,
      })
    }

    // Stage cell formatting (glyph + stage + optional round/cap)
    let stageCell
    let stagePlain
    if (isMerged) {
      stageCell = `${GLYPHS.status.clean} merged`
      stagePlain = 'merged'
    } else if (isReady) {
      stageCell = `${GLYPHS.status.converged} ready`
      stagePlain = 'ready'
    } else if (isQueued) {
      stageCell = `${GLYPHS.status.waiting} queued`
      stagePlain = 'queued'
    } else if (isBlocked) {
      stageCell = `${GLYPHS.status.blocked} blocked`
      stagePlain = 'blocked'
    } else if (['challenge', 'review', 'integration'].includes(normalizedStage)) {
      const round = stageRounds(normalizedStage)
      const ceil = stageCap(normalizedStage)
      const label = normalizedStage === 'integration' ? 'integ' : normalizedStage
      const glyph = GLYPHS.stages[normalizedStage]
      const suffix = ceil !== null ? `${label} ${round}/${ceil}` : label
      stageCell = `${glyph} ${suffix}`
      stagePlain = suffix
    } else {
      const glyph = GLYPHS.stages[normalizedStage] ?? GLYPHS.stages.implement
      stageCell = `${glyph} ${normalizedStage}`
      stagePlain = normalizedStage
    }

    // Next action cell
    let nextAction
    if (isMerged) nextAction = 'done'
    else if (isReady) nextAction = 'merge'
    else if (hasQuestion) nextAction = 'answer question'
    else if (isBlocked) nextAction = 'resolve blocker'
    else if (tripped.some(t => t.rule === 'past-deadline')) nextAction = 'escalate deadline'
    else if (capBlockingStage !== null) nextAction = 'escalate cap'
    else if (tripped.some(t => t.rule === 'stalled')) nextAction = 'nudge or relaunch'
    else if (isQueued) nextAction = 'dispatch'
    else if (normalizedStage === 'integration') {
      if (ci.key === 'fail') nextAction = 'fix CI'
      else if (ci.key === 'pending') nextAction = 'CI checks'
      else if (review.key === 'threads') nextAction = 'reply threads'
      else nextAction = 'Codex verdict'
    } else if (normalizedStage === 'implement') {
      const hasVerify = transitions.some(t => t.stage === 'verify')
      nextAction = hasVerify ? 'finish edits' : 'first verify'
    } else if (normalizedStage === 'verify') nextAction = 'gate result'
    else if (normalizedStage === 'challenge') nextAction = 'challenge round'
    else if (normalizedStage === 'review') nextAction = 'review round'
    else if (normalizedStage === 'security') nextAction = 'open draft PR'
    else if (normalizedStage === 'ci') nextAction = 'CI checks'
    else nextAction = 'continue'

    // Needs-you items (PRs to merge, questions, blockers — each with full URL on the same line)
    const targetUrl = prUrl ?? issueUrl
    const targetRef = prNumber ? `#${prNumber}` : `#${lane.issue}`
    if (isReady && prUrl) {
      const behindSuffix = watchBehind !== null && watchBehind !== undefined
        ? ` (${watchBehind.behindBy} behind ${defaultBase})`
        : ''
      needsYou.push({
        kind: 'merge',
        text: `merge #${prNumber} ${prUrl}${behindSuffix}`,
        url: prUrl,
      })
    }
    if (hasQuestion && targetUrl) {
      const q = tripped.find(t => t.rule === 'question')
      needsYou.push({
        kind: 'question',
        text: `question ${targetRef} ${targetUrl} (${q.detail})`,
        url: targetUrl,
      })
    }
    for (const blockerRule of ['blocked', 'past-deadline', 'cap-open-p0-p1']) {
      const hit = tripped.find(t => t.rule === blockerRule)
      if (hit && targetUrl) {
        needsYou.push({
          kind: 'blocker',
          text: `${blockerRule} ${targetRef} ${targetUrl} (${hit.detail})`,
          url: targetUrl,
        })
      }
    }

    lanes.push({
      lane: lane.lane,
      run_id: runId,
      issue: { number: lane.issue, title: issueTitle, short_title: shortTitle, url: issueUrl },
      pr: prNumber ? { number: prNumber, url: prUrl } : null,
      model,
      rigor,
      stage: { key: normalizedStage, cell: stageCell, plain: stagePlain },
      track,
      ci,
      review,
      findings: { ...findings, cell: formatFindingsCell(findings), plain: formatFindingsPlain(findings) },
      in_stage: inStageStr,
      quiet: quietStr,
      next: nextAction,
      attention_rules: tripped.map(t => t.rule),
    })
  }

  // Build deduplicated Links list for every PR and issue named anywhere on the board.
  const links = []
  const seenUrls = new Set()
  const addLink = (ref, url) => {
    if (!url || seenUrls.has(url)) return
    seenUrls.add(url)
    links.push({ ref, url })
  }
  for (const lane of lanes) {
    addLink(`#${lane.issue.number}`, lane.issue.url)
    if (lane.pr) addLink(`#${lane.pr.number}`, lane.pr.url)
  }

  const deliverableIssues = plan.issues.filter(entry => !['excluded', 'invalid', 'duplicate', 'obsolete'].includes(entry.verdict))
  const totalIssues = deliverableIssues.length > 0 ? deliverableIssues.length : lanes.length
  const mergedCount = mergedIssueKeys.size
  const parallelCap = plan.dispatcher?.parallel_cap ?? plan.policy?.breadth?.max_parallel_agents ?? lanes.length
  const maxInFlight = plan.policy?.breadth?.max_in_flight ?? plan.policy?.breadth?.max_parallel_agents ?? parallelCap
  const slateStartIso = planDoc.revisions[0]?.at ?? null
  const slateStartMs = slateStartIso ? Date.parse(slateStartIso) : NaN
  const elapsedStr = Number.isFinite(slateStartMs) ? formatDuration(Math.max(0, nowMs - slateStartMs)) : '0m'
  const watcherHealth = computeWatcherHealth(watch, nowMs, defaults.cadence_min)

  return {
    slate_id: slateId,
    evaluated_at: new Date(nowMs).toISOString().replace('.000Z', 'Z'),
    defaults,
    bar: {
      slate_id: slateId,
      progress_bar: formatProgressBar(mergedCount, totalIssues),
      merged: mergedCount,
      total: totalIssues,
      lanes_active: activeWorkingLanes,
      lanes_cap: parallelCap,
      in_flight: inFlightLanes,
      in_flight_cap: maxInFlight,
      elapsed: elapsedStr,
      codex_cycles: totalCodexCycles,
      watcher: watcherHealth,
    },
    lanes,
    attention_cards: attentionCards,
    links,
    needs_you: needsYou,
  }
}

function renderBox(headerLeft, headerRight, bodyLines) {
  const left = stripEmoji(headerLeft)
  const right = stripEmoji(headerRight)
  const cleanBody = bodyLines.map(line => stripEmoji(line))
  const headerMin = left.length + right.length + 7
  const bodyMax = cleanBody.reduce((max, line) => Math.max(max, line.length + 2), 0)
  const innerWidth = Math.max(CARD_MIN_INNER_WIDTH, headerMin, bodyMax)
  const fillLen = Math.max(1, innerWidth - left.length - right.length - 6)
  const top = `╭─ ${left} ${'─'.repeat(fillLen)} ${right} ─╮`
  const middle = cleanBody.map(line => `│ ${line.padEnd(innerWidth - 2, ' ')} │`)
  const bottom = `╰${'─'.repeat(innerWidth)}╯`
  return [top, ...middle, bottom].join('\n')
}

function renderSlateBar(bar) {
  return stripEmoji(
    `${bar.slate_id} ${bar.progress_bar} ${bar.merged}/${bar.total} merged · ` +
    `lanes ${bar.lanes_active}/${bar.lanes_cap} · ` +
    `in-flight ${bar.in_flight}/${bar.in_flight_cap} · ` +
    `${bar.elapsed} · Codex ${bar.codex_cycles} · watcher ${bar.watcher}`,
  )
}

function renderLaneTable(lanes) {
  const header = `| ${LANE_TABLE_COLUMNS.join(' | ')} |`
  const divider = `| ${LANE_TABLE_COLUMNS.map(() => '---').join(' | ')} |`
  const rows = lanes.map(lane => {
    const cells = [
      `#${lane.issue.number} ${lane.issue.short_title}`,
      lane.model,
      lane.stage.cell,
      lane.track,
      lane.pr ? `#${lane.pr.number}` : 'none',
      lane.ci.cell,
      lane.review.cell,
      lane.findings.cell,
      lane.in_stage,
      lane.quiet,
      lane.next,
    ].map(escapeTableCell)
    return `| ${cells.join(' | ')} |`
  })
  return [header, divider, ...rows].join('\n')
}

function renderLaneCards(lanes) {
  return lanes.map(lane => {
    const prPart = lane.pr ? `#${lane.pr.number}` : 'none'
    const headerLeft = `#${lane.issue.number} ${lane.issue.short_title}`
    const headerRight = `${lane.model} · ${lane.rigor}`
    const body = [
      `stage: ${lane.stage.plain} · track: ${lane.track} · pr: ${prPart}`,
      `ci: ${lane.ci.plain} · review: ${lane.review.plain} · findings: ${lane.findings.plain}`,
      `in stage: ${lane.in_stage} · quiet: ${lane.quiet} · next: ${lane.next}`,
    ]
    return renderBox(headerLeft, headerRight, body)
  }).join('\n\n')
}

function renderAttentionCards(cards) {
  return cards.map(card => renderBox(
    `${card.rule}: #${card.issueNumber} ${card.shortTitle}`,
    `${card.model} · ${card.rigor}`,
    [card.detail, `next: ${card.next}`],
  )).join('\n\n')
}

function renderLinks(links) {
  if (links.length === 0) return 'Links\n  none'
  return ['Links', ...links.map(item => `  ${item.ref} ${item.url}`)].join('\n')
}

function renderNeedsYou(items) {
  if (items.length === 0) return 'Needs you: none'
  if (items.length === 1) return `Needs you: ${stripEmoji(items[0].text)}`
  return ['Needs you:', ...items.map(item => `  - ${stripEmoji(item.text)}`)].join('\n')
}

export function renderStatusBoard(projection, styleOverride = undefined) {
  const style = styleOverride ?? projection.defaults?.style ?? SESSION_DEFAULTS.style
  if (!STYLES.includes(style)) {
    throw new Error(`unsupported status board style: ${JSON.stringify(style)}`)
  }
  const parts = []
  // 1. Slate bar
  parts.push(renderSlateBar(projection.bar))
  // 2. Lane table (or per-lane cards in cards-only style)
  if (style === 'cards-only') {
    if (projection.lanes.length > 0) parts.push(renderLaneCards(projection.lanes))
  } else {
    parts.push(renderLaneTable(projection.lanes))
  }
  // 3. Attention cards (combined and cards-only; none if no rule trips; omitted in table-only)
  if (style !== 'table-only' && projection.attention_cards.length > 0) {
    parts.push(renderAttentionCards(projection.attention_cards))
  }
  // 4. Links
  parts.push(renderLinks(projection.links))
  // 5. Needs you (always last)
  parts.push(renderNeedsYou(projection.needs_you))
  return `${parts.join('\n\n')}\n`
}

function main() {
  const args = parseFlags(
    process.argv.slice(2),
    new Set(['slate', 'repo-root', 'style', 'now', 'policy', 'cadence-min', 'stall-threshold-min']),
    new Set(['json']),
  )
  const projection = projectStatusBoard({
    slate: args.slate,
    repoRoot: args['repo-root'] ?? process.cwd(),
    now: args.now ?? null,
    policyPath: args.policy ?? null,
    style: args.style,
    cadenceMin: args['cadence-min'],
    stallThresholdMin: args['stall-threshold-min'],
  })
  if (args.json) {
    process.stdout.write(`${JSON.stringify(projection, null, 2)}\n`)
  } else {
    process.stdout.write(renderStatusBoard(projection))
  }
}

const isEntrypoint = process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url))
if (isEntrypoint) {
  try {
    main()
  } catch (error) {
    console.error(`status-board: ${error.message}`)
    process.exitCode = 1
  }
}
