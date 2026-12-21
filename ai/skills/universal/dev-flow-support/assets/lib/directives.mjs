// directives.mjs — the one reader of run.json `directives[]`, the durable
// record of an attributable human workflow instruction (harmon-devkit#1008).
//
// A directive is how a maintainer's "stop challenge here", "skip review",
// "move straight to review", "authorize one more round" or "cancel this run"
// outlives the conversation it was given in. run-record.mjs `directive`
// persists it before the authorized transition begins; every later reader —
// the writer's transition/receipt/override paths, the schema validator, the
// exit engine, resume-slate and the renderer — replays the same array through
// this module, so none of them can reconstruct the default workflow over an
// instruction that ended it.
//
// Invariants (each one has a regression test in test-directives.sh):
//   - Append-only and hash-chained: seq/prev_digest/digest exactly as
//     pr_bindings[] and outcome_transitions[] (validate-result-schemas.mjs
//     CHAIN_CONTENT_FIELDS). An entry is never edited or removed.
//   - Bound to a position, not a clock: `transition_index` names the
//     stage_transitions entry that was open when the directive was recorded,
//     and the directive governs every transition after it. Same-second
//     timestamps can never reorder a directive and a transition.
//   - Terminal: a stage in `ended_stages` cannot be entered again until a
//     NEWER directive names it as its destination (`to_stage`). The default
//     flow never reopens it, however many turns or compactions later.
//   - Only confidence stages (challenge, review) can be ended. verify,
//     security and integration are deterministic gates; a directive is never
//     permission to bypass one, and never permission to merge or release.
//   - A destination is binding until reached: while `to_stage` is pending,
//     the run may enter only the destination itself or a not-ended stage
//     that lies before it on the lifecycle (the fix path to it).
//   - Only an order the run can carry out is persisted: the destination must
//     be reachable from the open stage over the actual lifecycle edges
//     (dev-flow-exit.mjs isAllowedStageEdge, with the implement ->
//     integration first-entry restriction), entering only stages the rule
//     above admits. verify -> implement, for one, has no such route — no
//     review or security is manufactured to make one — so it is refused
//     before persistence with the destinations that are reachable.
//   - cancel-workflow is final: nothing is entered after it, and the run may
//     end only as abandoned.
//   - Latest wins between conflicting directives, but ending is sticky: a
//     newer directive with a different destination replaces the pending
//     destination without reopening anything it did not name.
//   - Epochs: an explicit redirect into a confidence stage the run has
//     already entered opens a new epoch of that stage; a default-flow
//     re-entry (the implement -> verify fix loop) continues the current one.
//     Rounds keep their run-wide numbering and cap semantics
//     (lib/cap-authorizations.mjs stays the only cap authority); the epoch
//     only records where a human-authorized reopen began.
//
// Pure functions over plain values; no I/O. The lifecycle edges are
// imported, never restated.

import { isAllowedStageEdge } from '../dev-flow-exit.mjs'

export const DIRECTIVE_KINDS = Object.freeze(['stop-stage', 'skip-stage', 'move-to-stage', 'extend-cap', 'cancel-workflow'])
export const ENDABLE_STAGES = Object.freeze(['challenge', 'review'])
export const DESTINATION_STAGES = Object.freeze(['implement', 'verify', 'challenge', 'review', 'security', 'integration'])
export const RUN_STAGES = Object.freeze(['kickoff', 'claim', 'explore', 'plan', 'implement', 'verify', 'challenge', 'review', 'security', 'integration'])
// The content a chain digest authenticates (everything but seq/prev_digest/digest).
export const DIRECTIVE_CONTENT_FIELDS = Object.freeze([
  'kind', 'actor', 'instruction', 'source', 'at', 'head', 'transition_index',
  'from_stage', 'to_stage', 'ended_stages', 'cap', 'carried_findings', 'carry_requested',
])

const ORDER = Object.fromEntries(RUN_STAGES.map((stage, index) => [stage, index]))
const TIMESTAMP = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z$/
const FINDING = /^(challenge|review)-r([1-9][0-9]*)-[a-z0-9-]+-[1-9][0-9]*$/
const PRIORITIES = new Set(['P0', 'P1', 'P2', 'P3'])
const nonBlank = (value) => typeof value === 'string' && /\S/.test(value)
const confidence = (stage) => ENDABLE_STAGES.includes(stage)

