#!/usr/bin/env node
// Read-only slate reconstruction. Output argv as JSON data, never shell text.
import { execFileSync } from 'node:child_process'
import { existsSync, lstatSync, readFileSync, readdirSync, realpathSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createHash } from 'node:crypto'
import {
  issueKey, itemKey, itemRepository, originRepository, parseFlags, readJson, repository, requireId, stateRoot, validateFile,
} from '../../dev-flow-support/assets/run-record.mjs'
import { authorizedCeiling, integrationCycleAccounting } from '../../dev-flow-support/assets/lib/cap-authorizations.mjs'
import { directiveSummary, exhaustedRounds } from '../../dev-flow-support/assets/lib/directives.mjs'
import { carriedIndex, configuredSlots, openFindings, receiptedRounds, recordedPromotion } from '../../dev-flow-support/assets/lib/open-findings.mjs'
import { dispatchEvidence, effectiveFence, readySet } from '../../dev-flow-support/assets/plan-revise.mjs'
import { isValidMonitorBudgetState } from './lib/preflight-capability.mjs'

const assets = dirname(fileURLToPath(import.meta.url))
const optionalJson = file => existsSync(file) ? readJson(file, file) : null
const entries = dir => existsSync(dir) ? readdirSync(dir).sort() : []
const digest = branch => createHash('sha256').update(branch).digest('hex')

// ---------------------------------------------------------------------------
// Operational checkpoint (harmon-devkit#1893). A compact projection derived
// only from validated durable records. It never grants authority: every
// `next` is a provisional pointer that the orchestrator re-verifies against
// live gates, and history is summarised by counts plus links, never embedded.
// ---------------------------------------------------------------------------
const AUTHORITY = 'none: projection of durable records; re-verify live gates and the linked evidence before acting'
const MISSING = {
  pending_owner_actions: 'no durable source until #1891 records pending owner actions and waits',
  ownership_epoch: 'no durable source until #1890 records an ownership epoch',
  next_action_vocabulary: 'no durable source until #1892 defines the outcome and next-action vocabulary; `next.action` is provisional',
}
const missing = (source, reason) => ({ status: 'missing', source, reason })
const pathOf = entry => typeof entry === 'string' ? entry : entry?.path
const fenceItem = entry => ({ path: pathOf(entry), note: (typeof entry === 'object' && entry?.note) || '' })
const fenceItems = entries => entries.map(fenceItem).sort((a, b) => a.path.localeCompare(b.path) || a.note.localeCompare(b.note))
// The brief appends dispatch-time section notes to a planned note (`<plan note> — <extra>`),
// so a briefed note agrees with the plan when it equals it or extends it that way.
const noteAgrees = (planned, briefed) => planned === '' || briefed === planned || briefed.startsWith(`${planned} — `)
const fenceAgrees = (planned, briefed) => planned.length === briefed.length &&
  planned.every((item, index) => item.path === briefed[index].path && noteAgrees(item.note, briefed[index].note))
// Mirror lane-brief-values.mjs, which defaults breadth.max_in_flight to max_parallel_agents.
const normalizeBreadth = breadth => breadth && typeof breadth === 'object' && !Array.isArray(breadth)
  ? { ...breadth, max_in_flight: breadth.max_in_flight ?? breadth.max_parallel_agents } : breadth
// The lane status vocabulary collapses all pre-confidence run stages to
// `implement` or `verify`.
const PRE_CONFIDENCE_STAGES = new Set(['kickoff', 'claim', 'explore', 'plan', 'implement', 'verify'])
// Whether a saved status stage can describe the run's stage. A handoff status leads the run record:
// the lane reports integration before the owner records the transition out of security.
const stageAgrees = (runStage, status) => runStage === status.stage ||
  (PRE_CONFIDENCE_STAGES.has(runStage) && ['implement', 'verify'].includes(status.stage)) ||
  (status.state === 'handoff' && status.stage === 'integration' && runStage === 'security')
// The six delivery stages, each once and in order, as the board's Track draws them (harmon-devkit#2527): done, current (an
// ended run has none), pending, or skipped where a stage can open no more (a later one was entered, a cap of 0, a directive).
const DELIVERY_STAGES = ['implement', 'verify', 'challenge', 'review', 'security', 'integration']
function stageList(run, caps) {
  const slot = stage => ['kickoff', 'claim', 'explore', 'plan'].includes(stage) ? 'implement' : stage
  const last = run.stage_transitions.at(-1)
  const at = DELIVERY_STAGES.indexOf(slot(last?.stage))
  if (at === -1) throw new Error(`the run is in no delivery stage: ${JSON.stringify(last?.stage)}`)
  const entered = new Set(run.stage_transitions.map(entry => entry.stage))
  const ended = directivesView(run).ended_stages ?? {}
  // The steps before the implementation record their exits, the kickoff at once: they do not end the stage they stand for.
  const open = typeof last.exit !== 'string' || (run.outcome === null && slot(last.stage) !== last.stage)
  return { list: DELIVERY_STAGES.map((stage, index) => ({ stage, state: index === at && open ? 'current'
    : index <= at ? entered.has(stage) ? 'done' : index === 0 ? 'pending' : 'skipped'
      : Object.hasOwn(ended, stage) ? entered.has(stage) ? 'done' : 'skipped'
        : ['challenge', 'review'].includes(stage) && caps?.[stage] === 0 ? 'skipped' : 'pending' })) }
}
// Whether two bindings name one pull request. A binding without an address is compared by its number.
const sameBinding = (a, b) => a.number === b.number && (!a.url || !b.url || a.url.toLowerCase().replace(/\/$/, '') === b.url.toLowerCase().replace(/\/$/, ''))
// The pull requests a lane's records bind: one, or the run's and the plan's where they differ. Then neither decides anything.
const bindings = (run, planned) => run && planned && !sameBinding(run, planned) ? [run, planned] : [run ?? planned].filter(Boolean)
const DIFFER = 'the plan and the run bind different pull requests'
const NO_ADDRESS = "its address is no pull request address of its number in the lane's repository"
// The one test of a binding: a whole pull request address, on the host and in the repository of the lane's issue, for the number it names.
const usable = (pr, issue) => {
  const match = /^(https?:\/\/[^/\s]+)\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/pull\/([1-9][0-9]*)\/?$/.exec(pr?.url ?? '')
  const same = (expected, found) => !expected || expected.toLowerCase() === found.toLowerCase()
  return match && Number(match[3]) === pr.number && same(/^https?:\/\/[^/\s]+/.exec(issue?.url ?? '')?.[0], match[1]) && same(issue?.repo, match[2]) ? { repo: match[2] } : null
}
const pinsDigest = pins => createHash('sha256').update(JSON.stringify(pins)).digest('hex')
// Key order is not meaning: compare through a sorted-key serialization so a reordered object is not a scope change.
const canonical = value => Array.isArray(value) ? value.map(canonical)
  : value && typeof value === 'object' ? Object.fromEntries(Object.keys(value).sort().map(key => [key, canonical(value[key])])) : value
const sameJson = (a, b) => JSON.stringify(canonical(a)) === JSON.stringify(canonical(b))
const count = (dir, pattern = /./) => entries(dir).filter(name => pattern.test(name)).length

function adjudicatedRounds(runDir, stage) {
  const rounds = entries(join(runDir, 'adjudications'))
    .map(name => name.match(new RegExp(`^${stage}-r([0-9]+)\\.json$`))).filter(Boolean).map(match => Number(match[1]))
  return rounds.length === 0 ? 0 : Math.max(...rounds)
}

function stageBudget(run, runDir, stage, cap) {
  const adjudicated = adjudicatedRounds(runDir, stage)
  const source = `caps.${stage} (policy), run.json cap_authorizations and slot_failures, runs/<run>/adjudications/${stage}-r<n>.json`
  if (!Number.isInteger(cap)) return missing(source, 'no resolved cap')
  if (cap === 0) return { status: 'disabled', cap, source }
  const ceiling = authorizedCeiling(run, stage, cap)
  // Rounds are numbered over the whole run, so one that ended because its finders failed used its number up as well.
  let failed = []
  try { failed = exhaustedRounds(run, stage, [], configuredSlots(optionalJson(join(runDir, 'policy.json')), run, stage) ?? []) } catch { /* the findings fact names the unreadable policy */ }
  const used = Math.max(adjudicated, ...failed)
  const remaining = Math.max(0, ceiling - used)
  return { cap, authorized_ceiling: ceiling, adjudicated_rounds: adjudicated, used_rounds: used, remaining, exhausted: remaining === 0, source }
}

// Human workflow directives (harmon-devkit#1008), replayed by the shared
// reader. A resumed session reads this before choosing a transition: an
// ended stage stays ended and a pending destination stays binding however the
// conversation that recorded them was compacted. Compact by design: sequence
// numbers and counts, never the instructions themselves.
const DIRECTIVES_SOURCE = 'run.json directives[] (run-record.mjs directive-state)'
function directivesView(run) {
  let summary
  try { summary = directiveSummary(run) } catch (error) { return missing(DIRECTIVES_SOURCE, error.message) }
  return {
    count: summary.directives, latest: summary.latest?.seq ?? null, cancelled: summary.cancelled?.seq ?? null,
    pending_destination: summary.pending_destination ? { stage: summary.pending_destination.stage, directive: summary.pending_destination.directive.seq } : null,
    ended_stages: Object.fromEntries(Object.entries(summary.ended_stages).map(([stage, directive]) => [stage, directive.seq])),
    epochs: summary.epochs, carried_findings: summary.carried_findings.length, source: DIRECTIVES_SOURCE,
  }
}

const AGENT_RUNS_SOURCE = 'runs/<run>/monitor.json agent_run_budget'
function agentRunBudget(budget) {
  if (budget === undefined || budget === null) return missing(AGENT_RUNS_SOURCE, 'no agent-run reservation recorded')
  // A partial or malformed budget fails closed: never a number that could hide an exhausted condition.
  if (typeof budget !== 'object' || !Number.isSafeInteger(budget.max_agent_runs) || budget.max_agent_runs < 0 ||
      !Array.isArray(budget.reservations) ||
      !budget.reservations.every(entry => entry && typeof entry === 'object' && typeof entry.event === 'string' && entry.event.length > 0 &&
        Number.isSafeInteger(entry.ordinal) && entry.ordinal > 0)) {
    return missing(AGENT_RUNS_SOURCE, 'malformed agent_run_budget: needs an integer max_agent_runs and an array of reservations, each an object with a non-empty string event and a positive safe-integer ordinal')
  }
  const reserved = budget.reservations.length
  return { max: budget.max_agent_runs, reserved, remaining: Math.max(0, budget.max_agent_runs - reserved), source: AGENT_RUNS_SOURCE }
}