export function directiveLabel(directive) {
  return `directive #${directive.seq} (${directive.kind} by ${directive.actor})`
}

// Per-entry rules the JSON Schema subset cannot express (kind-dependent
// fields and their relationships). Returns error strings, never throws.
export function directiveShapeErrors(directive, location = 'directive') {
  const errors = []
  if (directive === null || typeof directive !== 'object' || Array.isArray(directive)) return [`${location}: must be an object`]
  const { kind, to_stage: to, from_stage: from, ended_stages: ended, cap } = directive
  if (!DIRECTIVE_KINDS.includes(kind)) errors.push(`${location}.kind: must be one of ${DIRECTIVE_KINDS.join(', ')}`)
  for (const field of ['actor', 'instruction', 'source']) {
    if (!nonBlank(directive[field])) errors.push(`${location}.${field}: required (non-blank)`)
  }
  if (typeof directive.at !== 'string' || !TIMESTAMP.test(directive.at)) errors.push(`${location}.at: must be a UTC timestamp`)
  if (typeof directive.head !== 'string' || !/^[0-9a-f]{40}$/.test(directive.head)) errors.push(`${location}.head: must be a 40-hex SHA`)
  if (!Number.isSafeInteger(directive.transition_index) || directive.transition_index < 0) errors.push(`${location}.transition_index: must be a non-negative integer`)
  if (!RUN_STAGES.includes(from)) errors.push(`${location}.from_stage: must be a run stage`)
  if (!Array.isArray(ended) || ended.some((stage) => !ENDABLE_STAGES.includes(stage)) || new Set(ended).size !== ended.length) {
    errors.push(`${location}.ended_stages: must list distinct confidence stages (${ENDABLE_STAGES.join(', ')}) only — a deterministic gate is never ended by a directive`)
  }
  const endedList = Array.isArray(ended) ? ended : []
  if (to !== null && !DESTINATION_STAGES.includes(to)) errors.push(`${location}.to_stage: must be null or one of ${DESTINATION_STAGES.join(', ')}`)
  if (to !== null && endedList.includes(to)) errors.push(`${location}.to_stage: a directive cannot end its own destination ${to}`)
  const needsDestination = ['stop-stage', 'skip-stage', 'move-to-stage'].includes(kind)
  if (needsDestination && to === null) errors.push(`${location}.to_stage: required for ${kind}`)
  if (!needsDestination && to !== null) errors.push(`${location}.to_stage: must be null for ${kind}`)
  if (kind === 'stop-stage' && !endedList.includes(from)) errors.push(`${location}.ended_stages: stop-stage ends the open stage ${from}`)
  if (kind === 'skip-stage' && (endedList.length === 0 || endedList.includes(from))) {
    errors.push(`${location}.ended_stages: skip-stage ends one or more stages other than the open stage (use stop-stage for the open stage)`)
  }
  if (to !== null && to === from) errors.push(`${location}.to_stage: names the open stage ${from} as its destination — a destination is a stage to move to`)
  if (['extend-cap', 'cancel-workflow'].includes(kind) && endedList.length > 0) errors.push(`${location}.ended_stages: must be empty for ${kind}`)
  if (kind === 'extend-cap') {
    if (cap === null || typeof cap !== 'object' || !['challenge', 'review', 'integration'].includes(cap.stage) ||
        !Number.isSafeInteger(cap.round) || cap.round < 1) {
      errors.push(`${location}.cap: extend-cap requires {stage: challenge|review|integration, round >= 1}`)
    }
  } else if (cap !== null) errors.push(`${location}.cap: must be null for ${kind}`)
  // The explicitly requested carries: unique, and each one actually carried.
  if (directive.carry_requested !== undefined) {
    const carriedIds = new Set(Array.isArray(directive.carried_findings) ? directive.carried_findings.map((entry) => entry?.finding_id) : [])
    if (!Array.isArray(directive.carry_requested) || new Set(directive.carry_requested).size !== directive.carry_requested.length ||
        directive.carry_requested.some((id) => !carriedIds.has(id))) {
      errors.push(`${location}.carry_requested: must list distinct finding ids, each also in carried_findings`)
    }
  }
  if (!Array.isArray(directive.carried_findings)) {
    errors.push(`${location}.carried_findings: must be an array`)
  } else {
    const seen = new Set()
    for (const [index, entry] of directive.carried_findings.entries()) {
      const id = entry?.finding_id
      const match = typeof id === 'string' ? FINDING.exec(id) : null
      // Exactly one priority: the one its round adjudicated, or — for a
      // finding received in a round another finder's exhaustion left
      // unadjudicatable — the one its finder reported. Never both.
      const priorities = ['adjudicated_priority', 'reported_priority'].filter((field) => entry?.[field] !== undefined)
      if (!match || priorities.length !== 1 || !PRIORITIES.has(entry[priorities[0]])) {
        errors.push(`${location}.carried_findings[${index}]: needs a challenge/review finding_id and exactly one of adjudicated_priority or reported_priority`)
        continue
      }
      if (seen.has(id)) errors.push(`${location}.carried_findings[${index}]: ${id} is carried twice`)
      seen.add(id)
      if (!endedList.includes(match[1])) {
        errors.push(`${location}.carried_findings[${index}]: ${id} belongs to ${match[1]}, which this directive does not end`)
      }
    }
  }
  return errors
}

// confidenceStagesBefore — the confidence stages a run directed to `target`
// passes on its way there: those before it on the lifecycle. A destination at
// or before a stage (implement, verify, the stage itself) is the fix path back
// through it, which passes nothing.
export function confidenceStagesBefore(target) {
  return ENDABLE_STAGES.filter((stage) => ORDER[stage] < ORDER[target])
}

// The pending-destination entry rule: the destination itself, or a not-ended
// stage before it on the lifecycle.
function admitsToward(target, ended, stage) {
  return stage === target || (ORDER[stage] < ORDER[target] && !ended.has(stage))
}

// routeExists — whether `target` can be reached from `from` over the actual
// lifecycle edges, entering only stages admitsToward allows and honoring the
// implement -> integration first-entry restriction. A plain reachability
// check over the existing predicates, not a new routing policy.
function routeExists(from, target, ended, visitedIntegration) {
  const seen = new Set()
  const queue = [[from, visitedIntegration]]
  while (queue.length > 0) {
    const [stage, visited] = queue.shift()
    for (const next of RUN_STAGES) {
      if (!isAllowedStageEdge(stage, next) || !admitsToward(target, ended, next)) continue
      if (stage === 'implement' && next === 'integration' && !visited) continue
      if (next === target) return true
      const key = `${next}:${visited}`
      if (seen.has(key)) continue
      seen.add(key)
      queue.push([next, visited])
    }
  }
  return false
}

// destinationRefusal — why the run in `state` cannot carry out an order to
// `target` (after the directive's own ending/reopening is applied), with the
// destinations it can reach; null when a legal route exists.
function destinationRefusal(state, from, target) {
  const visited = state.entered.has('integration')
  if (routeExists(from, target, state.ended, visited)) return null
  const reachable = DESTINATION_STAGES.filter((stage) => stage !== from && !state.ended.has(stage) && routeExists(from, stage, state.ended, visited))
  return `no legal route from ${from} to ${target}: ${from} can enter only ${RUN_STAGES.filter((next) => isAllowedStageEdge(from, next)).join(', ')}, ` +
    `and the run may not detour through a stage past ${target} to reach it. Record this directive from a stage that can reach ${target}, ` +
    `or name a destination reachable from ${from}: ${reachable.join(', ') || 'none'}`
}

function initialState() {
  return {
    ended: new Map(), // stage -> directive that ended it (still in force)
    everEnded: new Map(), // stage -> first directive that ended it (history)
    reopen: new Map(), // stage -> directive whose redirect opens its next epoch
    pending: null, // directive whose destination has not been entered yet
    cancelled: null,
    entered: new Set(),
    epochs: {}, // stage -> {number, start} (start = invocations before the epoch)
    latest: null,
  }
}

// Why entering `stage` from `state` is refused, or null when it is allowed.
function entryRefusal(state, stage) {
  if (state.cancelled) return `the workflow was cancelled by ${directiveLabel(state.cancelled)}; no stage is entered after it`
  const ended = state.ended.get(stage)
  if (ended) {
    return `stage ${stage} was ended by ${directiveLabel(ended)}; re-entering it needs a newer directive that names ${stage} as its destination`
  }
  const pending = state.pending
  if (pending && stage !== pending.to_stage && !(ORDER[stage] < ORDER[pending.to_stage])) {
    return `${directiveLabel(pending)} directs the run to ${pending.to_stage}; ${stage} is not on the way there`
  }
  return null
}