// Operator pins are hoisted to the slate checkpoint; a lane carries a count and digest,
// and the pins themselves only when they differ from the slate's.
function lanePins(lane, slate) {
  const pins = Array.isArray(lane) ? lane : []
  const slatePins = Array.isArray(slate) ? slate : []
  const digest = pinsDigest(pins)
  const same = digest === pinsDigest(slatePins)
  return same ? { count: pins.length, digest, same_as_slate: true } : { count: pins.length, digest, same_as_slate: false, values: pins }
}

// Facts for the status board and its attention rules (harmon-devkit#2525). A
// fact is a value naming its one source, or { status: 'missing', source, reason };
// a result for an older head than the newest known one is { status: 'stale' } with
// both heads and no value. Nothing is defaulted, and a source that cannot be read
// takes no other fact with it. This view is offline: a head here is the newest one
// the RECORDS know, never a live read of the pull request.
const SEVERITIES = ['P0', 'P1', 'P2', 'P3']
const SHA = /^[0-9a-f]{40}$/
const PASS_SOURCE = 'runs/<run>/passes/integration-r<n>-integrator.json (latest receipted)'
const WATCH_SOURCE = 'slates/<slate>/lane-watch.state rows keyed owner/repo#number (lane-watch.sh)'
const CYCLES_SOURCE = 'integrate-codex/<owner>/<repo>/<pr>.spend.json (check-codex-cloud-review.sh)'
const CHECKER_DIRS = ['integrate-codex', 'integrate-codex-cloud'] // the checker's two names for its own state and ledger

function fact(source, read) {
  try { return { source, ...read() } } catch (error) { return missing(source, error.message) }
}
const once = read => { let value; let done = false; return () => { if (!done) { value = read(); done = true } return value } }
// Writers keep different precisions, so an order is proved by whole seconds only; an unreadable time proves none.
const isLater = (at, than) => Math.floor(Date.parse(at) / 1000) > Math.floor(Date.parse(than) / 1000)
const lanePolicy = (plan, lane, retained) =>
  plan.lane_profiles?.find(entry => entry.lane === lane.lane)?.policy ?? retained?.policy ?? plan.policy

// Whether a run directory is this slate's run of this lane. Asked before any fact is built from it; throws when its records cannot say.
function ownsRun(slate, lane, runDir) {
  const owner = readFileSync(join(runDir, 'owner-slate'), 'utf8').trim()
  if (owner === '') throw new Error('the owner file names no slate')
  if (owner !== slate) return false
  const binding = readJson(join(runDir, 'branch.json'), 'branch binding')
  if (binding.version !== 1 || binding.run_id !== lane.run_id || binding.branch !== lane.branch) throw new Error('branch binding differs from plan')
  if (readJson(join(runDir, 'run.json'), 'run record').run_id !== lane.run_id) throw new Error('run id differs from plan')
  return true
}

// A run's records as the writers leave them. Passes are named by their receipts, so a file without one is never read.
const PASS_ROLES = { challenge: 'challenger', review: 'reviewer', integration: 'integrator' }
function runEvidence(runDir) {
  const run = readJson(join(runDir, 'run.json'), 'run record')
  const receipted = receiptedRounds(run)
  const cache = new Map()
  const bindings = run.pr_bindings ?? []
  const replaced = bindings.some(entry => entry.url !== bindings.at(-1).url)
  const passOf = file => {
    if (!cache.has(file)) {
      const envelope = readJson(join(runDir, 'passes', `${file}.json`), `receipted pass ${file}`)
      const { stage, round } = receipted.find(entry => entry.file === file)
      const { stage: named = 'integration', round: number, integration_round: integrationRound = number } = envelope?.payload ?? {}
      if (envelope?.run?.run_id !== run.run_id || envelope.status !== 'completed' || envelope.role !== PASS_ROLES[stage] || named !== stage || integrationRound !== round) {
        throw new Error(`receipted pass ${file} is not a completed ${stage} round ${round} of this run`)
      }
      // A pass speaks for the pull request it was made for; it does not name one, so its time decides once the run was bound to another.
      if (stage === 'integration' && replaced && !isLater(envelope.produced_at, bindings.at(-1).bound_at)) {
        throw new Error(`receipted pass ${file} was made before the run was bound to pull request #${bindings.at(-1).number}`)
      }
      cache.set(file, envelope)
    }
    return cache.get(file)
  }
  const adjudications = once(() => entries(join(runDir, 'adjudications')).filter(name => name.endsWith('.json')).map(name => {
    const doc = readJson(join(runDir, 'adjudications', name), `adjudication ${name}`)
    if (doc?.run_id !== run.run_id || !Array.isArray(doc.adjudications) || !Number.isSafeInteger(doc.round)) throw new Error(`adjudication ${name} is not a round of this run`)
    return doc
  }))
  // Latest first, by round number and never by file name: round 10 follows round 9.
  const integrations = receipted.filter(entry => entry.stage === 'integration').sort((a, b) => b.round - a.round)
  return { run, receipted, passOf, adjudications, integrations, replaced }
}

function latestIntegration(evidence) {
  const [latest] = evidence().integrations
  if (!latest) throw new Error('no integrator pass is receipted')
  return evidence().passOf(latest.file)
}

// The clone that holds a lane's branch and checker state: the conductor's, or
// the one provisioning recorded for a foreign lane. Clones are never searched for.
function laneClone(plan, lane, runDir, repoRoot) {
  const target = itemRepository(plan, lane)
  if (target === undefined || target === (plan.repo === undefined ? undefined : repository(plan.repo))) return repoRoot
  const binding = readJson(join(runDir, 'branch.json'), 'branch binding')
  if (binding.repo !== target || typeof binding.repo_root !== 'string') throw new Error(`the run records no clone of ${target}`)
  if (originRepository(binding.repo_root) !== target) throw new Error(`the recorded clone is not ${target}`)
  return binding.repo_root
}

const prKey = pr => {
  const match = /^https?:\/\/[^/]+\/([^/]+\/[^/]+)\/pull\/([1-9][0-9]*)\/?$/.exec(pr?.url ?? '')
  if (!match) throw new Error('no pull request is bound')
  return { repo: match[1], number: match[2], key: `${match[1]}#${match[2]}`.toLowerCase() }
}

const watcherLines = file => existsSync(file) ? readFileSync(file, 'utf8').split('\n') : null
// Rows bound to a pull request, and the PR row of a lane, which names its pull request itself. Any other row keyed by
// lane or agent name can belong to an earlier attempt.
function watcherRows(lines) {
  return lines && new Map(lines.map(line => line.split('\t'))
    .filter(([kind, key]) => key && ['WATCHING', 'TERMINAL', 'CI', 'PR', 'BEHIND-POLL'].includes(kind)).map(([kind, key, value]) => [`${kind} ${key.toLowerCase()}`, value ?? '']))
}

// The watcher's own state, by the reader contract in lane-watch.sh. A line without its line end was cut: not read.
const HEALTH_SOURCE = 'slates/<slate>/lane-watch.state HEARTBEAT and CADENCE rows (lane-watch.sh)'
const PANE_SOURCE = 'slates/<slate>/lane-watch.state ATTEMPT, PROGRESS, PROMPT, USAGE and AGENT rows (lane-watch.sh)'
function supervision(lines) {
  if (lines === null) throw new Error('this slate has no watcher state')
  return new Map(lines.slice(0, -1).map(line => line.split('\t')).map(([kind, key, ...fields]) => [`${kind} ${key}`, fields]))
}
const isoSeconds = seconds => new Date(seconds * 1000).toISOString().replace('.000Z', 'Z')
const digits = (value, what) => { if (!/^[0-9]+$/.test(value ?? '')) throw new Error(`the watcher states no ${what}`); return Number(value) }

function watcherHealth(rows, nowMs) {
  const beat = digits(rows().get('HEARTBEAT run')?.[0], 'heartbeat')
  const age = Math.floor(nowMs / 1000) - beat
  // The watcher's clock is ahead, or this view is of an earlier instant: neither says that it is running.
  if (age < 0) throw new Error(`the last heartbeat is ${-age}s later than this view`)
  const seen = { heartbeat_at: isoSeconds(beat), age_seconds: age }
  const interval = rows().get('CADENCE run')?.[0]
  if (!/^[0-9]+$/.test(interval ?? '')) return { state: 'unknown', ...seen, reason: 'the watcher has ended, or is of a version that does not say that it runs' }
  const limit = 2 * Math.max(1, interval) // 0 is a heartbeat with every poll
  return { state: age < limit * 60 ? 'healthy' : 'stale', ...seen, interval_minutes: Number(interval), stale_after_minutes: limit }
}

// The orchestrator records a launch before the first poll. A previous watch cannot identify a new pane.
function launchSurface(root, expected, report) {
  const file = join(root, 'slates', expected.slate, 'orchestrator', expected.run_id, expected.nonce, 'surface.json')
  try {
    if (!lstatSync(file).isFile() || realpathSync(file) !== file) return { reason: 'linked or non-file surface' }
    const record = readJson(file, file)
    if (Object.entries(expected).some(([key, value]) => key === 'repo' ? record.repo.toLowerCase() !== value.toLowerCase() : record[key] !== value)) return { reason: 'surface belongs to another attempt' }
    const { agent, pane, workspace, tab } = record
    if (![agent, pane, workspace, tab].every(value => typeof value === 'string') ||
        !/^[a-z][a-z0-9_-]{0,31}$/.test(agent) || !/^w[A-Za-z0-9]+$/.test(workspace) ||
        !/^w[A-Za-z0-9]+:p[A-Za-z0-9]+$/.test(pane) || !/^w[A-Za-z0-9]+:t[A-Za-z0-9]+$/.test(tab) ||
        ![pane, tab].every(id => id.startsWith(workspace + ':'))) return { reason: 'invalid Herdr surface' }
    if (!report.startsWith('/') || /[:\x00-\x1f]/.test(report)) return { reason: 'unusable report path' }
    return { agent, pane }
  } catch (error) {
    return error.code === 'ENOENT' ? { reason: 'no recorded surface', absent: true } : { reason: 'unreadable surface' }
  }
}

// What the watcher saw in the pane of this attempt. The row that names the attempt ties the agent to the lane; a
// pane that last changed before the run started was read for an earlier run under the same names.
function paneState({ rows, health, identity, nonce, startedAt, surface }) {
  if (health.state !== 'healthy') throw new Error(`the watcher is not known to run: ${health.reason ?? health.state}`)
  const normalize = key => key?.replace(/^[^:]+/, repo => repo.toLowerCase())
  const agents = [...rows()].filter(([key, [value, owner]]) => key.startsWith('ATTEMPT ') && value === nonce && normalize(owner) === normalize(identity))
  if (agents.length !== 1) throw new Error(`the watcher observes ${agents.length} panes for this attempt`)
  const [[name, [, , threshold, pane]]] = agents
  const agent = name.slice('ATTEMPT '.length)
  if ((surface.agent && surface.agent !== agent) || (pane !== undefined && pane !== surface.pane)) {
    throw new Error('watcher does not match the recorded surface')
  }
  if (rows().get(`AGENT ${agent}`)?.[0] === 'absent') throw new Error(`agent ${agent} is gone`)
  const [fingerprint, changed, flag] = rows().get(`PROGRESS ${agent}:${nonce}`) ?? []
  if (!/^[0-9]+:[0-9]+$/.test(fingerprint ?? '')) throw new Error(`the watcher has read no pane of agent ${agent}`)
  const since = digits(changed, 'time of the last pane change')
  const started = Math.floor(Date.parse(startedAt) / 1000)
  if (!(since >= started)) throw new Error(`the last pane change of agent ${agent} is from before this run started`)
  const asked = rows().get(`PROMPT ${agent}:${nonce}`)?.[0]
  return { agent, nonce, changed_at: isoSeconds(since),
    stalled: flag === '1' ? fact(PANE_SOURCE, () => ({ threshold_minutes: digits(threshold, 'threshold for the stall it flagged') })) : null,
    prompt_since: /^[0-9]+$/.test(asked ?? '') && Number(asked) >= started ? isoSeconds(Number(asked)) : null,
    usage_paused: rows().get(`USAGE ${agent}`)?.[0] === '1' }
}

function prState(rows, pr) {
  const { key } = prKey(pr)
  if (rows() === null) throw new Error('this slate has no watcher state')
  const terminal = rows().get(`TERMINAL ${key}`)
  const ended = /^(MERGED|CLOSED):([0-9a-f]{40})$/i.exec(terminal ?? '')
  if (ended) return { state: ended[1].toLowerCase(), head: ended[2].toLowerCase() }
  // An older WATCHING row survives the end of a pull request, so it says nothing beside a terminal row that cannot be read.
  if (terminal !== undefined) throw new Error(`the watcher's last row for ${key} names no state: ${JSON.stringify(terminal)}`)
  const open = /^([0-9a-f]{40}):(true|false)$/i.exec(rows().get(`WATCHING ${key}`) ?? '')
  // The row itself has no time; the watcher's last complete read is at least as late as its last look at the base.
  const read = Number(rows().get(`BEHIND-POLL ${key}`)) || null
  if (open) return { state: 'open', head: open[1].toLowerCase(), draft: open[2] === 'true', read_at: read && isoSeconds(read) }
  throw new Error(`the watcher has not observed ${key}`)
}
const afterEnd = state => state.state === 'merged' ? { action: 'record-merge', detail: 'the pull request was seen merged; record it in the plan' }
  : state.state === 'closed' ? { action: 'maintainer-decision', detail: 'the pull request was seen closed without a merge' } : null

// The head a pass ended on. Its final read can name a newer one than the head its results are for.
const finalHead = pass => pass.payload?.collection?.snapshot?.head ?? pass.head

function newestKnownHead({ evidence, clone, branch, label, rows, pr, checkerStates }) {
  const known = new Map()
  const unread = []
  // One source that cannot be read leaves the others standing, and the fact says which it was.
  const add = (source, read) => {
    try {
      for (const head of [read()].flat()) if (SHA.test(head ?? '')) known.set(head, [...new Set([...(known.get(head) ?? []), source])])
    } catch (error) { unread.push(`${source}: ${error.message}`) }
  }
  const git = (...argv) => execFileSync('git', ['--no-replace-objects', '-C', clone(), ...argv],
    { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], env: { ...process.env, GIT_GRAFT_FILE: '/dev/null' } }).trim()
  clone()
  // Once the branch is gone the pattern matches `<branch>/anything`, so the name decides.
  add('local branch', () => git('for-each-ref', '--format=%(refname) %(objectname)', `refs/heads/${branch}`).split('\n').map(line => line.split(' ')).find(([name]) => name === `refs/heads/${branch}`)?.[1])
  add('promotion', () => recordedPromotion(evidence().run)?.head)
  add('latest receipted integrator pass', () => evidence().integrations.length > 0 ? finalHead(latestIntegration(evidence)) : null)
  if (pr) {
    const bound = prKey(pr)
    add('watcher', () => ['TERMINAL', 'WATCHING', 'CI'].map(kind => /[0-9a-f]{40}/.exec(rows()?.get(`${kind} ${bound.key}`)?.slice(0, 48) ?? '')?.[0])
      // Written before any other read of the pull request, so it can name a head that no later read confirmed.
      .concat(new RegExp(`^#${bound.number} .* head=([0-9a-f]{40})$`).exec(rows()?.get(`PR ${label.toLowerCase()}`) ?? '')?.[1]))
    add('checker state', () => checkerStates(bound).filter(state => state?.run_id === evidence().run.run_id).flatMap(state => [state.head, state.carry?.attests_head]))
  }
  if (known.size === 0) throw new Error(['no record names a head', ...unread].join('; '))
  const heads = [...known.keys()]
  const descends = (head, from) => { try { git('merge-base', '--is-ancestor', from, head); return true } catch { return false } }
  const newest = heads.filter(head => heads.every(other => other === head || descends(head, other)))
  if (newest.length !== 1) throw new Error(`the known heads disagree and none is proved to descend from the rest: ${heads.map(head => `${head} (${known.get(head).join(', ')})`).join('; ')}`)
  return { head: newest[0], named_by: known.get(newest[0]), ...(unread.length > 0 ? { unread } : {}) }
}

// A pass result as of the newest known head, or stale with both heads.
function atNewestHead(heads, pass, value) {
  const newer = [heads.head, finalHead(pass)].find(head => head !== undefined && head !== pass.head)
  if (newer) return { status: 'stale', head: pass.head, newest_known_head: newer }
  if (heads.status === 'missing') throw new Error(`the result for ${pass.head} has no newest known head to compare with: ${heads.reason}`)
  return { ...value(), head: pass.head }
}

function requiredChecks(pass) {
  const required = (pass.payload?.checks ?? []).filter(check => check.required === true)
  if (required.length === 0) throw new Error('the pass lists no required check')
  const buckets = {}
  for (const { bucket } of required) {
    if (!['pass', 'fail', 'pending', 'skipping', 'cancel'].includes(bucket)) throw new Error(`the pass holds an unknown check bucket ${JSON.stringify(bucket)}`)
    buckets[bucket] = (buckets[bucket] ?? 0) + 1
  }
  // The integrator schema admits no clean verdict over a skipped required check, so a skip is not green here either.
  return { state: buckets.fail || buckets.cancel ? 'fail' : buckets.pending ? 'pending' : buckets.skipping ? 'skipped' : 'pass', required: buckets }
}

function reviewVerdict(pass) {
  const { verdict, integration_round: round, codex_cycle: cycle } = pass.payload ?? {}
  if (!['clean', 'findings', 'pending', 'escalate'].includes(verdict)) throw new Error(`the pass holds an unknown verdict ${JSON.stringify(verdict)}`)
  return { verdict, round, carried: Boolean(cycle?.carried) }
}

// The checker's cumulative counters for one run. `reap` deletes the ledger of a
// merged or closed pull request; the last receipted pass then still holds them. A
// ledger that cannot be read is missing: it may hold a cycle no pass reported yet.
function codexCycles({ evidence, common, cap }) {
  const { run, integrations, passOf, replaced } = evidence()
  const spent = () => {
    if (run.pr === null && !run.stage_transitions.some(entry => entry.stage === 'integration')) {
      return { charged: 0, exempt: 0, source: 'run.json: no pull request is bound and integration was never entered, so no cycle was reserved' }
    }
    // Every pull request has a ledger of its own, so the one bound now holds only a part of what this run spent.
    if (replaced) throw new Error('the run was bound to another pull request before, so its cycles are split over two')
    const bound = run.pr === null ? null : prKey(run.pr)
    const ledger = (bound ? CHECKER_DIRS : []).map(name => join(common(), name, bound.repo, `${bound.number}.spend.json`))
      .filter(file => existsSync(file)).map(file => readJson(file, 'spend ledger')[run.run_id]).filter(entry => entry !== undefined)
    if (ledger.length > 1 && !sameJson(ledger[0], ledger[1])) throw new Error('two spend ledgers disagree about this run')
    if (ledger.length > 0) {
      if (![ledger[0]?.charged, ledger[0]?.exempt].every(value => Number.isSafeInteger(value) && value >= 0)) throw new Error('the spend ledger entry of this run is malformed')
      return { charged: ledger[0].charged, exempt: ledger[0].exempt, source: CYCLES_SOURCE }
    }
    let cycle = null
    for (const { file } of integrations) if ((cycle = passOf(file).payload?.codex_cycle ?? null)) break
    // The cap is today's plan, not proof of what was spent under an earlier one.
    if (!cycle && cap === 0) return { charged: 0, exempt: 0, source: 'caps.integration is 0, with no spend ledger entry and no receipted cycle' }
    if (!cycle) throw new Error('no spend ledger entry and no receipted cycle for this run')
    const { charged, exempt } = integrationCycleAccounting(cycle)
    return { charged, exempt, source: `${PASS_SOURCE} payload.codex_cycle; no spend ledger entry` }
  }
  const value = spent()
  if (!Number.isInteger(cap)) return value
  const ceiling = authorizedCeiling(run, 'integration', cap)
  // A stage with a cap of 0 never opens, so it is not at its cap either.
  return { ...value, cap, authorized_ceiling: ceiling, remaining: Math.max(0, ceiling - value.charged), at_cap: ceiling === 0 ? null : value.charged >= ceiling }
}