function enter(state, stage, invocations) {
  let epoch = null
  if (confidence(stage)) {
    const current = state.epochs[stage]
    if (!current) state.epochs[stage] = { number: 1, start: invocations }
    else if (state.reopen.has(stage)) state.epochs[stage] = { number: current.number + 1, start: invocations }
    state.reopen.delete(stage)
    const { number, start } = state.epochs[stage]
    epoch = { number, round: invocations - start + 1, invocations }
  }
  if (state.pending && state.pending.to_stage === stage) state.pending = null
  state.entered.add(stage)
  return epoch
}

function apply(state, directive) {
  state.latest = directive
  if (directive.kind === 'cancel-workflow') {
    state.cancelled = directive
    state.pending = null
    return
  }
  for (const stage of directive.ended_stages ?? []) {
    state.ended.set(stage, directive)
    if (!state.everEnded.has(stage)) state.everEnded.set(stage, directive)
    state.reopen.delete(stage)
  }
  const to = directive.to_stage
  if (to !== null && to !== undefined) {
    state.ended.delete(to)
    if (confidence(to) && state.entered.has(to)) state.reopen.set(to, directive)
    state.pending = directive
  }
}

// replayDirectives(run) — walk stage_transitions and directives[] together.
// `invocationsAt(index, stage)` supplies the confidence-stage round count
// before entry `index` (the writer reads receipts; the validator trusts each
// recorded epoch). Returns { state, errors, epochs } where epochs[i] is the
// expected epoch for stage_transitions[i] (null for non-confidence stages).
export function replayDirectives(run, { invocationsAt = (index) => recordedInvocations(run, index) } = {}) {
  const errors = []
  const state = initialState()
  const transitions = Array.isArray(run?.stage_transitions) ? run.stage_transitions : []
  const directives = Array.isArray(run?.directives) ? run.directives : []
  const epochs = []
  let previous = null
  for (const [index, directive] of directives.entries()) {
    const location = `directives[${index}]`
    errors.push(...directiveShapeErrors(directive, location))
    if (directive?.seq !== index) errors.push(`${location}.seq: expected ${index}`)
    if (!Number.isSafeInteger(directive?.transition_index) || directive.transition_index >= transitions.length) {
      errors.push(`${location}.transition_index: names no stage_transitions entry`)
    } else if (previous && directive.transition_index < previous.transition_index) {
      errors.push(`${location}.transition_index: precedes the previous directive's — directives are append-only`)
    }
    if (previous && typeof directive?.at === 'string' && typeof previous.at === 'string' && Date.parse(directive.at) < Date.parse(previous.at)) {
      errors.push(`${location}.at: precedes the previous directive's`)
    }
    previous = directive
  }
  if (errors.length > 0) return { state, errors, epochs }
  let next = 0
  for (const [index, transition] of transitions.entries()) {
    if (index > 0) {
      const refusal = entryRefusal(state, transition.stage)
      if (refusal) errors.push(`stage_transitions[${index}].stage: ${refusal}`)
    }
    epochs.push(enter(state, transition.stage, confidence(transition.stage) ? invocationsAt(index, transition.stage) : 0))
    while (next < directives.length && directives[next].transition_index === index) {
      const directive = directives[next]
      const location = `directives[${next}]`
      if (state.cancelled) errors.push(`${location}: no directive follows ${directiveLabel(state.cancelled)}`)
      if (directive.from_stage !== transition.stage) {
        errors.push(`${location}.from_stage: ${directive.from_stage} is not stage_transitions[${index}].stage (${transition.stage}), the stage open when it was recorded`)
      }
      if (Date.parse(directive.at) < Date.parse(transition.entered_at)) {
        errors.push(`${location}.at: precedes stage_transitions[${index}].entered_at — it was recorded while that stage was open`)
      }
      const following = transitions[index + 1]
      if (following && Date.parse(directive.at) > Date.parse(following.entered_at)) {
        errors.push(`${location}.at: follows stage_transitions[${index + 1}].entered_at — a directive is persisted before the transition it authorizes`)
      }
      apply(state, directive)
      if (state.pending === directive) {
        const refusal = destinationRefusal(state, transition.stage, directive.to_stage)
        if (refusal) errors.push(`${location}.to_stage: ${refusal}`)
      }
      next += 1
    }
  }
  return { state, errors, epochs }
}