function findingCounts(evidence, policy, atCap) {
  const { run, passOf, adjudications } = evidence()
  const open = openFindings({ run, policy: policy(), adjudications: adjudications(), passOf })
  const tally = keep => Object.fromEntries(SEVERITIES.map(priority => [priority, open.filter(entry => entry.priority === priority && keep(entry)).length]))
  const gating = [true, false].flatMap(adjudicated => ['challenge', 'review', 'integration'].map(stage => ({ stage, adjudicated, ...tally(entry => entry.adjudicated === adjudicated && entry.stage === stage) })))
    .filter(entry => entry.P0 + entry.P1 > 0).map(({ stage, adjudicated, P0, P1 }) => ({ stage, adjudicated, P0, P1, at_cap: atCap(stage) }))
  return { open: tally(entry => entry.adjudicated), unsettled: tally(entry => entry.adjudicated && entry.part === 'unsettled'),
    awaiting_review: tally(entry => entry.adjudicated && entry.part === 'awaiting_review'),
    // Carried by a directive from a round that could never be adjudicated: the finder's own priority.
    reported_only: tally(entry => !entry.adjudicated), gating }
}

function roundInProgress(evidence, policy) {
  const { run, receipted, passOf, adjudications } = evidence()
  const stage = run.stage_transitions.at(-1)?.stage
  const rounds = receipted.filter(entry => entry.stage === stage)
  const round = Math.max(0, ...rounds.map(entry => entry.round))
  const adjudicated = adjudications().filter(doc => doc.stage === stage).map(doc => doc.round)
  const slots = configuredSlots(policy(), run, stage) ?? []
  if (round === 0 || adjudicated.includes(round) || exhaustedRounds(run, stage, adjudicated, slots).includes(round)) return { stage, round: null }
  const passes = rounds.filter(entry => entry.round === round)
  return { stage, round, receipted: passes.map(entry => entry.slot),
    findings: passes.reduce((total, entry) => total + (passOf(entry.file).payload?.findings ?? []).length, 0) }
}

// Findings of receipted passes that neither an adjudication nor a directive holds, whatever became of their round or stage.
function undecidedFindings({ run, receipted, passOf, adjudications }) {
  const held = new Set([...carriedIndex(run).keys(), ...adjudications().flatMap(doc => doc.adjudications.map(entry => entry.finding_id))])
  return { count: receipted.flatMap(({ file }) => passOf(file).payload?.findings ?? []).filter(finding => !held.has(finding.id)).length }
}

function implementingModel(runDir) {
  const monitor = readJson(join(runDir, 'monitor.json'), 'monitor state')
  if (!isValidMonitorBudgetState(monitor)) throw new Error('malformed agent_run_budget')
  const last = (monitor.agent_run_budget?.reservations ?? []).filter(entry => entry.tuple?.role === 'implementer').sort((a, b) => a.ordinal - b.ordinal).at(-1)
  if (!last) throw new Error('no reservation names an implementer')
  return { harness: last.tuple.harness, model: last.tuple.model, effort: last.tuple.effort, ordinal: last.ordinal }
}

// Whether a promoted pull request went back to a draft. promote.sh takes its time before it runs `gh pr ready`, so only
// a read clearly later says so; an older draft row, or one without a time, is no news.
const wentBack = (watched, promotion) => watched.state === 'open' && watched.draft &&
  Date.parse(watched.read_at) > Date.parse(promotion.promoted_at ?? promotion.at) + 120000

// Every state plan-revise.mjs keeps for a retained lane, and what the lane is while its run goes on. `reactivate` makes it work again.
const RETAINED_SLOT = { idle: 'parked', pending: 'parked', working: 'working' }
// Only a lane that holds a Working slot can stall or pass a deadline. A fix waits only
// while its pull request can still take one: not seen ended, and the workflow not cancelled.
function slotState(run, watched, retainedState = 'working') {
  if (!Object.hasOwn(RETAINED_SLOT, retainedState)) throw new Error(`the plan holds an unknown retained state ${JSON.stringify(retainedState)}`)
  const promotion = recordedPromotion(run)
  const state = retainedState === 'pending' && afterEnd(watched) === null && (directivesView(run).cancelled ?? null) === null ? 'pending-fix'
    : promotion ? wentBack(watched, promotion) ? 'back-in-draft' : 'promoted'
      : run.outcome !== null ? 'ended' : RETAINED_SLOT[retainedState]
  return { state, holds_working_slot: state === 'working' }
}

// What the watcher saw of the one pull request that an entry binds. Differing bindings and one that is not usable have no state.
const watchedState = (rows, bound, issue) => fact(WATCH_SOURCE, () => {
  const [pr, other] = bound()
  if (other || (pr && !usable(pr, issue))) throw new Error(other ? DIFFER : NO_ADDRESS)
  return prState(rows, pr)
})
function laneFacts({ plan, lane, retained, runDir, repoRoot, planPr, rows, issue }) {
  const evidence = once(() => runEvidence(runDir))
  const policy = once(() => optionalJson(join(runDir, 'policy.json')))
  const clone = once(() => laneClone(plan, lane, runDir, repoRoot))
  const common = once(() => stateRoot(clone()).common)
  const caps = lanePolicy(plan, lane, retained)?.caps ?? {}
  const boundPr = () => evidence().run.pr ?? planPr
  const checkerStates = ({ repo, number }) => CHECKER_DIRS.map(name => optionalJson(join(common(), name, repo, `${number}.json`)))
  const cycles = fact(CYCLES_SOURCE, () => codexCycles({ evidence, common, cap: caps.integration }))
  const atCap = stage => (stage === 'integration' ? cycles.at_cap : stageBudget(evidence().run, runDir, stage, caps[stage]).exhausted) ?? null
  const heads = fact('local branch, promotion, latest receipted pass, checker state and watcher rows; not a live read',
    () => newestKnownHead({ evidence, clone, branch: lane.branch, label: lane.agent ?? lane.lane, rows, pr: boundPr(), checkerStates }))
  // A pass does not name its pull request: while the bindings differ, its results are those of neither.
  const differ = () => { if (bindings(evidence().run.pr, planPr).length > 1) throw new Error(DIFFER) }
  const resultOf = value => () => { differ(); const pass = latestIntegration(evidence); return atNewestHead(heads, pass, () => value(pass)) }
  const watched = watchedState(rows, () => bindings(evidence().run.pr, planPr), issue)
  return {
    slot: fact('plan.json lanes and retained_lanes, run.json outcome, promotion and directives, pr_state', () => slotState(evidence().run, watched, retained?.state)),
    model: fact('runs/<run>/monitor.json agent_run_budget.reservations', () => implementingModel(runDir)),
    newest_known_head: heads,
    pr_state: watched,
    pane: missing(PANE_SOURCE, 'the current attempt of this lane is not known'), // stated once its brief is read
    ci: fact(`${PASS_SOURCE} payload.checks, required only`, resultOf(requiredChecks)),
    review: fact(`${PASS_SOURCE} payload.verdict`, resultOf(reviewVerdict)),
    findings: fact('runs/<run>/adjudications/*.json, run.json settlements and directives', () => findingCounts(evidence, policy, atCap)),
    undecided: fact('receipted runs/<run>/passes against runs/<run>/adjudications and run.json directives', () => undecidedFindings(evidence())),
    round_in_progress: fact('run.json receipts and runs/<run>/passes without an adjudication', () => roundInProgress(evidence, policy)),
    codex_cycles: cycles,
  }
}

// Every run any plan revision ever named, so a delivered lane stays counted.
function slateCycles({ planDoc, root, slate, repoRoot, facts, handedOff }) {
  const source = `every run named in a plan revision: ${CYCLES_SOURCE}, else its last receipted pass`
  const named = new Map(planDoc.revisions.flatMap(({ plan }) => [...plan.lanes, ...(plan.retained_lanes ?? []).map(entry => entry.lane)].map(lane => [lane.run_id, { plan, lane }])))
  const known = { charged: 0, exempt: 0, runs: 0 }
  const unread = []
  for (const [runId, { plan, lane }] of named) {
    const runDir = join(root, 'runs', runId)
    const spent = facts.get(runId)?.codex_cycles ?? fact(CYCLES_SOURCE, () => {
      if (!handedOff.has(runId) && dispatchEvidence(root, slate, runId) === 'undispatched') return { not_ours: true }
      // A run from before owner files is no other slate's (run-record.mjs assertRunOwner): the plan's word stands.
      if (existsSync(join(runDir, 'owner-slate')) && !ownsRun(slate, lane, runDir)) return { not_ours: true }
      return codexCycles({ evidence: once(() => runEvidence(runDir)), cap: optionalJson(join(runDir, 'policy.json'))?.rounds?.integration,
        common: () => stateRoot(laneClone(plan, lane, runDir, repoRoot)).common })
    })
    if (spent.status === 'missing') unread.push({ run_id: runId, reason: spent.reason })
    else if (!spent.not_ours) { // never dispatched, or counted by the slate that owns it
      known.charged += spent.charged
      known.exempt += spent.exempt
      known.runs += 1
    }
  }
  return unread.length > 0 ? { ...missing(source, `the cycles of ${unread.length} run(s) could not be read`), known, unread } : { ...known, source }
}

// What the plan alone holds against an undispatched issue. `readySet` also needs live
// claims and issue states; none is known here, so an empty answer is never "ready".
function planReadiness(plan, lane, provisioned) {
  const key = issueKey(plan, lane.issue, itemRepository(plan, lane))
  const live = Object.fromEntries(plan.issues.map(entry => [itemKey(plan, entry), { state: 'open', labels: [] }]))
  const waiting = readySet(plan, { live, provisioned }).waiting.find(entry => entry.issue === key)
  if (!waiting) throw new Error('nothing in the plan holds it; live claims and issue states are read only by plan-revise.mjs ready')
  return { state: 'waiting', reasons: waiting.reasons }
}

// The transition or answer that settled a saved request, or null. An answer is a
// note that begins `answered <id>:`; no other text is read as one.
function recordedAnswer(run, status) {
  const transition = run.stage_transitions.find(entry => isLater(entry.entered_at, status.updated_at))
  if (transition) return `the transition to ${transition.stage} at ${transition.entered_at}`
  const note = (run.interventions ?? []).find(entry => entry.kind === 'asked' && isLater(entry.at, status.updated_at) && entry.note.startsWith(`answered ${status.request_id}:`))
  return note ? `the recorded answer at ${note.at}` : null
}

// What asks for the operator (harmon-devkit#2526), most urgent first. A card repeats one fact that is stated above
// it, with the threshold that tripped it; a missing fact gives no card. A condition of a lane is listed once.
const CARD_KINDS = ['blocked', 'question', 'findings-at-cap', 'past-deadline', 'stalled', 'usage-paused']
function attentionCards({ facts: { slot, pane, findings }, status, pending, wallClock, budgets }) {
  const cards = []
  const reported = kind => status && pending.find(entry => entry.kind === kind)
  const blocked = reported('lane-blocked')
  if (blocked) cards.push({ kind: 'blocked', stage: blocked.stage, round: blocked.round, summary: blocked.summary, since: status.updated_at, source: 'lane-status' })
  const asked = reported('decision-request')
  if (asked) cards.push({ kind: 'question', stage: asked.stage, round: asked.round, request_id: asked.request_id, summary: status.summary, since: status.updated_at, pane_since: pane.prompt_since ?? null, source: 'lane-status' })
  else if (pane.prompt_since) cards.push({ kind: 'question', request_id: null, since: pane.prompt_since, pane_since: pane.prompt_since, source: pane.source })
  const stages = new Map()
  for (const { stage, P0, P1 } of (findings.gating ?? []).filter(entry => entry.at_cap === true)) {
    const sum = stages.get(stage) ?? { stage, P0: 0, P1: 0, used: budgets[stage].used_rounds ?? budgets[stage].charged, ceiling: budgets[stage].authorized_ceiling }
    stages.set(stage, { ...sum, P0: sum.P0 + P0, P1: sum.P1 + P1 })
  }
  if (stages.size > 0) cards.push({ kind: 'findings-at-cap', stages: [...stages.values()], source: findings.source })
  if (wallClock.expired) cards.push({ kind: 'past-deadline', deadline: wallClock.deadline, wall_clock_min: wallClock.wall_clock_min, source: wallClock.source })
  // A lane that waits for an answer does not change its pane, so its stall says nothing new.
  if (!(blocked || asked || pane.prompt_since) && slot.holds_working_slot && pane.stalled?.threshold_minutes !== undefined) cards.push({ kind: 'stalled', since: pane.changed_at, threshold_minutes: pane.stalled.threshold_minutes, source: pane.source })
  if (pane.usage_paused) cards.push({ kind: 'usage-paused', source: pane.source })
  return cards
}

function buildCheckpoint(ctx, plan, planDoc, planFile, blockers) {
  const { summary, lane, run, runDir, monitor, facts, active, retained, retainedState } = ctx
  const { slot, codex_cycles: codexBudget } = summary.facts
  const profile = plan.lane_profiles?.find(entry => entry.lane === lane.lane)?.policy
  const policy = lanePolicy(plan, lane, retained)
  const policySource = profile ? 'plan.lane_profiles' : retained ? 'plan.retained_lanes' : 'plan.policy'
  const caps = policy?.caps ?? {}
  const planItems = fenceItems(effectiveFence({ fence: lane.fence ?? [], expansions: lane.expansions ?? [] }))
  const plannedBase = lane.base_sha ?? plan.base_sha
  const baseSource = lane.base_sha ? 'plan.lanes[].base_sha' : 'plan.base_sha'
  const revisions = planDoc.revisions
  const transitions = run.stage_transitions
  const lastExited = [...transitions].reverse().find(entry => typeof entry.exit === 'string')
  const adjudicationFiles = count(join(runDir, 'adjudications'))
  const lockRecoveries = join(ctx.root, 'locks', 'recoveries', ctx.slate)
  const conditions = []
  const conflicts = []
  const condition = (kind, detail) => conditions.push({ kind, ...detail })
  const status = summary.lane_status
  const budgets = {
    challenge: stageBudget(run, runDir, 'challenge', caps.challenge),
    review: stageBudget(run, runDir, 'review', caps.review),
    integration: codexBudget,
    remediation: missing('caps.remediation (policy)', 'remediation pushes are counted by the exit engine, not a durable record this view reads'),
    agent_runs: agentRunBudget(monitor?.agent_run_budget),
  }
  // A stage that already exited is history, not a live constraint; only the current stage or one with no recorded exit can block.
  const stageExited = stage => transitions.some(entry => entry.stage === stage && typeof entry.exit === 'string')
  for (const stage of ['challenge', 'review']) {
    if (budgets[stage].exhausted && (summary.stage === stage || !stageExited(stage))) {
      condition('budget-exhausted', { stage, source: budgets[stage].source })
    }
  }
  if (budgets.agent_runs.remaining === 0) condition('budget-exhausted', { stage: 'agent-runs', source: budgets.agent_runs.source })
  const directives = directivesView(run)
  if (directives.status === 'missing') condition('directives-inconsistent', { reason: directives.reason })
  else {
    if (directives.cancelled !== null) condition('workflow-cancelled', { directive: directives.cancelled })
    if (directives.pending_destination) condition('directive-destination', directives.pending_destination)
    if (Object.hasOwn(directives.ended_stages, summary.stage)) condition('stage-ended-by-directive', { stage: summary.stage, directive: directives.ended_stages[summary.stage] })
  }
  const startedMs = Date.parse(run.started_at)
  const wallMinutes = caps.wall_clock_min
  const deadlineMs = Number.isFinite(startedMs) && Number.isFinite(wallMinutes) ? startedMs + wallMinutes * 60000 : null
  const nowMs = ctx.nowMs
  const wallClock = deadlineMs === null
    ? missing('run.json started_at + caps.wall_clock_min', 'no wall-clock ceiling resolved')
    : { started_at: run.started_at, wall_clock_min: wallMinutes, deadline: new Date(deadlineMs).toISOString().replace('.000Z', 'Z'),
      expired: slot.holds_working_slot === true && nowMs > deadlineMs, source: 'run.json started_at + caps.wall_clock_min' }
  if (wallClock.expired) condition('wall-clock-expired', { deadline: wallClock.deadline })
  // Approval scope: the dispatch-time brief must still agree with the current plan.
  if (facts) {
    const compare = (field, planned, briefed) => { if (!sameJson(planned, briefed)) conflicts.push({ field, plan: planned, brief: briefed }) }
    compare('issue', lane.issue, facts.issue?.number)
    compare('base_sha', plannedBase, facts.base_sha)
    const briefItems = fenceItems(facts.fence ?? [])
    if (!fenceAgrees(planItems, briefItems)) conflicts.push({ field: 'fence', plan: planItems, brief: briefItems })
    compare('caps', caps, facts.caps)
    compare('role_tiers', policy?.role_tiers, facts.role_tiers)
    compare('breadth', normalizeBreadth(policy?.breadth), normalizeBreadth(facts.breadth))
    if (deadlineMs !== null && Date.parse(facts.deadline) !== deadlineMs) {
      conflicts.push({ field: 'deadline', plan: wallClock.deadline, brief: facts.deadline })
    }
  }
  if (conflicts.length > 0) condition('scope-changed', { fields: conflicts.map(entry => entry.field) })
  // Status disagreements are not approval-scope changes; they void the saved
  // status as a basis for `next`. A newer disagreement is a live mismatch;
  // an older one is historical and cannot supply a pending decision or block.
  const lastEntered = Date.parse(transitions.at(-1)?.entered_at)
  const statusDisagrees = Boolean(status) && !stageAgrees(summary.stage, status)
  const stageDisagrees = statusDisagrees && Date.parse(status.updated_at) > lastEntered
  const historicalStageDisagrees = statusDisagrees && Date.parse(status.updated_at) <= lastEntered
  const statusUnreliable = status && (summary.lane_status_freshness !== 'current' || statusDisagrees)
  if (status && summary.lane_status_freshness !== 'current') {
    conflicts.push({ field: 'lane_status.head', lane_status: status.head, local_branch: summary.local_branch_head, freshness: summary.lane_status_freshness })
  }
  // Neither binding wins: the board shows both and asks for a live check.
  if (summary.pr && summary.plan_pr && !sameBinding(summary.pr, summary.plan_pr)) conflicts.push({ field: 'pr', plan: summary.plan_pr, run: summary.pr })
  if (stageDisagrees) {
    conflicts.push({ field: 'lane_status.stage', run: summary.stage, lane_status: status.stage })
    condition('status-stage-mismatch', { run: summary.stage, lane_status: status.stage })
  }
  const reservations = summary.unreconciled_reservations
  const heads = { lane_status: status?.head ?? null, local_branch: summary.local_branch_head }
  if (summary.lane_status_freshness === 'stale') condition('stale-head', { lane_status: heads.lane_status, local_branch: heads.local_branch })
  if (summary.lane_status_freshness === 'unverifiable') condition('unverifiable-head', { lane_status: heads.lane_status })
  for (const reservation of reservations) {
    if (summary.local_branch_head && reservation.expected_head !== summary.local_branch_head) {
      condition('stale-reservation', { event: reservation.event, expected_head: reservation.expected_head, local_branch: summary.local_branch_head })
    }
  }
  const blocked = blockers.filter(entry => entry.run_id === summary.run_id)
  for (const entry of blocked) condition('resume-blocked', { reason: entry.reason })
  const pending = []
  const answer = status?.state === 'decision-request' ? recordedAnswer(run, status) : null
  if (!historicalStageDisagrees && status?.state === 'decision-request' && answer === null) pending.push({ kind: 'decision-request', request_id: status.request_id, stage: status.stage, round: status.round, source: 'lane-status' })
  if (!historicalStageDisagrees && status?.state === 'blocked') pending.push({ kind: 'lane-blocked', stage: status.stage, round: status.round, summary: status.summary, source: 'lane-status' })
  for (const reservation of reservations) pending.push({ kind: 'unreconciled-reservation', event: reservation.event, action: reservation.action, expected_head: reservation.expected_head, source: 'monitor.json' })
  if (slot.state === 'pending-fix') pending.push({ kind: 'retained-lane-pending-fix', source: 'plan.retained_lanes' })
  const reconcile = { action: 'reconcile-reservation', detail: reservations.map(entry => entry.event).join(',') }
  // Differing bindings decide the next step and the counts, nothing else: a question or a blocker of the lane stays.
  let next = conflicts.some(entry => entry.field === 'pr') ? { action: 'verify-live-state', detail: `${DIFFER}; read both before anything else` } : afterEnd(summary.facts.pr_state)
  ctx.cards = afterEnd(summary.facts.pr_state) || (directives.cancelled ?? null) !== null ? [] // one thing is left to do, and `next` says it
    : attentionCards({ facts: summary.facts, status: statusUnreliable ? null : status, pending, wallClock, budgets })
  if (next) { /* an ended pull request outranks whatever the lane last reported */ }
  else if (slot.state === 'pending-fix') next = reservations.length > 0 ? reconcile : { action: 'reactivate-lane', detail: 'a fix request waits for the next Working slot' }
  else if (slot.state === 'back-in-draft') next = { action: 'check-draft', detail: 'promoted before, but the watcher read the pull request as a draft since' }
  else if (summary.outcome !== null) {
    next = summary.pr ? { action: 'observe-pr', detail: slot.state === 'promoted' ? "promoted; it waits for the maintainer's merge after a live check"
      : `run ended (${summary.outcome}); the bound PR keeps a retained watcher spec` }
      : { action: 'none', detail: `run ended (${summary.outcome})` }
  } else if (directives.status === 'missing') next = { action: 'resolve-blocker', detail: `run.json directives[] cannot be replayed: ${directives.reason}` }
  else if (directives.cancelled !== null) next = { action: 'close-abandoned', detail: `workflow cancelled by directive #${directives.cancelled}` }
  else if (wallClock.expired) next = { action: 'report-deadline-blocker', detail: 'wall-clock ceiling passed' }
  else if (reservations.length > 0) next = reconcile
  else if (statusUnreliable) next = { action: 'verify-live-state', detail: 'saved lane status is stale, unverifiable or disagrees with run.json; re-read the live lane before acting' }
  else if (status?.state === 'decision-request' && answer === null) next = { action: 'answer-decision-request', detail: status.request_id }
  else if (status?.state === 'blocked') next = { action: 'resolve-blocker', detail: status.summary }
  else if (slot.state === 'parked' && plan.merge_queue?.length > 0 && itemKey(plan, plan.merge_queue[0], 'issue') === itemKey(plan, lane, 'issue') && !ctx.heldUp()) next = { action: 'take-queue-turn', detail: 'first in the merge queue: catch it up if it is behind, run the live handoff check, then promote it' }
  else if (slot.state === 'parked') next = { action: 'await-merge-queue', detail: 'handed off without a Working slot; it waits for its place in the merge queue' }
  else if (answer !== null) next = { action: 'await-lane', detail: `request ${status.request_id} was answered by ${answer}; the lane has not reported since` }
  else if (status?.state === 'handoff') next = { action: 'run-integration', detail: summary.pr ? `PR #${summary.pr.number}` : 'no PR bound yet' }
  else if (status?.state === 'done') next = { action: 'none', detail: 'lane reported done' }
  else if (status?.state === 'working') next = { action: 'await-lane', detail: `stage ${status.stage}, round ${status.round}` }
  else next = { action: 'unknown', detail: 'no lane status recorded' }
  // Stated once, for the board: whether the saved status can be printed. A spent budget is a fact and no doubt; an ended run has none.
  const statusReliable = summary.outcome !== null || (conflicts.length === 0 && next.action !== 'verify-live-state' && conditions.every(entry => entry.kind === 'budget-exhausted'))
  next = { ...next, authority: 'none', vocabulary: 'provisional', requires_live_check: true, conditions: conditions.map(entry => entry.kind) }
  return {
    authority: AUTHORITY,
    evaluated_at: new Date(nowMs).toISOString().replace('.000Z', 'Z'),
    scope: { issue: lane.issue, base_sha: plannedBase, base_sha_source: baseSource, fence: planItems, input: plan.input ?? null,
      plan_revision: { seq: revisions.at(-1).seq, digest: revisions.at(-1).digest, revisions: revisions.length }, source: 'plan.json' },
    constraints: { policy_source: policySource, rigor: policy?.rigor, caps, breadth: normalizeBreadth(policy?.breadth), parallel_cap: plan.dispatcher?.parallel_cap,
      role_tiers: policy?.role_tiers,
      operator_pins: lanePins(policy?.operator_pins, plan.policy?.operator_pins) },
    position: { stage: summary.stage, generation: summary.generation, branch: summary.branch, pr: summary.pr, retained_state: retainedState ?? null,
      heads, freshness: summary.lane_status_freshness, lane_status: status ? { state: status.state, seq: status.seq, stage: status.stage, round: status.round, updated_at: status.updated_at } : null },
    budgets,
    directives,
    wall_clock: wallClock,
    last_completed: lastExited ? { stage: lastExited.stage, exit: lastExited.exit, entered_at: lastExited.entered_at, source: 'run.json stage_transitions' }
      : missing('run.json stage_transitions', 'no stage has exited yet'),
    pending_decisions: pending,
    conditions,
    conflicts,
    status_reliable: statusReliable,
    next,
    pending_owner_actions: missing('#1891', MISSING.pending_owner_actions),
    ownership_epoch: missing('#1890', MISSING.ownership_epoch),
    next_action_vocabulary: missing('#1892', MISSING.next_action_vocabulary),
    evidence: {
      plan: planFile, run: join(runDir, 'run.json'), policy: existsSync(join(runDir, 'policy.json')) ? join(runDir, 'policy.json') : null,
      monitor: monitor ? join(runDir, 'monitor.json') : null, brief: summary.brief,
      lane_status: status ? join(runDir, `lane-status-${facts.sentinels.attempt_nonce}.json`) : null,
      report: facts?.report_path ?? null, adjudications: existsSync(join(runDir, 'adjudications')) ? join(runDir, 'adjudications') : null,
      passes: existsSync(join(runDir, 'passes')) ? join(runDir, 'passes') : null,
      lock_recoveries: existsSync(lockRecoveries) ? lockRecoveries : null,
    },
    history: { stage_transitions: transitions.length, interventions: run.interventions?.length ?? 0, cap_authorizations: run.cap_authorizations?.length ?? 0,
      adjudication_files: adjudicationFiles, pass_files: count(join(runDir, 'passes')), plan_revisions: revisions.length, lock_recoveries: count(lockRecoveries) },
  }
}