// Invocations recorded on an entry's own epoch (validator side). An entry
// without an epoch (a record written before #1008) inherits the start of its
// epoch, which keeps its round at 1 and checks nothing it cannot know.
function recordedInvocations(run, index) {
  const epoch = run?.stage_transitions?.[index]?.epoch
  return Number.isSafeInteger(epoch?.invocations) ? epoch.invocations : 0
}

// directiveState(run) — the current, replayed view every reader acts on.
export function directiveState(run) {
  const { state, errors } = replayDirectives(run)
  if (errors.length > 0) {
    const error = new Error(`run.json directives[] are inconsistent: ${errors[0]}`)
    error.errors = errors
    throw error
  }
  return state
}

// The JSON projection `run-record.mjs directive-state` prints and resume reads.
export function directiveSummary(run) {
  const state = directiveState(run)
  const ref = (directive) => directive ? {
    seq: directive.seq, kind: directive.kind, actor: directive.actor, at: directive.at, head: directive.head,
    from_stage: directive.from_stage, to_stage: directive.to_stage,
  } : null
  return {
    directives: Array.isArray(run?.directives) ? run.directives.length : 0,
    latest: ref(state.latest),
    cancelled: ref(state.cancelled),
    pending_destination: state.pending ? { stage: state.pending.to_stage, directive: ref(state.pending) } : null,
    ended_stages: Object.fromEntries([...state.ended].map(([stage, directive]) => [stage, ref(directive)])),
    reopened_stages: Object.fromEntries([...state.reopen].map(([stage, directive]) => [stage, ref(directive)])),
    epochs: Object.fromEntries(Object.entries(state.epochs).map(([stage, { number }]) => [stage, number])),
    carried_findings: carriedFindings(run).map(({ finding_id, adjudicated_priority, reported_priority, directive }) =>
      ({ finding_id, adjudicated_priority, reported_priority, directive: directive.seq })),
  }
}

// The refusal for recording `directive` (content without seq/digest) on `run`
// as its next entry, or null: its destination must be reachable.
export function directiveRouteRefusal(run, directive) {
  if (directive.to_stage === null || directive.to_stage === undefined) return null
  const state = directiveState(run)
  apply(state, directive)
  return destinationRefusal(state, directive.from_stage, directive.to_stage)
}

// The refusal for appending a transition into `stage`, or null.
export function transitionRefusal(run, stage) {
  return entryRefusal(directiveState(run), stage)
}

// The epoch a new transition into `stage` records, given the stage's
// run-wide invocation count so far. Null for a non-confidence stage.
export function nextEpoch(run, stage, invocations) {
  const state = directiveState(run)
  if (!confidence(stage)) return null
  return enter(state, stage, invocations)
}

// True when `stage` cannot be worked now: ended (and not reopened), or the
// workflow was cancelled. Receipts, upward overrides and the exit engine's
// dispatch verdicts all refuse on it.
export function stageClosedBy(run, stage) {
  const state = directiveState(run)
  return state.cancelled ?? state.ended.get(stage) ?? null
}

// offRouteDirective — the pending directive that routes the run away from
// `stage`, or null: new work in a stage is permissible only where the run may
// enter it on its way to the destination (admitsToward — the same rule a
// transition is held to), so a pending `implement` stops review rounds while
// a pending `security` permits them. Checked after stageClosedBy, whose
// diagnostics come first.
export function offRouteDirective(run, stage) {
  const { pending, ended } = directiveState(run)
  return pending && !admitsToward(pending.to_stage, ended, stage) ? pending : null
}

// The refusal reason for new work in a stage a pending directive routes the
// run away from — shared by every dispatch surface.
export function offRouteReason(directive, stage) {
  return `${directiveLabel(directive)} directs the run to ${directive.to_stage}; no further ${stage} work is dispatched on the way there`
}