function attemptBriefs(root, slate, runId, runDir) {
  const files = entries(runDir).filter(name => /^lane-brief-.+\.md$/.test(name)).map(name => join(runDir, name))
  const ownerDir = join(root, 'slates', slate, 'orchestrator', runId)
  for (const nonce of entries(ownerDir)) {
    const file = join(ownerDir, nonce, 'lane-brief.md')
    if (existsSync(file)) files.push(file)
  }
  return files
}

function briefFacts(file) {
  validateFile('brief', file, file)
  const body = readFileSync(file, 'utf8')
  const section = body.split('<!-- BEGIN SCHEMA-BOUND ENVELOPE FACTS -->')[1]
    .split('<!-- END SCHEMA-BOUND ENVELOPE FACTS -->')[0]
  return JSON.parse(section.match(/```json\s*([\s\S]*?)```/)[1])
}

// Git hands back the state root symlink-resolved (macOS /var is /private/var), while a brief
// carries whatever spelling the orchestrator rendered, so identity is the resolved file itself.
// A brief path that is missing or resolves anywhere else is still a different identity.
function samePath(briefPath, durablePath) {
  if (typeof briefPath !== 'string' || briefPath === '') return false
  try {
    return realpathSync(resolve(briefPath)) === realpathSync(durablePath)
  } catch {
    return false
  }
}