// epochBoundary — the stage's run-wide round count before its current epoch
// opened (the recorded epoch's `invocations - (round - 1)`); 0 for epoch 1 or
// a record without epochs. The exit engine's current-epoch view and the
// writer's admission both read this one boundary.
export function epochBoundary(run, stage) {
  const latest = [...(run?.stage_transitions ?? [])].reverse().find((t) => t?.stage === stage && t.epoch)?.epoch ?? null
  return latest && latest.number > 1 ? Math.max(0, latest.invocations - (latest.round - 1)) : 0
}

// A stage's round evidence from the run record: the slots each round
// received a pass for, and the slots each round recorded as failed.
function roundEvidence(run, stage) {
  const pattern = new RegExp(`^${stage}-r([1-9][0-9]*)-(.+)$`)
  const add = (map, round, slot) => map.set(round, new Set([...(map.get(round) ?? []), slot]))
  const received = new Map()
  for (const receipt of run?.receipts ?? []) {
    const match = receipt?.kind === 'pass' ? pattern.exec(receipt.file ?? '') : null
    if (match) add(received, Number(match[1]), match[2])
  }
  const failed = new Map()
  for (const failure of run?.slot_failures ?? []) if (failure?.stage === stage) add(failed, failure.round, failure.slot)
  return { received, failed }
}

// THE exhaustion predicate: a round never adjudicated whose configured slots
// (there must be some) are each covered exactly once — a received pass or a
// recorded failure, never both — with at least one configured slot failed.
// A failure for an unconfigured slot proves nothing, and a slot that both
// passed and failed is a contradiction, not an exhaustion. Such a round can
// never be adjudicated, and it is never pending.
function isExhaustedRound({ received, failed }, adjudicated, slots, round) {
  if (adjudicated.has(round) || slots.length === 0) return false
  const passed = received.get(round) ?? new Set()
  const failedSlots = failed.get(round) ?? new Set()
  return slots.some((slot) => failedSlots.has(slot)) &&
    slots.every((slot) => passed.has(slot) !== failedSlots.has(slot))
}

// roundExhausted — the predicate above for one round of `stage`, for the
// writer's carry (a never-adjudicatable round's findings are carried).
export function roundExhausted(run, stage, adjudicatedRounds, slots, round) {
  return isExhaustedRound(roundEvidence(run, stage), new Set(adjudicatedRounds), slots, round)
}

// exhaustedRounds — every round of `stage` the record proves exhausted (the
// predicate above), for a reader that must account for an unadjudicatable
// round as present (the renderer's over-cap continuity).
export function exhaustedRounds(run, stage, adjudicatedRounds, slots) {
  const evidence = roundEvidence(run, stage)
  const adjudicated = new Set(adjudicatedRounds)
  return [...evidence.failed.keys()].filter((round) => isExhaustedRound(evidence, adjudicated, slots, round)).sort((a, b) => a - b)
}

// nextConfidenceRound — THE round-boundary invariant every admitting consumer
// shares (harmon-devkit#1008 challenge round 4). Over a stage's evidenced
// rounds (adjudicated, receipted, or recorded as a slot failure), with its
// configured `slots`:
//   - the highest round still collecting (neither adjudicated nor exhausted)
//     is the round admitted — no work is skipped;
//   - after an adjudicated round, the next round is admitted;
//   - a round exhausted by recorded slot failures (every slot receipted or
//     failed, never adjudicatable) ends its epoch: no later round is admitted
//     until a directive reopens the stage, after which the next round is;
//   - every round is numbered run-wide, so a ceiling stays run-wide and an
//     old round's receipt can never satisfy a new epoch.
// Returns { next } (a round number), with `pending` set when that round has
// started — a receipted pass or a recorded slot failure — and is neither
// adjudicated nor exhausted; or { next: null, exhausted }.
// No epoch boundary may be placed above a pending round: the engine would
// exclude it while this rule still admitted it (the writer's directive check).
export function nextConfidenceRound(run, stage, adjudicatedRounds, slots) {
  const evidence = roundEvidence(run, stage)
  const { received, failed } = evidence
  const adjudicated = new Set(adjudicatedRounds)
  // Rounds are contiguous: start at the round still collecting, or the one
  // after the highest adjudicated one. A slot failure closes only that round
  // (and, in an earlier epoch, each next one in turn); a failure recorded for
  // a round further ahead is no evidence and never skips work.
  const base = Math.max(0, ...received.keys(), ...adjudicated)
  const isExhausted = (round) => isExhaustedRound(evidence, adjudicated, slots, round)
  const boundary = epochBoundary(run, stage)
  let round = base > 0 && !adjudicated.has(base) ? base : base + 1
  while (isExhausted(round)) {
    if (round > boundary) return { next: null, exhausted: round }
    round += 1
  }
  const started = received.has(round) || failed.has(round)
  return { next: round, ...(started && !adjudicated.has(round) ? { pending: round } : {}) }
}

// carriedPriorityLabel — the one rendering of a carried finding's priority:
// its adjudicated priority, or its finder's reported priority marked as never
// adjudicated. Every summary and the deferred findings print this.
export function carriedPriorityLabel(entry) {
  return entry.adjudicated_priority ?? `${entry.reported_priority}, unadjudicated partial round`
}

// Every finding carried by a directive, in directive order, first carry wins.
export function carriedFindings(run) {
  const seen = new Map()
  for (const directive of Array.isArray(run?.directives) ? run.directives : []) {
    for (const entry of directive?.carried_findings ?? []) {
      if (!seen.has(entry.finding_id)) seen.set(entry.finding_id, { ...entry, directive })
    }
  }
  return [...seen.values()]
}

// The epoch fields recorded on stage_transitions entries must agree with the
// replay: the number exactly, a new epoch starts at round 1, and within one
// epoch round and invocations advance together.
export function epochErrors(run) {
  const { errors: replayErrors, epochs } = replayDirectives(run)
  if (replayErrors.length > 0) return []
  const errors = []
  const lastByStage = {}
  for (const [index, transition] of (run.stage_transitions ?? []).entries()) {
    const recorded = transition.epoch
    if (recorded === undefined) continue
    const location = `stage_transitions[${index}].epoch`
    if (!confidence(transition.stage)) {
      errors.push(`${location}: is recorded only on a challenge or review transition`)
      continue
    }
    const expected = epochs[index]
    if (recorded.number !== expected.number) {
      errors.push(`${location}.number: ${recorded.number} disagrees with the directive replay (${expected.number}) — a new epoch opens only on a directive that redirects into the stage`)
    }
    const prior = lastByStage[transition.stage]
    if (prior && recorded.invocations < prior.invocations) errors.push(`${location}.invocations: decreases from ${prior.invocations}`)
    if (recorded.number === 1) {
      // Nothing precedes epoch 1, so its round is always invocations + 1 —
      // including the first stamped entry after legacy (epochless) entries
      // of the same stage that a record written before #1008 carries.
      if (recorded.round !== recorded.invocations + 1) {
        errors.push(`${location}.round: epoch 1 starts at invocation 0, so round ${recorded.round} must be invocations + 1 (${recorded.invocations + 1})`)
      }
    } else if (!prior || prior.number !== recorded.number) {
      // A later epoch opens on a directive, which only the #1008 writer
      // records, so its first entry is always stamped and starts at round 1.
      if (recorded.round !== 1) errors.push(`${location}.round: an epoch's first entry starts at round 1`)
    } else if (recorded.round - recorded.invocations !== prior.round - prior.invocations) {
      errors.push(`${location}.round: within epoch ${recorded.number} the round advances with invocations`)
    }
    lastByStage[transition.stage] = recorded
  }
  return errors
}

// The open findings a directive ending `stage` must carry: the stage's latest
// adjudicated round's P0/P1 entries whose remedy no further round of this
// stage will verify (fix/restructure/delete), plus any P0/P1 it deferred.
// decline/file/split are already terminal answers.
export function openFindingsForStage(adjudications, stage) {
  const rounds = adjudications.filter((doc) => doc?.stage === stage && Number.isSafeInteger(doc.round))
  if (rounds.length === 0) return []
  const latest = rounds.reduce((a, b) => (b.round > a.round ? b : a))
  return (latest.adjudications ?? [])
    .filter((entry) => ['P0', 'P1'].includes(entry.adjudicated_priority) && !['decline', 'file', 'split'].includes(entry.disposition))
    .map((entry) => ({ finding_id: entry.finding_id, adjudicated_priority: entry.adjudicated_priority }))
}