function main() {
  const args = parseFlags(process.argv.slice(2), new Set(['slate', 'repo-root', 'now']), new Set())
  // Whole seconds, the precision `--now` accepts, so `evaluated_at` can always be passed back as `--now`.
  let nowMs = Math.floor(Date.now() / 1000) * 1000
  if (args.now !== undefined) {
    nowMs = Date.parse(args.now)
    if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/.test(args.now) || !Number.isFinite(nowMs)) {
      throw new Error(`--now must be a UTC timestamp like 2026-10-11T12:00:00Z, got ${JSON.stringify(args.now)}`)
    }
  }
  const slate = requireId('slate', args.slate)
  const repoRoot = execFileSync('git', ['-C', resolve(args['repo-root'] ?? process.cwd()),
    'rev-parse', '--show-toplevel'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
  const { root } = stateRoot(repoRoot)
  // One validated read: the scope, policy and revision metadata all come from this single document.
  const planFile = join(root, 'slates', slate, 'plan.json')
  if (!existsSync(planFile)) throw new Error(`no durable plan for slate ${slate}`)
  validateFile('plan', planFile, `slate ${slate}'s ${planFile}`)
  const planDoc = readJson(planFile, planFile)
  if (planDoc.slate_id !== slate) throw new Error(`${planFile} records slate_id ${JSON.stringify(planDoc.slate_id)}, not ${slate}`)
  const plan = Array.isArray(planDoc.revisions) ? planDoc.revisions.at(-1)?.plan : null
  if (!Array.isArray(plan?.issues) || !Array.isArray(plan?.lanes)) throw new Error(`plan has no readable issues and lanes: ${planFile}`)
  const result = { slate, lanes: [], undispatched: [], blockers: [], terminal_pointers: '', watcher: null, unwatched: [] }
  const contexts = []
  const specs = []
  const launches = []
  const unpinned = []
  const statusArgs = []
  const deadlines = []
  let registryRevision = null
  const retained = new Set((plan.retained_lanes ?? []).map(entry => entry.lane.run_id))
  const planned = [...plan.lanes, ...(plan.retained_lanes ?? []).map(entry => entry.lane)]
  const retainedEntries = new Map((plan.retained_lanes ?? []).map(entry => [entry.lane.run_id, entry]))
  const issuesByKey = new Map(plan.issues.map(entry => [itemKey(plan, entry), entry]))
  const lines = once(() => watcherLines(join(root, 'slates', slate, 'lane-watch.state')))
  const rows = once(() => watcherRows(lines()))
  const watch = once(() => supervision(lines()))
  const health = fact(HEALTH_SOURCE, () => watcherHealth(watch, nowMs))
  const factsByRun = new Map()
  // A run that was handed off was dispatched even when nothing of it is left on disk; the fresh run of a reactivated lane need not be yet.
  const handedOff = new Set(planDoc.revisions.flatMap(({ plan: past }) => (past.retained_lanes ?? []).filter(entry => entry.state !== 'working').map(entry => entry.lane.run_id)))
  const everPlanned = planDoc.revisions.flatMap(({ plan: past }) => [...past.lanes, ...(past.retained_lanes ?? []).map(entry => entry.lane)])
  // The pull request of an ended run or of a reactivated lane has a spec of its own. A lane name that no spec can carry is a blocker.
  const specOf = (lane, pr, repo, list) => {
    if (!/^[A-Za-z0-9_-]+$/.test(lane)) throw new Error('lane cannot be represented by watcher spec')
    list.push(`${lane}:${pr.number}:retained:${repo}:pr`)
  }
  // The plan binds a draft pull request before the run record can (integration binds it).
  const plannedPr = (issue, repo) => Number.isSafeInteger(issue?.pr) && issue.pr > 0
    ? {
        number: issue.pr,
        url: typeof issue.url === 'string' && /\/issues\/[1-9][0-9]*\/?$/.test(issue.url)
          ? issue.url.replace(/\/issues\/[1-9][0-9]*\/?$/, `/pull/${issue.pr}`)
          : (repo ? `https://github.com/${repo}/pull/${issue.pr}` : null),
      }
    : null
  // Whether a lane's pull request is out of draft: read so, or promoted in any run of the lane and not gone back. It holds up the others.
  const outOfDraft = lane => {
    const named = planDoc.revisions.flatMap(({ plan: past }) => [...past.lanes, ...(past.retained_lanes ?? []).map(entry => entry.lane)]).filter(entry => entry.lane === lane.lane)
    const runs = [...new Map(named.map(entry => [entry.run_id, entry])).values()].flatMap(entry => {
      const runDir = join(root, 'runs', entry.run_id)
      try { return ownsRun(slate, entry, runDir) ? [readJson(join(runDir, 'run.json'), 'run record')] : [] } catch { return [] }
    })
    const repo = itemRepository(plan, lane)
    const state = fact(WATCH_SOURCE, () => prState(rows, runs.findLast(run => run.pr)?.pr ?? plannedPr(issuesByKey.get(issueKey(plan, lane.issue, repo)), repo)))
    const promotion = runs.map(recordedPromotion).findLast(Boolean)
    return (state.state === 'open' && !state.draft) || (afterEnd(state) === null && promotion !== undefined && !wentBack(state, promotion))
  }
  const provisioned = lane => ({ dispatched: true, undispatched: false })[dispatchEvidence(root, slate, lane.run_id)] ?? 'indeterminate'
  for (const lane of planned) {
    const runId = requireId('run-id', lane.run_id)
    const runDir = join(root, 'runs', runId)
    const runFile = join(runDir, 'run.json')
    const laneRepo = itemRepository(plan, lane)
    const issueEntry = issuesByKey.get(issueKey(plan, lane.issue, laneRepo)) ?? null
    const issueMeta = {
      number: lane.issue,
      repo: laneRepo ?? plan.repo ?? null,
      title: issueEntry?.title ?? null,
      url: issueEntry?.url ?? null,
    }
    const planPr = plannedPr(issueEntry, issueMeta.repo)
    const retainedState = retainedEntries.get(runId)?.state ?? null
    try {
      const activeFile = join(root, 'active', `${digest(lane.branch)}.json`)
      const evidence = dispatchEvidence(root, slate, runId)
      if (evidence !== 'dispatched') {
        // Nothing names this run id (no directory, attempt, reservation or pointer): not dispatched, unless it was handed off before.
        if (handedOff.has(runId) || evidence === 'indeterminate') {
          throw new Error('missing run record with surviving dispatch evidence')
        }
        // Reactivated: a pull request is bound and the plan had an earlier run id for this lane and issue. Its next step is the fresh run.
        const reactivated = planPr !== null && everPlanned.some(entry => entry.lane === lane.lane && entry.issue === lane.issue && entry.run_id !== runId)
        const state = planPr ? watchedState(rows, () => [planPr], issueMeta) : null
        const address = reactivated && usable(planPr, issueMeta)
        if (address) specOf(lane.lane, planPr, address.repo, unpinned)
        const next = (state && afterEnd(state)) ?? (reactivated ? { action: 'start-fresh-run' } : null)
        result.undispatched.push({ lane: lane.lane, run_id: runId, issue: issueMeta, plan_pr: planPr, retained_state: retainedState, reactivated,
          ...(planPr ? { pr_state: state } : {}), ...(next ? { next } : {}),
          readiness: fact('plan.json through plan-revise.mjs readySet, without live state', () => planReadiness(plan, lane, provisioned)) })
        continue
      }
      // A lane refused below still states the facts that can be read, but only of a run proved to be its own.
      let ours = false
      try { ours = ownsRun(slate, lane, runDir) } catch { /* asked again below, once the run record itself is validated */ }
      const readFacts = agent => laneFacts({ plan, lane: { ...lane, agent }, retained: retainedEntries.get(runId), runDir, repoRoot, planPr, rows, issue: issueMeta })
      if (ours) factsByRun.set(runId, readFacts())
      validateFile('run', runFile, runFile)
      const run = readJson(runFile, runFile)
      if (!ownsRun(slate, lane, runDir)) throw new Error('run belongs to another slate')
      const active = optionalJson(activeFile)
      const generation = active?.run_id === runId ? active.generation : null
      if (run.outcome === null && (!active || active.run_id !== runId || active.branch !== lane.branch ||
          active.version !== 1 || !Number.isSafeInteger(generation) || generation < 1)) throw new Error('live run lacks a matching active generation')
      const monitor = optionalJson(join(runDir, 'monitor.json'))
      if (monitor && (monitor.version !== 1 || !Array.isArray(monitor.actions) ||
          monitor.actions.some(action => !['reserved', 'adopted', 'cancelled'].includes(action.state)))) throw new Error('invalid monitor state')
      const summary = { lane: lane.lane, run_id: runId, stage: run.stage_transitions.at(-1)?.stage,
        stages: fact('run.json stage_transitions and directives, caps (policy)', () => stageList(run, lanePolicy(plan, lane, retainedEntries.get(runId))?.caps)),
        started_at: run.started_at,
        issue: issueMeta,
        harness: null,
        generation, branch: lane.branch, pr: run.pr, plan_pr: planPr, outcome: run.outcome,
        promotion: run.promotion ? { head: run.promotion.head, promoted_at: run.promotion.promoted_at } : null,
        retained_state: retainedState,
        facts: factsByRun.get(runId),
        unreconciled_reservations: monitor?.actions.filter(action => action.state === 'reserved') ?? [],
        lane_status: null, lane_status_freshness: null, local_branch_head: null, brief: null }
      result.lanes.push(summary)
      const ctx = { summary, lane, run, runDir, monitor, facts: null, heldUp: () => planned.some(other => other.lane !== lane.lane && outOfDraft(other)), active, root, slate, nowMs,
        retained: retainedEntries.get(runId), retainedState: retainedEntries.get(runId)?.state }
      contexts.push(ctx)
      // `promote` and `close` retire the pointer of the run they end: its pull request is watched under the pin of the other
      // lanes. A run that goes on is refused without its pointer, and so is an ended one whose branch pointer names another run.
      const retired = run.outcome !== null && active === null
      if ((run.outcome === null || run.pr) && !retired) {
        if (!active || active.version !== 1 || active.run_id !== runId || active.branch !== lane.branch ||
            !Number.isSafeInteger(generation) || generation < 1 || !/^[0-9a-f]{40}$/.test(active.registry_revision)) {
          throw new Error('watched run lacks a matching kickoff-pinned registry revision')
        }
        if (registryRevision !== null && registryRevision !== active.registry_revision) {
          throw new Error('watched runs have different kickoff-pinned registry revisions')
        }
        const git = (...argv) => execFileSync('git', ['--no-replace-objects', '-C', repoRoot, ...argv],
          { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
        if (existsSync(git('rev-parse', '--path-format=absolute', '--git-path', 'info/grafts'))) {
          throw new Error('grafted history cannot attest pinned registry')
        }
        if (git('cat-file', '-t', active.registry_revision) !== 'commit') throw new Error('registry revision is not a commit')
        JSON.parse(git('show', `${active.registry_revision}:agent-registry.json`))
        registryRevision = active.registry_revision
      }
      // Terminal runs with bound PRs still need a PR watch; other ended runs do not.
      const address = usable(run.pr, issueMeta)
      if (run.outcome !== null) {
        if (address) specOf(lane.lane, run.pr, address.repo, retired ? unpinned : specs)
        continue
      }
      const attempts = new Map()
      for (const file of attemptBriefs(root, slate, runId, runDir)) {
        const facts = briefFacts(file)
        if (facts.run_id !== runId || facts.branch !== lane.branch || facts.generation !== generation) continue
        if (!samePath(facts.record_directory, runDir) || !samePath(facts.active_state_path, activeFile)) throw new Error('brief paths differ from durable identity')
        const nonce = requireId('nonce', facts.sentinels.attempt_nonce)
        const previous = attempts.get(nonce)
        if (previous && JSON.stringify(previous.facts) !== JSON.stringify(facts)) throw new Error(`conflicting briefs for attempt ${nonce}`)
        attempts.set(nonce, { file, facts })
      }
      if (attempts.size !== 1) throw new Error(`expected one current-generation attempt, found ${attempts.size}; choose an attempt explicitly before re-arming`)
      const { file, facts } = [...attempts.values()][0]
      summary.brief = file
      summary.harness = facts.harness ?? null
      ctx.facts = facts
      const nonce = facts.sentinels.attempt_nonce
      const statusFile = join(runDir, `lane-status-${nonce}.json`)
      // Capture the same local branch ref the watcher uses, with or without a saved
      // status; an unavailable worktree or ref cannot attest a status or a reservation.
      try {
        summary.local_branch_head = execFileSync('git', ['-C', resolve(facts.worktree_path),
          'rev-parse', '--verify', `refs/heads/${lane.branch}^{commit}`],
        { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
      } catch { /* Unverifiable: saved status and reservations stay historical evidence only. */ }
      if (existsSync(statusFile)) {
        validateFile('lane-status', statusFile, statusFile)
        summary.lane_status = readJson(statusFile, statusFile)
        summary.lane_status_freshness = summary.local_branch_head === null ? 'unverifiable'
          : summary.lane_status.head.toLowerCase() === summary.local_branch_head ? 'current' : 'stale'
      }
      const repo = address?.repo ?? itemRepository(plan, lane) ?? new URL(facts.issue.url).pathname.split('/').slice(1, 3).join('/')
      if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repo) || !/^[A-Za-z0-9_-]+$/.test(lane.lane) ||
          !/^[A-Za-z0-9_-]+$/.test(nonce) || lane.branch.includes(':')) throw new Error('lane cannot be represented by watcher spec')
      const surface = launchSurface(root, { slate, run_id: runId, nonce, lane: lane.lane, branch: lane.branch, repo }, facts.report_path)
      launches.push({ summary, surface, repo, nonce, report: facts.report_path, index: specs.length, readFacts })
      specs.push(`${lane.lane}:${lane.branch}:${nonce}:${repo}:cloud`)
      statusArgs.push('--status-file', `${lane.lane}=${statusFile}`)
      statusArgs.push('--status-root', `${lane.lane}=${resolve(facts.worktree_path)}`)
      if (address) statusArgs.push('--pr', `${lane.lane}=${run.pr.number}`)
      deadlines.push(facts.deadline)
    } catch (error) {
      result.blockers.push({ lane: lane.lane, run_id: runId, issue: issueMeta, reason: error.message,
        ...(factsByRun.has(runId) ? { facts: factsByRun.get(runId) } : {}) })
    }
  }
  // Decide collisions together so neither claimant wins by plan order.
  for (const launch of launches) {
    const { summary, repo, nonce, report, index } = launch
    const { lane, branch, started_at: startedAt } = summary
    let { surface } = launch
    const { agent, pane } = surface
    if (agent && (launches.some(other => other !== launch && (other.surface.agent === agent || other.surface.pane === pane)) ||
        planned.some(other => other.lane !== lane && other.lane === agent))) surface = { reason: 'shared agent or pane' }
    if (!surface.reason) {
      if (agent !== lane && (summary.pr || summary.plan_pr) && summary.facts) Object.assign(summary.facts, launch.readFacts(agent))
      specs[index] = `${agent}:${branch}:${nonce}:${repo}:${report}:${lane}`
      statusArgs.push('--pane', `${lane}=${pane}`)
    }
    summary.pane_watch = surface.reason ? { mode: 'cloud', reason: surface.reason } : { mode: 'local', agent, pane }
    if (summary.facts) summary.facts.pane = fact(PANE_SOURCE, () => paneState({ rows: watch, health, identity: `${repo}:${branch}:${lane}`, nonce, startedAt, surface }))
  }
  // Open deliveries the plan binds to an issue or queues, with no lane entry to carry them.
  const laneIssues = new Set(planned.map(lane => issueKey(plan, lane.issue, itemRepository(plan, lane))))
  const queued = new Map((Array.isArray(plan.merge_queue) ? plan.merge_queue : []).map(entry => [itemKey(plan, entry, 'issue'), entry]))
  result.deliveries_without_lane = plan.issues.filter(entry => entry.verdict !== 'done' && !laneIssues.has(itemKey(plan, entry)) &&
    (Number.isSafeInteger(entry.pr) || queued.has(itemKey(plan, entry)))).map(entry => {
    const repo = itemRepository(plan, entry) ?? null
    const pr = plannedPr({ ...entry, pr: entry.pr ?? queued.get(itemKey(plan, entry)).pr }, repo)
    const state = watchedState(rows, () => [pr], { url: entry.url, repo })
    return { issue: { number: entry.number, repo, title: entry.title, url: entry.url }, verdict: entry.verdict, pr,
      pr_state: state, next: afterEnd(state) ?? { action: 'check-delivery' }, source: 'plan.json issues[].pr and merge_queue' }
  })
  // Recorded, not live: dispatch admission reads claims and pull requests from GitHub.
  const recordedCounts = () => {
    const unread = result.blockers.find(entry => !result.lanes.some(item => item.run_id === entry.run_id)) ?? result.lanes.find(entry => entry.facts.slot.status === 'missing')
    if (unread) throw new Error(`lane ${unread.lane} could not be read`)
    const keyOf = entry => issueKey(plan, entry.issue.number, entry.issue.repo ?? undefined)
    // A reactivated lane holds its Working slot from the plan revision on, before its fresh run is dispatched.
    const working = [...result.lanes.filter(entry => entry.facts.slot.holds_working_slot), ...result.undispatched.filter(entry => entry.reactivated)]
    const deliveries = [...result.lanes.filter(entry => entry.pr ?? entry.plan_pr).map(entry => ({ key: keyOf(entry), state: entry.facts.pr_state })),
      ...result.undispatched.filter(entry => entry.plan_pr).map(entry => ({ key: keyOf(entry), state: entry.pr_state })),
      ...result.deliveries_without_lane.map(entry => ({ key: keyOf(entry), state: entry.pr_state }))]
    // A delivery the watcher saw end is not in flight, whatever the plan still says of it.
    const ended = new Set(deliveries.filter(entry => afterEnd(entry.state)).map(entry => entry.key))
    const handedOff = plan.issues.filter(entry => entry.verdict === 'handed-off').map(entry => itemKey(plan, entry))
    const inFlight = new Set([...deliveries.map(entry => entry.key), ...handedOff, ...queued.keys()]
      .filter(key => !ended.has(key) && issuesByKey.has(key) && issuesByKey.get(key).verdict !== 'done'))
    for (const entry of working) inFlight.add(keyOf(entry))
    return { working: working.length, in_flight: inFlight.size }
  }
  for (const ctx of contexts) {
    try {
      ctx.summary.checkpoint = buildCheckpoint(ctx, plan, planDoc, planFile, result.blockers)
    } catch (error) {
      // One lane's failure is that lane's blocker; the rest of the slate still reports.
      result.blockers.push({ lane: ctx.lane.lane, run_id: ctx.summary.run_id, issue: ctx.summary.issue, reason: `checkpoint failed: ${error.message}` })
      ctx.summary.checkpoint = missing('operational checkpoint', `checkpoint failed: ${error.message}`)
    }
  }
  const lanes = result.lanes
  const built = lanes.map(entry => ({ lane: entry.lane, checkpoint: entry.checkpoint?.status === 'missing' ? null : entry.checkpoint }))
  result.checkpoint = {
    authority: AUTHORITY,
    evaluated_at: new Date(nowMs).toISOString().replace('.000Z', 'Z'),
    started_at: planDoc.revisions[0]?.at ?? null,
    issues: { total: plan.issues.length, done: plan.issues.filter(entry => entry.verdict === 'done').length },
    recorded_counts: fact('plan.json, run.json outcomes and promotions', recordedCounts),
    codex_cycles: slateCycles({ planDoc, root, slate, repoRoot, facts: factsByRun, handedOff }),
    watcher_health: health,
    cards: contexts.flatMap(ctx => (ctx.cards ?? []).map(card => ({ lane: ctx.lane.lane, run_id: ctx.lane.run_id, ...card })))
      .sort((a, b) => CARD_KINDS.indexOf(a.kind) - CARD_KINDS.indexOf(b.kind)),
    plan: { seq: planDoc.revisions.at(-1).seq, digest: planDoc.revisions.at(-1).digest, revisions: planDoc.revisions.length, source: planFile,
      repo: plan.repo ?? null,
      base_sha: plan.base_sha, input: plan.input ?? null, rigor: plan.policy?.rigor, caps: plan.policy?.caps, breadth: normalizeBreadth(plan.policy?.breadth),
      parallel_cap: plan.dispatcher?.parallel_cap,
      operator_pins: { count: (plan.policy?.operator_pins ?? []).length, digest: pinsDigest(plan.policy?.operator_pins ?? []), values: plan.policy?.operator_pins ?? [] },
      issue_index: plan.issues.map(entry => ({ number: entry.number, repo: itemRepository(plan, entry) ?? plan.repo ?? null, url: entry.url, verdict: entry.verdict, pr: entry.pr ?? null })),
      merge_queue: plan.merge_queue ?? missing('plan.json merge_queue', 'no merge queue recorded') },
    lanes: lanes.length,
    undispatched: result.undispatched.map(entry => entry.lane),
    blocked: result.blockers.map(entry => ({ lane: entry.lane, reason: entry.reason })),
    pending_decisions: built.reduce((total, entry) => total + (entry.checkpoint?.pending_decisions.length ?? 0), 0),
    attention: [...built.flatMap(entry => (entry.checkpoint?.conditions ?? []).map(item => ({ lane: entry.lane, kind: item.kind }))),
      ...result.blockers.filter(entry => !built.some(item => item.lane === entry.lane && item.checkpoint)).map(entry => ({ lane: entry.lane, kind: 'resume-blocked' }))],
    next: built.map(entry => ({ lane: entry.lane, action: entry.checkpoint?.next.action ?? 'unknown' })),
    missing: Object.entries(MISSING).map(([field, reason]) => missing(field, reason)),
  }
  // Use the same terminal eligibility predicate as run-record prune; dry-run
  // does not acquire locks, retire pointers, or reconcile reservations.
  result.terminal_pointers = execFileSync('bash', [join(assets, 'dev-flow-monitor.sh'), 'prune', '--dry-run', '--repo-root', repoRoot],
    { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
  // A promoted pull request is watched under the registry of the other lanes.
  if (registryRevision !== null) specs.push(...unpinned)
  if (result.blockers.length === 0 && specs.length > 0) {
    const deadline = deadlines.sort().at(-1) ?? '1970-01-01T00:00:00Z'
    result.watcher = { executable: join(assets, 'lane-watch.sh'), argv: ['--registry',
      join(repoRoot, 'agent-registry.json'), '--registry-revision', registryRevision, '--state-file',
      join(root, 'slates', slate, 'lane-watch.state'), ...statusArgs, deadline, ...specs] }
  }
  // An open pull request of an ended run or a reactivated lane that no spec follows is named: all without a command, else those without a spec.
  const reason = result.watcher ? null : result.blockers.length > 0 ? 'the watcher command is withheld while a lane is blocked' : 'no lane names a pinned registry revision, so there is no watcher command'
  result.unwatched = [...contexts.filter(({ run }) => run.pr && run.outcome !== null).map(({ lane, run, summary }) => ({ lane: lane.lane, pr: run.pr, issue: summary.issue, state: summary.facts.pr_state })),
    ...result.undispatched.filter(entry => entry.reactivated).map(entry => ({ lane: entry.lane, pr: entry.plan_pr, issue: entry.issue, state: entry.pr_state }))]
    .filter(entry => !afterEnd(entry.state)).map(({ lane, pr, issue }) => ({ lane, pr, reason: usable(pr, issue) ? reason : NO_ADDRESS })).filter(entry => entry.reason !== null)
  console.log(JSON.stringify(result, null, 2))
  if (result.blockers.length > 0) process.exitCode = 1
}
try { main() } catch (error) {
  console.error(`resume-slate: ${error.message}`)
  process.exitCode = 1
}
