// Immutable, owner-recorded authority for an integration review cycle.
//
// The checker state in a worktree belongs to the integrator.  It is useful for
// polling, but it cannot say which PR head a review request was made for.  The
// run owner snapshots reserve/carry immediately and a reconstructed attachment
// only after polling reaches a terminal or retry observation, retaining that
// snapshot through run-record.mjs's existing ruling mechanism.
// Receipt admission consumes only those snapshots as cycle authority.
import { createHash } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { existsSync, readFileSync, realpathSync, readdirSync, writeFileSync } from 'node:fs'
import { join, normalize, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

import { terminalReviewHistory } from './checker-cycle-history.mjs'

export const AUTHORITY_NOTE_PREFIX = 'integration-review-authority v1'
export const RETAINED_TERMINAL_SETTLEMENT = 'retained-terminal-review'
const SHA = /^[0-9a-f]{64}$/
const SHA40 = /^[0-9a-f]{40}$/
const RES_ID = /^[0-9a-f]{32}$/
const POSITIVE = /^[1-9][0-9]*$/

export function digestBytes(bytes) {
  return createHash('sha256').update(bytes).digest('hex')
}

export function authorityNote(kind, digest) {
  return `${AUTHORITY_NOTE_PREFIX} ${kind} sha256=${digest}`
}

function readJson(path) {
  return parseJson(readFileSync(path))
}

function parseJson(bytes) {
  try { return JSON.parse(bytes.toString('utf8')) } catch { return null }
}

function validState(state) {
  return state && typeof state === 'object' &&
    typeof state.repo === 'string' && state.repo.length > 0 &&
    Number.isSafeInteger(state.pr) && state.pr > 0 &&
    SHA40.test(state.head ?? '') &&
    Number.isSafeInteger(state.charged_cycles) && state.charged_cycles >= 0 &&
    Number.isSafeInteger(state.exempt_cycles) && state.exempt_cycles >= 0 &&
    Number.isSafeInteger(state.attempt) && state.attempt >= 1
}

function isCodexReviewCommentState(state) {
  return (state?.finder?.slug ?? 'codex-cloud') === 'codex-cloud' &&
    (state?.finder?.trigger_mechanism ?? 'review-comment') === 'review-comment' &&
    (state?.finder?.trigger_body ?? '@codex review') === '@codex review'
}

export function isCleanTerminalCodexAttach(state) {
  return validState(state) && isCodexReviewCommentState(state) &&
    state.phase === 'attached' && POSITIVE.test(String(state.trigger_comment_id ?? '')) &&
    state.carry == null && state.quota_exhausted_at == null &&
    state.last_reviewed_head === state.head && state.last_reviewed_verdict === 'clean' &&
    state.charged_cycles + state.exempt_cycles >= 1 &&
    state.attempt === 1
}

function matchesPrBinding(record, state) {
  const binding = record?.pr_bindings?.at(-1)
  try {
    const url = new URL(binding?.url)
    const prMatches = record?.pr === undefined ||
      (Number(record.pr?.number) === Number(binding?.number) && record.pr?.url === binding?.url)
    return prMatches && Number(binding?.number) === Number(state?.pr) &&
      url.pathname.replace(/^\/+|\/+$/g, '').toLowerCase() === `${state?.repo}/pull/${state?.pr}`.toLowerCase()
  } catch {
    return false
  }
}

function sameReservationId(left, right) {
  if (left?.reservation_id == null) return right?.reservation_id == null
  return RES_ID.test(left.reservation_id) && right?.reservation_id === left.reservation_id
}

export function matchingReservesForAttach(prior, attachSnapshot) {
  return prior.filter((entry) => entry.kind === 'reserve' &&
    entry.authority.snapshot.run_id === attachSnapshot.run_id &&
    sameReservationId(entry.authority.snapshot, attachSnapshot) &&
    stable(reservationControls(entry.authority.snapshot)) === stable(reservationControls(attachSnapshot)))
}

// Non-recursive receipt check safe inside validateAuthority (which runs during
// retainedAuthorities -> checkerCycleHistory -> terminalReviewHistory).
export function hasAdmittedReceiptForCycle(record, snapshot, options) {
  if (!record || !options?.common || !options?.runId) return false
  const finder = snapshot?.finder?.slug ?? 'codex-cloud'
  const cycleOrdinal = Number(snapshot?.charged_cycles) + Number(snapshot?.exempt_cycles)
  if (!Number.isSafeInteger(cycleOrdinal) || cycleOrdinal < 1) return false
  if (finder === 'codex-cloud' && cycleOrdinal === 1 &&
      Array.isArray(record.checker_cycle_receipts) && record.checker_cycle_receipts.length > 0) {
    return true
  }
  const recordDir = join(options.common, 'dev-flow-v2', 'runs', options.runId)
  for (const entry of record.receipts ?? []) {
    if (entry?.kind !== 'pass' || !/^integration-r[1-9][0-9]*-integrator$/.test(entry.file ?? '')) continue
    const passFile = join(recordDir, 'passes', `${entry.file}.json`)
    if (!existsSync(passFile)) continue
    const pass = parseJson(readFileSync(passFile))
    if (pass?.run?.run_id !== record.run_id || pass.role !== 'integrator' || pass.status !== 'completed') continue
    const cycles = []
    if (pass.payload?.codex_cycle) cycles.push({ finder: 'codex-cloud', ...pass.payload.codex_cycle })
    for (const item of pass.payload?.finder_cycles ?? []) {
      if (item && typeof item === 'object') cycles.push(item)
    }
    if (cycles.some((cycle) => cycle.finder === finder && Number(cycle.cycle) === cycleOrdinal)) return true
  }
  return false
}

function authorityPath(common, runId, path, digest) {
  const runRoot = resolve(common, 'dev-flow-v2', 'runs', runId)
  const candidate = resolve(common, path)
  if (relative(runRoot, candidate).startsWith('..') || !candidate.startsWith(`${runRoot}/rulings/`)) return null
  if (!candidate.endsWith(`/rulings/${digest}`)) return null
  return candidate
}

// Owner authority captures share interventions[] with human touchpoints, so
// every reader that counts human touchpoints must skip them.
export function isAuthorityCapture(entry) {
  return entry?.kind === 'other' && typeof entry?.note === 'string' && entry.note.startsWith(`${AUTHORITY_NOTE_PREFIX} `)
}

// run-record.mjs appends a pre-cycle remediation admission to interventions[]
// as automatic audit metadata.  A note is that admission only in the exact
// writer shape, for this record's own run, and only while the record retains
// the admission it names on a remediation transition; anything else, including
// an exact-shape note whose admission the record does not retain, stays a human
// touchpoint.  retro-run-report.mjs carries an identical copy.
const ADMISSION_NOTE = /^pre-cycle-remediation-admission v1 sha256=([0-9a-f]{64}) \[ruling dev-flow-v2\/runs\/([^/\]\s]+)\/rulings\/\1 sha256=\1\]$/

export function isAdmissionCapture(entry, record) {
  const match = entry?.kind === 'other' && typeof entry?.note === 'string' ? ADMISSION_NOTE.exec(entry.note) : null
  return match !== null && match[2] === record?.run_id && Array.isArray(record?.stage_transitions) &&
    record.stage_transitions.some((transition) => transition?.remediation?.pre_cycle?.admission_digest === match[1])
}

// Machine bookkeeping in interventions[] that human-intervention metrics skip.
export function isAutomaticCapture(entry, record) {
  return isAuthorityCapture(entry) || isAdmissionCapture(entry, record)
}

// Intervention notes deliberately remain human-readable.  This parser owns the
// machine suffix so callers cannot turn arbitrary ruling prose into authority.
const NOTE = /^integration-review-authority v1 (reserve|attach|carry|settle) sha256=([0-9a-f]{64}) \[ruling ([^\]]+) sha256=([0-9a-f]{64})\]$/

export function retainedAuthorities(record, options) {
  const { common, runId } = options
  const entries = []
  for (const intervention of record?.interventions ?? []) {
    const note = intervention?.note ?? ''
    const match = NOTE.exec(note)
    if (!match) {
      if (typeof note === 'string' && note.startsWith(AUTHORITY_NOTE_PREFIX)) {
        throw new Error('recognized retained authority intervention is malformed')
      }
      continue
    }
    if (intervention.kind !== 'other') throw new Error('recognized retained authority intervention is not an owner capture')
    if (match[2] !== match[4]) throw new Error('recognized retained authority intervention digest is inconsistent')
    const file = authorityPath(common, runId, normalize(match[3]), match[2])
    if (!file) throw new Error('recognized retained authority has an invalid ruling path')
    if (!existsSync(file)) throw new Error('recognized retained authority ruling is missing')
    const bytes = readFileSync(file)
    if (digestBytes(bytes) !== match[2]) throw new Error('recognized retained authority ruling digest does not match its intervention')
    const authority = parseJson(bytes)
    if (authority?.schema !== 1 || authority?.kind !== match[1] || !validState(authority.snapshot)) {
      throw new Error('recognized retained authority ruling has an invalid schema or snapshot')
    }
    try {
      validateAuthority(authority, entries, record, options)
    } catch (error) {
      throw new Error(`recognized retained authority ruling is invalid: ${error.message}`)
    }
    entries.push({ kind: match[1], digest: match[2], authority, intervention })
  }
  return entries
}

export function authorityCoordinate(state) {
  return `${state.repo}#${state.pr}:${state.head}:${state.charged_cycles + state.exempt_cycles}:${state.attempt}:${finderIdentity(state)}`
}

export function authorityIdentity(authority) {
  const { kind, snapshot } = authority
  const parent = authority?.parent_authority_digest ?? ''
  // A parent digest selects an ambiguous retained authority; it is not part of
  // the immutable request being captured.  A request first captured while its
  // parent was unique must therefore remain the same request when a later
  // finder makes that parent ambiguous and the owner supplies its selector.
  // The coordinate already partitions named finders, and the trigger anchor
  // distinguishes review-comment requests within that partition.
  // A released, untriggered reservation refunds its cycle and attempt. Its
  // replacement is a distinct reservation even at those same coordinates.
  if (kind === 'reserve') return `${kind}:${authorityCoordinate(snapshot)}:${snapshot.reserved_at ?? ''}`
  if (kind === 'settle') {
    if (snapshot.settlement_kind === RETAINED_TERMINAL_SETTLEMENT) {
      return `${kind}:${RETAINED_TERMINAL_SETTLEMENT}:${authorityCoordinate(snapshot)}:${snapshot.trigger_comment_id ?? ''}:${snapshot.reserved_at ?? ''}`
    }
    return `${kind}:${authorityCoordinate(snapshot)}:${snapshot.reservation_id ?? ''}`
  }
  if (kind !== 'carry') return `${kind}:${authorityCoordinate(snapshot)}:${snapshot.trigger_comment_id ?? ''}`
  const carry = snapshot.carry ?? {}
  return `${kind}:${authorityCoordinate(snapshot)}:${carry.from_head ?? ''}:${carry.attests_head ?? ''}:${carry.generation ?? ''}:${parent}`
}

function stable(value) {
  if (value === null || typeof value !== 'object') return JSON.stringify(value)
  if (Array.isArray(value)) return `[${value.map(stable).join(',')}]`
  return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${stable(value[key])}`).join(',')}}`
}

// A finder slug is the immutable partition for one reviewer's authority
// history.  Full finder profiles remain in cycle/request controls, where they
// protect retry and carry from silently changing a reviewer's configuration.
// The null partition preserves the conservative legacy checker shape in
// immutable identities; live frontier selection uses its Codex chronology.
function finderIdentity(state) {
  const slug = state?.finder?.slug
  return typeof slug === 'string' && slug.length > 0 ? `finder:${slug}` : 'legacy:null'
}

// Legacy finder-null captures and named Codex captures belong to one ordered
// review history. Use this only for live frontier selection, never to rewrite
// immutable request identities or relax profile/control authentication.
function chronologyIdentity(state) {
  const identity = finderIdentity(state)
  return identity === 'legacy:null' ? 'finder:codex-cloud' : identity
}

// Epoch milliseconds of every request an earlier cycle of this finder's
// history already attached.  A request for `state` must be later than all of
// them, which keeps a clock-skew allowance from reaching a consumed request.
export function consumedRequestTimes(entries, state) {
  const coordinate = authorityCoordinate(state)
  const chronology = chronologyIdentity(state)
  return entries
    .filter((entry) => entry.kind === 'attach' && chronologyIdentity(entry.authority.snapshot) === chronology &&
      authorityCoordinate(entry.authority.snapshot) !== coordinate)
    .map((entry) => {
      const at = Date.parse(entry.authority.snapshot.requested_at ?? '')
      if (!Number.isFinite(at)) throw new Error('a retained attach authority has no request time')
      return at
    })
}

export function sameAuthoritySnapshot(left, right) {
  if (left?.kind === 'reserve' && right?.kind === 'reserve') {
    // The broker records this after reservation; it is not a changed request.
    const withoutIntent = (snapshot) => {
      if (!snapshot || typeof snapshot !== 'object') return snapshot
      const copy = { ...snapshot }
      delete copy.post_intent
      return copy
    }
    return stable(withoutIntent(left.snapshot)) === stable(withoutIntent(right.snapshot))
  }
  return stable(left?.snapshot) === stable(right?.snapshot)
}

// Attachment is produced by the canonical checker from this retained state.
// These fields identify the request control tuple after that transition.  The
// checker alone may change requires_full_window as it reconstructs the trigger.
function cycleIdentity(state) {
  return {
    repo: state?.repo,
    pr: state?.pr,
    head: state?.head,
    cycle: Number(state?.charged_cycles) + Number(state?.exempt_cycles),
    finder: state?.finder ?? null,
  }
}

// Mutable public-capture reports do not select a finder. They may locate one
// immutable retained parent by its cycle coordinates, but a coordinate shared
// by more than one finder is an ambiguity, never a reason to let the report's
// mutable finder pick one of them.
function cycleLocator(state) {
  return cycleIdentity(state)
}

function publicCycleLocator(state) {
  return {
    repo: state?.repo,
    pr: state?.pr,
    head: state?.head,
    cycle: Number(state?.charged_cycles) + Number(state?.exempt_cycles),
  }
}

// Request controls belong to an owner-created cycle, not the integrator's
// mutable checker file.  CI's charged/exempt split is deliberately absent:
// the canonical checker recomputes it from current CI evidence at admission.
function requestControls(state) {
  return {
    ...cycleIdentity(state),
    attempt: state?.attempt,
    first_trigger_comment_id: state?.first_trigger_comment_id ?? null,
    trigger_comment_id: state?.trigger_comment_id ?? null,
    requested_at: state?.requested_at ?? null,
    first_requested_at: state?.first_requested_at ?? null,
    timeout_min: state?.timeout_min ?? null,
  }
}

function reservationControls(state) {
  return {
    ...cycleIdentity(state),
    attempt: state?.attempt,
    reserved_at: state?.reserved_at ?? null,
    timeout_min: state?.timeout_min ?? null,
  }
}

// `retainedAuthorities` reconstructs the ordered immutable history for the
// caller-owned run. A live transition starts only from that history's latest
// entry; caller-controlled checker fields can describe it but cannot select a
// prior entry. Historical reads below are deliberately separate.
function currentAuthorityFrontier(prior, state) {
  if (state === undefined) {
    const identities = new Set(prior.map((entry) => chronologyIdentity(entry.authority.snapshot)))
    if (identities.size > 1) throw new Error('current authority frontier needs an immutable finder identity')
    return prior.at(-1) ?? null
  }
  return prior.filter((entry) => chronologyIdentity(entry.authority.snapshot) === chronologyIdentity(state)).at(-1) ?? null
}

function authorityFrontiers(prior) {
  const frontiers = new Map()
  for (const entry of prior) frontiers.set(chronologyIdentity(entry.authority.snapshot), entry)
  return [...frontiers.values()]
}

function uniquePublicParent(candidates, relation, parentDigest) {
  if (parentDigest !== undefined) {
    if (!SHA.test(parentDigest)) throw new Error(`${relation} selector is not an immutable authority digest`)
    const selected = candidates.filter((entry) => entry.digest === parentDigest)
    if (selected.length !== 1) throw new Error(`${relation} selector does not name a compatible retained authority`)
    return selected[0]
  }
  if (candidates.length > 1) {
    throw new Error(`${relation} is ambiguous across retained finder authorities`)
  }
  return candidates[0] ?? null
}

function samePublicCycle(left, right) {
  return stable(publicCycleLocator(left)) === stable(publicCycleLocator(right))
}

function matchingPublicReserve(prior, state, parentDigest) {
  const candidates = []
  for (const frontier of authorityFrontiers(prior)) {
    const snapshot = frontier.authority.snapshot
    if (!samePublicCycle(snapshot, state) || Number(snapshot.attempt) !== Number(state?.attempt)) continue
    if (frontier.kind === 'reserve') {
      candidates.push(frontier)
      continue
    }
    // A crash replay may observe the current attachment again. Its immutable
    // frontier, not any mutable trigger or finder field, identifies the one
    // reservation that began it.
    if (frontier.kind !== 'attach') continue
    const reserves = prior.filter((entry) => entry.kind === 'reserve' &&
      authorityCoordinate(entry.authority.snapshot) === authorityCoordinate(snapshot) &&
      (entry.authority.snapshot.reserved_at ?? null) === (snapshot.reserved_at ?? null))
    if (reserves.length === 1) candidates.push(reserves[0])
    else if (reserves.length > 1) {
      throw new Error('current retained attachment has ambiguous reserve authority')
    }
  }
  return uniquePublicParent(candidates, 'retained reservation parent', parentDigest)
}

function matchingPublicCycleOrigin(prior, state, parentDigest) {
  // Retry reservations are the current frontier for their finder, but the
  // selected first attachment remains the immutable origin they extend.
  const candidates = prior.filter((entry) =>
    entry.kind === 'attach' && Number(entry.authority.snapshot.attempt) === 1 &&
    samePublicCycle(entry.authority.snapshot, state))
  const origin = uniquePublicParent(candidates, 'retained first-request parent', parentDigest)
  return currentCycleOrigin(prior, origin)
}

function currentCycleOrigin(prior, origin) {
  if (!origin) return null
  // An immutable first request is historical context, never a way to revive a
  // cycle this finder has already advanced past. Select the frontier from the
  // origin's retained finder identity, not mutable capture input.
  const frontier = currentAuthorityFrontier(prior, origin.authority.snapshot)
  if (!frontier || frontier.kind === 'settle' || !samePublicCycle(frontier.authority.snapshot, origin.authority.snapshot)) {
    throw new Error('retained first-request parent is not this finder’s current cycle frontier')
  }
  return origin
}

function matchingPublicCarryPredecessor(prior, state, parentDigest) {
  const from = state?.carry?.from_head
  const candidates = authorityFrontiers(prior).filter((entry) => {
    if (!['attach', 'carry'].includes(entry.kind)) return false
    const snapshot = entry.authority.snapshot
    const attested = snapshot.carry?.attests_head ?? snapshot.head
    return attested === from && Number(snapshot.attempt) === Number(state?.attempt) &&
      samePublicCycle(snapshot, state)
  })
  return uniquePublicParent(candidates, 'retained carry predecessor', parentDigest)
}

function matchingReserve(prior, state) {
  const frontier = currentAuthorityFrontier(prior, state)
  if (frontier?.kind === 'reserve' &&
      authorityCoordinate(frontier.authority.snapshot) === authorityCoordinate(state)) {
    return frontier
  }
  // Re-observing the current attachment must replay its own retained
  // reservation without making a later attachment reachable. The current
  // frontier proves this is that attachment; only then may we read its
  // historical reservation control tuple.
  if (frontier?.kind !== 'attach' ||
      authorityCoordinate(frontier.authority.snapshot) !== authorityCoordinate(state) ||
      String(frontier.authority.snapshot.trigger_comment_id) !== String(state.trigger_comment_id)) return null
  const matches = prior.filter((entry) => entry.kind === 'reserve' &&
    authorityCoordinate(entry.authority.snapshot) === authorityCoordinate(state) &&
    (entry.authority.snapshot.reserved_at ?? null) === (state.reserved_at ?? null))
  return matches.length === 1 ? matches[0] : null
}

function matchingOriginAttach(prior, state) {
  // The first attachment remains immutable context for a retry after the
  // latest frontier advanced to its attempt-2 reservation. This is a
  // historical read, not selection for a new live transition.
  const matches = prior.filter((entry) => entry.kind === 'attach' &&
    Number(entry.authority.snapshot.attempt) === 1 &&
    stable(cycleLocator(entry.authority.snapshot)) === stable(cycleLocator(state)))
  return currentCycleOrigin(prior, matches.length === 1 ? matches[0] : null)
}

function matchingCarryPredecessor(prior, state) {
  const from = state?.carry?.from_head
  const frontier = currentAuthorityFrontier(prior, state)
  if (!frontier || !['attach', 'carry'].includes(frontier.kind)) return null
  const predecessor = frontier.authority.snapshot
  const attested = predecessor.carry?.attests_head ?? predecessor.head
  return attested === from &&
    Number(predecessor.attempt) === Number(state?.attempt) &&
    stable(cycleIdentity(predecessor)) === stable(cycleIdentity(state))
    ? frontier
    : null
}

function matchingCarryReplay(prior, state) {
  const wanted = state?.carry
  const frontier = currentAuthorityFrontier(prior, state)
  if (frontier?.kind !== 'carry') return null
  const retained = frontier.authority.snapshot
  return retained.carry?.from_head === wanted?.from_head &&
    retained.carry?.attests_head === wanted?.attests_head &&
    Number(retained.attempt) === Number(state?.attempt) &&
    stable(cycleIdentity(retained)) === stable(cycleIdentity(state)) &&
    stable(requestControls(retained)) === stable(requestControls(state))
    ? frontier
    : null
}

function matchingTerminalReceipt(record, snapshot, { common, runId }) {
  const binding = record?.pr_bindings?.at(-1)
  let bound = false
  try {
    const url = new URL(binding?.url)
    bound = Number(binding?.number) === Number(snapshot.pr) &&
      url.pathname.replace(/^\/+|\/+$/g, '') === `${snapshot.repo}/pull/${snapshot.pr}`
  } catch { /* an unbound receipt cannot authorize a carry */ }
  // The admitted receipt, not this immutable terminal observation, attests
  // that the cycle is now clean: findings may have been settled after capture.
  // The attachment still proves the original reviewed head and corroborated base.
  if (!bound || snapshot.last_reviewed_head !== snapshot.head ||
      !['clean', 'findings'].includes(snapshot.last_reviewed_verdict) ||
      !SHA40.test(snapshot.last_reviewed_base_sha ?? '')) return false
  const recordDir = join(common, 'dev-flow-v2', 'runs', runId)
  const matches = terminalReviewHistory(record, recordDir).filter((item) => {
    const finder = snapshot?.finder?.slug ?? 'codex-cloud'
    return item.head === snapshot.head && item.verdict === 'clean' && item.cycles.some((cycle) =>
      cycle.finder === finder && cycle.head === snapshot.head && cycle.exit_code === 0 &&
      Number(cycle.cycle) === snapshot.charged_cycles + snapshot.exempt_cycles &&
      Number(cycle.attempt) === Number(snapshot.attempt) &&
      String(cycle.trigger_comment_id) === String(snapshot.trigger_comment_id))
  })
  // Independent completed passes can corroborate exactly the same clean
  // cycle. They are evidence of the same immutable origin, not competing
  // origins; each item already passed the full binding above.
  return matches[0] ?? null
}

function hasOwnerTimeout(state) {
  return Number.isSafeInteger(state?.timeout_min) && state.timeout_min >= 10
}

// Legacy r1 predates owner captures. Its initial, live admission still
// validates the checker itself, so retain this pure compatibility projection.
export function conservativeLegacyControls(state, { allowCarry = false } = {}) {
  if ((!allowCarry && state?.carry) || Number(state?.charged_cycles) !== 1 ||
      Number(state?.exempt_cycles) !== 0 || Number(state?.attempt) !== 1) {
    throw new Error('legacy review evidence cannot prove non-initial cycle counters or carry provenance')
  }
  return { first_trigger_comment_id: 1, requires_full_window: true, timeout_min: 15 }
}

export function retainedReservation(record, state, options, parentDigest) {
  const prior = retainedAuthorities(record, options)
  const reserve = matchingPublicReserve(prior, state, parentDigest)
  if (!reserve) throw new Error('attach authority has no retained matching reserve authority')
  return reserve.authority.snapshot
}

// The first retained attachment is the cycle's immutable owner origin.  It is
// selected by cycle identity rather than globally: later ordinary heads and
// cycles retain their own first request, and current CI settlement may still
// redistribute the charged/exempt pair without changing that identity.
export function retainedCycleOrigin(record, state, options, parentDigest) {
  const origin = matchingPublicCycleOrigin(retainedAuthorities(record, options), state, parentDigest)
  if (!origin) throw new Error('no retained first attachment matches this review cycle origin')
  return origin.authority.snapshot
}

export function retainedCycleOriginEntry(record, state, options, parentDigest) {
  const origin = matchingPublicCycleOrigin(retainedAuthorities(record, options), state, parentDigest)
  if (!origin) throw new Error('no retained first attachment matches this review cycle origin')
  return origin
}

export function retainedRetryReservation(record, state, options, parentDigest) {
  const origin = retainedCycleOriginEntry(record, state, options, parentDigest)
  const candidates = retainedAuthorities(record, options).filter((entry) => entry.kind === 'reserve' &&
    Number(entry.authority.snapshot.attempt) === 2 &&
    samePublicCycle(entry.authority.snapshot, state) &&
    stable(entry.authority.snapshot.finder) === stable(origin.authority.snapshot.finder) &&
    (entry.authority.parent_authority_digest === origin.digest ||
      (entry.authority.parent_authority_digest === undefined &&
       stable(requestControls(entry.authority.snapshot)) === stable(requestControls(state)))) )
  if (candidates.length > 1) throw new Error('retry reservation is ambiguous for the selected retained first request')
  return candidates[0]?.authority.snapshot ?? null
}

export function retainedCarryPredecessor(record, state, options, parentDigest) {
  const predecessor = matchingPublicCarryPredecessor(retainedAuthorities(record, options), state, parentDigest)
  if (!predecessor) throw new Error('no retained carry predecessor matches this review cycle origin')
  const snapshot = predecessor.authority.snapshot
  if (predecessor.kind === 'attach') {
    const receipt = matchingTerminalReceipt(record, snapshot, options)
    if (!receipt) throw new Error('retained carry origin has no matching admitted authenticated terminal receipt')
    // Never alter the retained terminal observation. A matching admitted clean
    // receipt may settle a findings result, so only the ephemeral canonical
    // carry proof receives its clean verdict.
    if (snapshot.last_reviewed_verdict === 'findings') return { ...snapshot, last_reviewed_verdict: 'clean' }
  }
  return snapshot
}

// Replaying an existing carry rechecks that exact immutable ruling. Starting
// again from its attachment would manufacture a different carried_at value.
export function retainedCarryReplay(record, state, options, parentDigest) {
  const prior = retainedAuthorities(record, options)
  // A selector for a new carry names its predecessor, not a carry that does
  // not exist yet.  Replay is therefore an optional lookup; caller falls
  // through to predecessor selection when it names no replay candidate.
  let candidates = authorityFrontiers(prior).filter((entry) => {
    if (entry.kind !== 'carry') return false
    const snapshot = entry.authority.snapshot
    const wanted = state?.carry
    return snapshot.carry?.from_head === wanted?.from_head &&
      snapshot.carry?.attests_head === wanted?.attests_head &&
      Number(snapshot.attempt) === Number(state?.attempt) && samePublicCycle(snapshot, state)
  })
  // A selector always names the immutable *parent*, including on replay.
  // The carried child is matched by its immutable coordinates and retained
  // parent binding; it never becomes a self-parenting selector.
  if (parentDigest !== undefined) {
    candidates = candidates.filter((entry) => entry.authority.parent_authority_digest === parentDigest)
    if (candidates.length === 0) return null
  }
  const replay = uniquePublicParent(candidates, 'retained carry replay')
  return replay?.authority.snapshot ?? null
}

export function validateAuthority(authority, prior = [], record = null, options = null) {
  const { kind, snapshot } = authority ?? {}
  if (!['reserve', 'attach', 'carry', 'settle'].includes(kind)) throw new Error('unknown integration review authority kind')
  if (!validState(snapshot)) throw new Error('authority snapshot has no complete checker control tuple')
  const previous = authority.previous_authority_digest ?? null
  const expectedPrevious = prior.at(-1)?.digest ?? null
  if (previous !== expectedPrevious) throw new Error('authority is not linked to the immediately preceding retained capture')
  const parentDigest = authority.parent_authority_digest
  if (parentDigest !== undefined && !SHA.test(parentDigest)) throw new Error('authority parent selector is not an immutable authority digest')
  if (kind === 'settle') {
    const frontier = currentAuthorityFrontier(prior, snapshot)
    const retained = frontier?.authority.snapshot
    const spent = snapshot.spent_reservations
    if (snapshot.settlement_kind === RETAINED_TERMINAL_SETTLEMENT) {
      const reserves = retained ? matchingReservesForAttach(prior, retained) : []
      const cycleOrdinal = snapshot.charged_cycles + snapshot.exempt_cycles
      const duplicateCycle = prior.some((entry) => entry.kind === 'settle' &&
        chronologyIdentity(entry.authority.snapshot) === chronologyIdentity(snapshot) &&
        entry.authority.snapshot.charged_cycles + entry.authority.snapshot.exempt_cycles === cycleOrdinal)
      const requestedOk = typeof snapshot.requested_at !== 'string' || !Number.isFinite(Date.parse(snapshot.requested_at)) ||
        Date.parse(spent?.[0]?.settled_at) >= Date.parse(snapshot.requested_at)
      if (retained && hasAdmittedReceiptForCycle(record, retained, options)) {
        throw new Error('retained terminal review settlement refused: cycle already has an admitted receipt')
      }
      if (Number(retained?.attempt) !== 1 || Number(snapshot.attempt) !== 1) {
        throw new Error('retained terminal review settlement applies only to single-attempt (attempt 1) clean Codex cycles')
      }
      if (frontier?.kind !== 'attach' || parentDigest !== frontier.digest ||
          !isCleanTerminalCodexAttach(retained) || reserves.length !== 1 ||
          duplicateCycle ||
          snapshot.run_id !== record?.run_id || snapshot.run_id !== retained.run_id ||
          !matchesPrBinding(record, snapshot) ||
          !sameReservationId(retained, snapshot) ||
          stable(reservationControls(snapshot)) !== stable(reservationControls(retained)) ||
          stable(requestControls(snapshot)) !== stable(requestControls(retained)) ||
          snapshot.charged_cycles !== retained.charged_cycles || snapshot.exempt_cycles !== retained.exempt_cycles ||
          snapshot.phase !== 'spent' || snapshot.carry != null || snapshot.quota_exhausted_at != null ||
          snapshot.last_reviewed_head !== retained.head || snapshot.last_reviewed_verdict !== 'clean' ||
          !SHA40.test(snapshot.settlement_head ?? '') || snapshot.settlement_head === snapshot.head ||
          !isCodexReviewCommentState(snapshot) ||
          !Array.isArray(spent) || spent.length !== 1 ||
          spent[0].head !== snapshot.head || spent[0].attempt !== snapshot.attempt ||
          spent[0].reserved_at !== snapshot.reserved_at ||
          String(spent[0].trigger_comment_id ?? '') !== String(snapshot.trigger_comment_id) ||
          !sameReservationId(snapshot, spent[0]) ||
          spent[0].run_id !== snapshot.run_id ||
          typeof spent[0].reason !== 'string' || spent[0].reason.trim() === '' ||
          !(Date.parse(spent[0].settled_at) >= Date.parse(snapshot.reserved_at)) ||
          !(Date.parse(spent[0].settled_at) >= Date.parse(frontier.authority.captured_at)) ||
          !requestedOk ||
          !(Date.parse(authority.captured_at) >= Date.parse(spent[0].settled_at))) {
        throw new Error('retained terminal review settlement does not bind the exact unreceipted clean Codex review and unchanged spend')
      }
      return
    }
    if (snapshot.settlement_kind !== undefined) {
      throw new Error('settlement has an unknown settlement_kind')
    }
    if (frontier?.kind !== 'reserve' || parentDigest !== frontier.digest ||
        !RES_ID.test(snapshot.reservation_id ?? '') ||
        snapshot.reservation_id !== retained.reservation_id ||
        snapshot.run_id !== record?.run_id || snapshot.run_id !== retained.run_id ||
        !matchesPrBinding(record, snapshot) ||
        stable(reservationControls(snapshot)) !== stable(reservationControls(retained)) ||
        snapshot.charged_cycles !== retained.charged_cycles || snapshot.exempt_cycles !== retained.exempt_cycles ||
        snapshot.phase !== 'spent' || snapshot.post_intent !== true || snapshot.trigger_comment_id != null ||
        snapshot.carry != null || !SHA40.test(snapshot.settlement_head ?? '') || snapshot.settlement_head === snapshot.head ||
        (snapshot.finder?.trigger_mechanism ?? 'review-comment') !== 'review-comment' ||
        (snapshot.finder?.trigger_body ?? '@codex review') !== '@codex review' ||
        !Array.isArray(spent) || spent.length !== 1 ||
        spent[0].head !== snapshot.head || spent[0].attempt !== snapshot.attempt ||
        spent[0].reserved_at !== snapshot.reserved_at ||
        (spent[0].reservation_id != null && spent[0].reservation_id !== snapshot.reservation_id) ||
        (spent[0].run_id != null && spent[0].run_id !== snapshot.run_id) ||
        typeof spent[0].reason !== 'string' || spent[0].reason.trim() === '' ||
        !(Date.parse(spent[0].settled_at) >= Date.parse(snapshot.reserved_at)) ||
        !(Date.parse(authority.captured_at) >= Date.parse(spent[0].settled_at))) {
      throw new Error('settlement does not bind the exact untriggered retained reservation and unchanged spend')
    }
    return
  }
  if (kind === 'reserve') {
    if (snapshot.phase !== 'reserved' || snapshot.trigger_comment_id != null) {
      throw new Error('reserve authority must snapshot an un-attached checker reservation')
    }
    if (Number(snapshot.attempt) === 1 && !hasOwnerTimeout(snapshot)) {
      throw new Error('reserve authority requires an explicit owner timeout of at least 10 minutes')
    }
    if (Number(snapshot.attempt) === 1) {
      const predecessors = prior.filter((entry) => entry.kind === 'reserve' &&
        authorityCoordinate(entry.authority.snapshot) === authorityCoordinate(snapshot) &&
        entry.authority.snapshot.reserved_at !== snapshot.reserved_at)
      if (predecessors.some((entry) => !reservationReleaseEvidence(entry, snapshot, prior))) {
        throw new Error('replacement reserve must identify its released predecessor')
      }
    }
    if (Number(snapshot.attempt) === 2) {
      const origin = parentDigest === undefined
        ? matchingOriginAttach(prior, snapshot)
        : matchingPublicCycleOrigin(prior, snapshot, parentDigest)
      if (!origin || origin.kind !== 'attach') {
        throw new Error('retry reserve authority does not extend the selected retained first request')
      }
      if (!origin || Number(snapshot.first_trigger_comment_id) !== Number(origin.authority.snapshot.first_trigger_comment_id) ||
          Number(snapshot.timeout_min) !== Number(origin.authority.snapshot.timeout_min) ||
          stable(snapshot.finder) !== stable(origin.authority.snapshot.finder)) {
        throw new Error('retry reserve authority does not preserve the retained first-request controls')
      }
    }
    return
  }
  if (kind === 'attach') {
    const requestedReviewer = snapshot?.finder?.trigger_mechanism === 'requested-reviewer'
    const attachedRequest = requestedReviewer
      ? snapshot.trigger_comment_id == null && typeof snapshot.requested_at === 'string' &&
        typeof snapshot.first_requested_at === 'string'
      : POSITIVE.test(String(snapshot.trigger_comment_id ?? ''))
    if (snapshot.phase !== 'attached' || !attachedRequest) {
      throw new Error('attach authority must snapshot an attached trigger')
    }
    const reserve = parentDigest === undefined
      ? matchingReserve(prior, snapshot)
      : matchingPublicReserve(prior, snapshot, parentDigest)
    if (!reserve || snapshot.carry != null ||
        stable(reservationControls(reserve.authority.snapshot)) !== stable(reservationControls(snapshot)))
      throw new Error('attach authority does not preserve the retained reservation controls')
    const priorFirst = reserve.authority.snapshot.first_trigger_comment_id
    if (priorFirst != null && Number(snapshot.first_trigger_comment_id) !== Number(priorFirst))
      throw new Error('attach authority rewrites the retained first-request identity')
    if (Number(snapshot.attempt) === 2) {
      const origin = matchingOriginAttach(prior, snapshot)
      if (!origin || Number(snapshot.first_trigger_comment_id) !== Number(origin.authority.snapshot.first_trigger_comment_id) ||
          Number(snapshot.timeout_min) !== Number(origin.authority.snapshot.timeout_min) ||
          stable(snapshot.finder) !== stable(origin.authority.snapshot.finder) ||
          (requestedReviewer && snapshot.first_requested_at !== origin.authority.snapshot.first_requested_at)) {
        throw new Error('retry attach authority does not preserve the retained first-request controls')
      }
    }
    return
  }
  const carry = snapshot.carry
  if (!carry || !SHA40.test(carry.from_head ?? '') || !SHA40.test(carry.attests_head ?? '')) {
    throw new Error('carry authority has no complete origin/attested-head proof')
  }
  const predecessor = parentDigest === undefined
    ? matchingCarryPredecessor(prior, snapshot)
    : matchingPublicCarryPredecessor(prior, snapshot, parentDigest)
  if (!predecessor) {
    throw new Error('carry authority has no retained origin or immediate predecessor authority')
  }
  if (predecessor && stable(requestControls(predecessor.authority.snapshot)) !== stable(requestControls(snapshot))) {
    throw new Error('carry authority does not preserve the retained predecessor request controls')
  }
}

// Select the current retained authority for the run's bound PR before looking
// at an envelope's claimed cycle coordinates. Callers that need the current
// request authority must use this frontier instead of treating a missing
// attachment as proof that no request was made: reserve is captured before the
// trigger, while an attachment can be retained only after a later observation.
export function currentAuthorityForBinding(record, options, finder) {
  const retained = retainedAuthorities(record, options)
  if (retained.length === 0) {
    const hasCapture = (record?.interventions ?? []).some((entry) =>
      typeof entry?.note === 'string' && entry.note.startsWith(AUTHORITY_NOTE_PREFIX))
    if (!hasCapture) return null
    throw new Error('no retained owner authority is available for the run’s trusted PR binding')
  }
  // The run binds one PR at a time. Select its current immutable frontier
  // before reading caller-supplied envelope coordinates so a historical clean
  // receipt cannot be made current by selecting old attempt/trigger fields.
  const binding = record?.pr_bindings?.at(-1)
  let boundRepo = null
  let boundPr = null
  try {
    const url = new URL(binding?.url)
    const pieces = url.pathname.replace(/^\/+|\/+$/g, '').split('/')
    if (pieces.length === 4 && pieces[2] === 'pull' && Number(binding?.number) === Number(pieces[3])) {
      boundRepo = pieces.slice(0, 2).join('/')
      boundPr = Number(binding.number)
    }
  } catch { /* no trusted PR binding means no current authority */ }
  const applicable = retained.filter((entry) =>
    boundRepo !== null && entry.authority.snapshot.repo === boundRepo &&
    Number(entry.authority.snapshot.pr) === boundPr)
  const requestedIdentity = finder === undefined ? undefined : chronologyIdentity({ finder: typeof finder === 'string' ? { slug: finder } : finder })
  const identities = new Set(applicable.map((entry) => chronologyIdentity(entry.authority.snapshot)))
  if (requestedIdentity === undefined && identities.size > 1) {
    throw new Error('current authority binding needs an immutable finder identity')
  }
  // Named and historical finder-null Codex captures form one admission
  // chronology. Selecting the named partition first could revive an older
  // request after a newer legacy capture. Profile compatibility is still
  // authenticated against the trusted registry at receipt admission.
  const codex = requestedIdentity === 'finder:codex-cloud'
  const selected = applicable.filter((entry) => requestedIdentity === undefined ||
    chronologyIdentity(entry.authority.snapshot) === requestedIdentity).at(-1)
  // An unrelated finder's history cannot disable conservative original-head
  // legacy admission. retainedAuthorities has already validated the complete
  // chain, so damaged captures still refuse before this fallback is reached.
  if (!selected && codex) return null
  if (!selected) throw new Error('no retained owner authority applies to the run’s trusted PR binding')
  return selected
}

export function authorityForFinderCycle(record, envelope, finder, cycle, options) {
  if (!cycle) return null
  const selected = currentAuthorityForBinding(record, options, finder)
  if (!selected) return null
  const state = selected.authority.snapshot
  const attested = selected.authority.snapshot.carry?.attests_head ?? selected.authority.snapshot.head
  const requestMatches = state.trigger_comment_id == null
    ? cycle.trigger_comment_id == null
    : String(cycle.trigger_comment_id) === String(state.trigger_comment_id)
  if (attested !== envelope.head ||
      Number(cycle.cycle) !== Number(state.charged_cycles) + Number(state.exempt_cycles) ||
      Number(cycle.attempt) !== Number(state.attempt) ||
      !requestMatches) {
    throw new Error('claimed review cycle does not match the current retained owner authority')
  }
  return selected
}

export function authorityForEnvelope(record, envelope, options) {
  return authorityForFinderCycle(record, envelope, 'codex-cloud', envelope?.payload?.codex_cycle, options)
}

// Before a head move, retain the actual terminal integrator observation while
// the reviewed head is still current. Never synthesize a historical role pass.
export function assertTerminalReviewReceipted(record, state, { recordDir, catchUpHead }) {
  if (!['clean', 'findings'].includes(state?.last_reviewed_verdict) ||
      state.last_reviewed_head !== state.head) return
  const attested = state.carry?.attests_head ?? state.head
  // Catch-up must leave an admissible carry origin. A findings receipt still
  // pays terminal cycle debt for reserve, remediation and superseded heads.
  const requireClean = catchUpHead !== undefined && (state.head === catchUpHead || attested === catchUpHead)
  const head = requireClean ? catchUpHead : attested
  const finder = state.finder?.slug ?? 'codex-cloud'
  const receipts = terminalReviewHistory(record, recordDir).flatMap((item) =>
    item.head !== head ? [] : item.cycles.filter((cycle) => cycle.finder === finder && cycle.head === head &&
      [0, 10].includes(cycle.exit_code) &&
      cycle.cycle === state.charged_cycles + state.exempt_cycles &&
      cycle.attempt === state.attempt && (state.trigger_comment_id == null
        ? cycle.trigger_comment_id == null : String(cycle.trigger_comment_id) === String(state.trigger_comment_id)))
      .map((cycle) => item.verdict === 'clean' && cycle.exit_code === 0))
  const label = `${finder} cycle ${state.charged_cycles + state.exempt_cycles} at ${head}`
  if (receipts.length === 0) {
    if (!requireClean && recordDir) {
      const entries = retainedAuthorities(record, { common: resolve(recordDir, '../../..'), runId: record.run_id })
      if (settledTerminalReview(state, entries)) return 'settled'
    }
    throw new Error(`integration-receipt-required: ${label} is terminal but unreceipted; run integration-review-capture (reserve then terminal attach), dispatch the integrator and run receipt before catch-up or remediation. If reserve authority was never captured, stop for owner recovery; never invent a historical pass or reset counters.`)
  }
  if (requireClean && !receipts.includes(true)) throw new Error(`integration-clean-receipt-required: ${label} has no admitted clean receipt; admit a clean replay receipt while this head is still current`)
  return 'receipted'
}

// The promoted head and a later head carry the same reviewed change when the
// checker's carry attests the later one and starts at the head the promotion's
// own receipt covers. readiness-gate.sh applies the same binding in jq, in its
// "A promoted catch-up may keep its terminal run" block: change both together
// (test-integrator-receipt-auth.sh runs them over the same records).
export function promotedCarryBinds(state, promoted, head, receipt) {
  const carried = receipt?.cycle?.carried
  return state?.carry?.attests_head === head &&
    (state.head === promoted ||
     (receipt?.head === promoted && carried?.attests_head === promoted &&
      carried.origin_head === state.head && (carried.change_id ?? null) === (state.carry.change_id ?? null)))
}

// A promotion closes the run, so no later head can ever gain its own receipt. On
// every catch-up this holds instead: the run ended by its own promotion, the
// promoted head has its clean receipt for this very cycle, and the captured head
// is that one or a carry of it, which update-branch.sh has the checker prove live.
export function assertPromotedCatchUp(record, state, { recordDir, catchUpHead, policy }) {
  const promoted = record.promotion?.head
  const finder = state.finder?.slug ?? 'codex-cloud'
  const attested = state.carry?.attests_head ?? state.head
  if (record.outcome !== 'ready-for-review' || !SHA40.test(promoted ?? '')) throw new Error(`promoted-record-mismatch: run ${record.run_id} did not end by its own promotion`)
  if (state.run_id !== record.run_id) throw new Error(`promoted-record-mismatch: the ${finder} state belongs to run ${state.run_id ?? 'none'}, not to the promoted run ${record.run_id}; pass the record and the state of the same run`)
  if (catchUpHead !== promoted && (finder !== 'codex-cloud' || policy?.stages?.integration?.finder?.find((entry) => entry.id === finder)?.carry === 'fresh')) {
    const reason = finder === 'codex-cloud' ? "the run's policy asks for a fresh codex-cloud review of every head" : `a ${finder} verdict counts only for the exact head it was given on`
    throw new Error(`promoted-review-owed: ${reason}, so none carries to ${catchUpHead}; return the pull request to draft and get a fresh review under a follow-up run`)
  }
  if (attested !== catchUpHead) throw new Error(`promoted-carry-required: no carry attests ${catchUpHead}, only ${attested}; run the checker's carry for this head, which need not wait for CI. If it answers that the change moved, the diff is no longer the reviewed one: return the pull request to draft and get a fresh review under a follow-up run`)
  if (state.phase !== 'attached' || state.last_reviewed_verdict !== 'clean' || state.last_reviewed_head !== state.head) {
    throw new Error(`unsettled-cycle: the ${finder} state does not record a settled clean cycle; settle every finding, run a final checker check, then catch up`)
  }
  let receipted
  try {
    receipted = assertTerminalReviewReceipted(record, { ...state, carry: null, head: promoted, last_reviewed_head: promoted }, { recordDir, catchUpHead: promoted })
  } catch { /* reported below: the closed run cannot take the usual remedy */ }
  if (receipted !== 'receipted') throw new Error(`promoted-receipt-missing: promoted head ${promoted} has no admitted clean receipt for ${finder} cycle ${state.charged_cycles + state.exempt_cycles}, and a closed run cannot gain one; return the pull request to draft and get a fresh review under a follow-up run`)
  if (catchUpHead === promoted) return
  const bound = terminalReviewHistory(record, recordDir).some((item) => item.verdict === 'clean' &&
    item.cycles.some((cycle) => cycle.finder === finder && promotedCarryBinds(state, promoted, catchUpHead, { head: item.head, cycle })))
  if (!bound) throw new Error(`promoted-record-mismatch: the carry to ${catchUpHead} does not start at the review that promoted head ${promoted} rests on; stop for owner recovery`)
}

function validateRunStrictly(dir, refusal) {
  const file = join(dir, 'run.json')
  const adjudicationDir = join(dir, 'adjudications')
  const files = existsSync(adjudicationDir) ? readdirSync(adjudicationDir).filter((name) => name.endsWith('.json')).sort() : []
  const adjudications = files.length ? files.flatMap((name) => ['--adjudication', join(adjudicationDir, name)]) : ['--no-adjudications']
  try {
    execFileSync(process.execPath, [resolve(fileURLToPath(import.meta.url), '../../validate-result-schemas.mjs'), 'run', file, '--receipts', file, ...adjudications], { stdio: 'pipe' })
  } catch { throw new Error(refusal) }
}

// The record's half for each reviewer a promoted run still requires at this head,
// by the rules of receipt admission: one whose budget was spent on an earlier head
// owes nothing, as in readiness-gate.sh. Record and states have to name the pull
// request of the call. Each state is read once, into COPY_DIR. Prints
// "COPY<tab>ACTOR_ID" for each state that the checker must prove live.
async function provePromotedRecord(recordDir, call, catchUpHead, copyDir, stateFiles) {
  const { LEGACY_CODEX_PROFILE, requiredFinders, trustedFinderProfile } = await import('./integrator-receipt-auth.mjs')
  const { classifyIntegrationFinders } = await import('./integration-finder-requirements.mjs')
  validateRunStrictly(recordDir, 'promoted-record-mismatch: the promoted run record failed strict validation; stop for owner recovery')
  const record = readJson(join(recordDir, 'run.json'))
  if (!matchesPrBinding(record, call)) throw new Error(`promoted-record-mismatch: the record is bound to ${record.pr_bindings?.at(-1)?.url ?? 'no pull request'}, not to ${call.repo}#${call.pr} of this call; pass the record and the states of that pull request`)
  // Only what this decision reads has to be there: a policy that an older
  // version of the tools resolved may lack fields that came later.
  let policy
  try {
    policy = readJson(join(recordDir, 'policy.json'))
    classifyIntegrationFinders(record, policy, [])
    const entries = policy.stages.integration.finder ?? []
    if (new Set(entries.map((entry) => entry.id)).size !== entries.length || entries.some(({ budget, carry }) =>
      (budget != null && !(Number.isSafeInteger(budget) && budget >= 0)) ||
      (carry !== undefined && !['identity', 'identity-or-incremental', 'fresh'].includes(carry)))) throw new Error('invalid integration finder policy: carry or budget rule')
  } catch (error) {
    throw new Error(`promoted-policy-unreadable: the run's policy.json does not say which reviews this head needs (${error.message}); return the pull request to draft and use a follow-up run`)
  }
  const states = stateFiles.map((file, index) => {
    if (existsSync(`${file}.lock`)) throw new Error(`promoted-check-unread: another checker process holds ${file}.lock; repeat the call when it has finished, or, if no checker runs any more, run a checker check and follow its own message about the lock`)
    const copy = join(copyDir, `${index}.json`)
    let state = null
    try { writeFileSync(copy, readFileSync(file)); state = readJson(copy) } catch { /* reported below */ }
    if (!validState(state) || ![1, 2].includes(state.version)) throw new Error(`required-state-missing: ${file} is not a readable checker state; pass the state of every required reviewer`)
    if (!matchesPrBinding(record, state)) throw new Error(`promoted-record-mismatch: the state ${file} is for ${state.repo}#${state.pr}, not for ${call.repo}#${call.pr} of this call; pass the states of that pull request`)
    return { copy, state, finder: state.finder?.slug ?? 'codex-cloud' }
  })
  const required = requiredFinders(record, policy, recordDir, catchUpHead)
  const gating = requiredFinders(record, policy, null, catchUpHead)
  const missing = [...required].filter((slug) => !states.some(({ finder }) => finder === slug))
  if (missing.length > 0) throw new Error(`required-state-missing: the promoted run requires ${missing.join(', ')}, but no present --state names it; pass the state of every required reviewer`)
  // A spent budget is the only reason to leave out a state that was given.
  return states.filter(({ finder }) => required.has(finder) || !gating.has(finder)).map(({ copy, state, finder }) => {
    if (!required.has(finder)) throw new Error(`promoted-record-mismatch: the ${finder} state is not one of a required reviewer; pass the states of this run`)
    assertPromotedCatchUp(record, state, { recordDir, catchUpHead, policy })
    let profile
    try { ({ profile } = trustedFinderProfile(state.repo, state.pr, finder)) } catch (error) {
      throw new Error(`promoted-check-unread: the trusted ${finder} profile cannot be read (${error.stderr || error.message}); repeat the call, and if it fails the same way again, stop for owner recovery`)
    }
    if (stable(state.finder ?? LEGACY_CODEX_PROFILE) !== stable(profile)) throw new Error(`promoted-record-mismatch: the ${finder} state does not carry the reviewer's trusted profile, so its live check could miss a finding; restore the unedited state, or get a fresh review under a follow-up run if the registry changed since`)
    return `${copy}\t${profile.actor_id}\n`
  }).join('')
}

// Exact match against an owner-retained clean terminal Codex review settlement.
// Spent history settles cycle debt for reserve/remediation only; it is never
// a completed review receipt and never authorizes a carry.
export function settledTerminalReview(state, entries) {
  if (!isCleanTerminalCodexAttach(state)) return false
  return entries.some((entry) => {
    if (entry.kind !== 'settle' || entry.authority.snapshot.settlement_kind !== RETAINED_TERMINAL_SETTLEMENT) return false
    const attach = entries.find((item) => item.digest === entry.authority.parent_authority_digest)
    if (attach?.kind !== 'attach') return false
    const retained = attach.authority.snapshot
    return retained.run_id === state.run_id &&
      sameReservationId(retained, state) &&
      retained.charged_cycles === state.charged_cycles &&
      retained.exempt_cycles === state.exempt_cycles &&
      retained.last_reviewed_head === state.last_reviewed_head &&
      retained.last_reviewed_verdict === state.last_reviewed_verdict &&
      stable(reservationControls(retained)) === stable(reservationControls(state)) &&
      stable(requestControls(retained)) === stable(requestControls(state))
  })
}

// An omitted or empty set means every finder is gating.
function normalizeAdvisoryFinders(advisoryFinders) {
  return advisoryFinders instanceof Set ? advisoryFinders : new Set()
}

// Cycle receipts are the durable completion evidence. A completed retry pays
// the same cycle's earlier attempt; neither stale files nor a moved PR head
// can turn that cycle back into a debt. An advisory finder's receipted quota
// answer (exit 15) is terminal and discharges remediation debt for that cycle.
function remediationCycleReceipted(record, state, recordDir, advisoryFinders) {
  const finder = state.finder?.slug ?? 'codex-cloud'
  const allowedExits = normalizeAdvisoryFinders(advisoryFinders).has(finder) ? [0, 10, 15] : [0, 10]
  return terminalReviewHistory(record, recordDir).some((item) => item.head === state.head &&
    item.cycles.some((cycle) => cycle.finder === finder && cycle.head === state.head &&
      allowedExits.includes(cycle.exit_code) && cycle.cycle === state.charged_cycles + state.exempt_cycles &&
      cycle.attempt >= state.attempt && (cycle.attempt > state.attempt || state.trigger_comment_id == null ||
        String(cycle.trigger_comment_id) === String(state.trigger_comment_id))))
}

// This inventory depends only on retained reservations and admitted receipts.
// A candidate copy is never a way to select which debt the run owes.
export function unreceiptedReviewReservations(record, entries, { recordDir, advisoryFinders } = {}) {
  return entries.filter((entry) => entry.kind === 'reserve' &&
    !settledReviewReservation(entry, entries) &&
    !remediationCycleReceipted(record, entry.authority.snapshot, recordDir, advisoryFinders))
}

// A settlement pays only its own immutable reserve, its retained clean terminal
// attach's reserve, or the first attempt that a retained retry explicitly
// extends. It is spend accounting, never review.
export function settledReviewReservation(reserve, entries) {
  return entries.some((entry) => {
    if (entry.kind !== 'settle') return false
    const paid = entries.find((item) => item.digest === entry.authority.parent_authority_digest)
    if (paid?.kind === 'reserve') {
      if (paid.digest === reserve.digest) return true
      if (paid.authority.snapshot.attempt !== 2 || reserve.authority.snapshot.attempt !== 1) return false
      const origin = entries.find((item) => item.digest === paid.authority.parent_authority_digest)
      return origin?.kind === 'attach' &&
        !['clean', 'findings'].includes(origin.authority.snapshot.last_reviewed_verdict) &&
        origin.authority.snapshot.run_id === reserve.authority.snapshot.run_id &&
        origin.authority.snapshot.reservation_id === reserve.authority.snapshot.reservation_id &&
        stable(reservationControls(origin.authority.snapshot)) === stable(reservationControls(reserve.authority.snapshot))
    }
    if (paid?.kind === 'attach' && entry.authority.snapshot.settlement_kind === RETAINED_TERMINAL_SETTLEMENT) {
      const attach = paid.authority.snapshot
      return attach.attempt === 1 && reserve.authority.snapshot.attempt === 1 &&
        reserve.authority.snapshot.run_id === attach.run_id &&
        sameReservationId(reserve.authority.snapshot, attach) &&
        stable(reservationControls(reserve.authority.snapshot)) === stable(reservationControls(attach))
    }
    return false
  })
}

// Release history is owner-managed checker evidence, not independent authority.
// Its entries omit ownership and counters: bind them to this exact retained
// reservation's container and reject ambiguous or contradicted identities.
function reservationReleaseEvidence(reserve, state, entries) {
  const retained = reserve.authority.snapshot
  const sameContainer = (candidate) => candidate?.repo === retained.repo && candidate.pr === retained.pr &&
    candidate.run_id === retained.run_id && stable(candidate.finder ?? null) === stable(retained.finder ?? null)
  if (!validState(state) || !sameContainer(state) || !Array.isArray(state.superseded_reservations)) return null
  const identities = new Set()
  for (const release of state.superseded_reservations) {
    if (!SHA40.test(release?.head ?? '') || typeof release.reserved_at !== 'string' ||
        typeof release.released_at !== 'string' || !Number.isFinite(Date.parse(release.reserved_at)) ||
        !Number.isFinite(Date.parse(release.released_at)) || Date.parse(release.released_at) < Date.parse(release.reserved_at)) return null
    const identity = stable([release.head, release.reserved_at])
    if (identities.has(identity)) return null
    identities.add(identity)
  }
  const release = state.superseded_reservations.find((entry) => entry.head === retained.head && entry.reserved_at === retained.reserved_at)
  if (!release) return null
  const matching = entries.filter((entry) => sameContainer(entry.authority.snapshot) &&
    entry.authority.snapshot.head === retained.head && entry.authority.snapshot.reserved_at === retained.reserved_at)
  if (matching.some((entry) => entry.kind !== 'reserve') ||
      new Set(matching.map((entry) => stable(reservationControls(entry.authority.snapshot)))).size !== 1) return null
  return release
}

export function releasedUnusedReviewReservation(reserve, state, entries) {
  const retained = reserve.authority.snapshot
  const refunded = retained.attempt === 1 ? 1 : 0
  return state?.phase === 'released' && state.trigger_comment_id == null &&
    reservationReleaseEvidence(reserve, state, entries) !== null &&
    stable(reservationControls({ ...state,
      charged_cycles: retained.charged_cycles, exempt_cycles: retained.exempt_cycles })) === stable(reservationControls(retained)) &&
    state.charged_cycles + state.exempt_cycles === retained.charged_cycles + retained.exempt_cycles - refunded
}

// Historical release discharges only its retained debt. It cannot authorize
// the replacement candidate, which must independently pass live settlement.
export function releasedReviewReservation(reserve, state, entries) {
  if (releasedUnusedReviewReservation(reserve, state, entries)) return true
  const release = reservationReleaseEvidence(reserve, state, entries)
  return release !== null && typeof state.reserved_at === 'string' &&
    Date.parse(state.reserved_at) > Date.parse(release.reserved_at) &&
    Date.parse(state.reserved_at) >= Date.parse(release.released_at)
}

// Live candidates add only reservations the record has not yet captured. An
// admitted receipt settles a retained cycle without polling a historical head.
export function assertRemediationReviewSettled(record, state, entries, { recordDir, advisoryFinders } = {}) {
  if (!validState(state) || state.run_id !== record.run_id) throw new Error('live checker state cannot be bound to this run')
  const reserves = entries.filter((entry) => entry.kind === 'reserve')
  if (state.phase === 'spent' && reserves.some((entry) =>
    entry.authority.snapshot.reservation_id === state.reservation_id &&
    stable(reservationControls(entry.authority.snapshot)) === stable(reservationControls(state)) &&
    settledReviewReservation(entry, entries))) return
  if (settledTerminalReview(state, entries)) return
  if (reserves.some((entry) => releasedUnusedReviewReservation(entry, state, entries))) return
  if (!reserves.some((entry) => stable(reservationControls(entry.authority.snapshot)) === stable(reservationControls(state)))) {
    throw new Error('uncaptured reservation: live reservation has no retained reserve authority')
  }
  if (remediationCycleReceipted(record, state, recordDir, advisoryFinders)) return
  throw new Error('integration-receipt-required: live checker state has no admitted terminal receipt; finish polling, capture the terminal attach, dispatch the integrator and run receipt before remediation')
}

// Small read-only CLI shared by the checker and catch-up helper. --record is
// the owner's existing run directory; missing or malformed evidence refuses.
function isCliEntry() {
  if (!process.argv[1] || process.execArgv.some((arg) => arg === '-e' || arg.startsWith('--eval') || arg.startsWith('--input-type'))) return false
  try {
    return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))
  } catch {
    return false
  }
}

if (isCliEntry() && process.argv[2] === 'require-promoted-catch-up') {
  const [recordDir, repo, pr, catchUpHead, copyDir, ...stateFiles] = process.argv.slice(3)
  provePromotedRecord(recordDir, { repo, pr }, catchUpHead, copyDir, stateFiles).then((live) => process.stdout.write(live), ({ message }) => {
    // One line that starts with its refusal token, whatever went wrong.
    const named = /^(promoted-[a-z-]+|required-state-missing|unsettled-cycle): /.test(message)
    process.stderr.write(`${named ? '' : 'promoted-record-mismatch: '}${message.replace(/\s+/g, ' ').trim()}\n`)
    process.exitCode = 1
  })
} else if (isCliEntry()) {
  try {
    const [command, recordDir, stateFile, catchUpHead, ...extra] = process.argv.slice(2)
    const settlementProbe = command === 'require-reserve-eligible' || command === 'require-carry-eligible'
    const validCommand = ((command === 'require-receipt' || settlementProbe) && catchUpHead === undefined) ||
      (command === 'require-catch-up-receipt' && SHA40.test(catchUpHead ?? ''))
    if (!validCommand || !recordDir || !stateFile || extra.length > 0) {
      throw new Error('usage: integrator-review-authority.mjs require-receipt RECORD_DIR STATE_FILE | require-reserve-eligible RECORD_DIR STATE_FILE | require-carry-eligible RECORD_DIR STATE_FILE | require-catch-up-receipt RECORD_DIR STATE_FILE HEAD | require-promoted-catch-up RECORD_DIR OWNER/REPO PR HEAD COPY_DIR [STATE_FILE...]')
    }
    const current = readJson(join(recordDir, 'run.json'))
    const state = readJson(stateFile)
    if (!current?.run_id || !validState(state)) throw new Error('cannot bind checker state to the owner record')
    const matchesBinding = (record) => {
      const binding = record.pr_bindings?.at(-1)
      return binding?.number === state.pr && new URL(binding.url).pathname === `/${state.repo}/pull/${state.pr}`
    }
    // A legacy owner can capture requests and retry before bind-pr. Only
    // reserve may probe such history. Carry and receipts still need a binding.
    const unboundProbe = command === 'require-reserve-eligible' && current.pr == null &&
      (current.pr_bindings === undefined || (Array.isArray(current.pr_bindings) && current.pr_bindings.length === 0))
    if (!unboundProbe && (!matchesBinding(current) || (settlementProbe && !matchesPrBinding(current, state)))) {
      throw new Error('checker state does not match the run PR binding')
    }
    let ownerDir = recordDir
    let record = current
    if (state.run_id !== current.run_id) {
      if (command !== 'require-catch-up-receipt' || (!/^[A-Za-z0-9._-]+$/.test(state.run_id ?? '') || ['.', '..'].includes(state.run_id))) {
        throw new Error('cannot bind checker state to the owner record')
      }
      const common = realpathSync(resolve(recordDir, '../../..'))
      const runs = realpathSync(join(common, 'dev-flow-v2', 'runs'))
      ownerDir = realpathSync(join(runs, state.run_id))
      if (ownerDir !== join(runs, state.run_id)) throw new Error('previous run directory is not canonical')
      const ownerFile = join(ownerDir, 'run.json')
      record = readJson(ownerFile)
      validateRunStrictly(ownerDir, 'previous run record failed strict validation')
      if (record?.run_id !== state.run_id) throw new Error('previous run id does not match checker state')
      if (!['capped', 'escalated', 'abandoned', 'ready-for-review'].includes(record.outcome) ||
          record.outcome_transitions?.at(-1)?.outcome !== record.outcome) {
        throw new Error('previous run is not terminal')
      }
      if (!matchesBinding(record)) throw new Error('previous run does not bind this PR')
      if (!['clean', 'findings'].includes(state.last_reviewed_verdict) || state.last_reviewed_head !== state.head) {
        throw new Error('previous run checker state has no terminal review to receipt')
      }
    }
    if (settlementProbe) {
      if (record.interventions !== undefined && !Array.isArray(record.interventions)) {
        throw new Error('malformed retained authority intervention collection')
      }
      const entries = retainedAuthorities(record, { common: resolve(ownerDir, '../../..'), runId: record.run_id })
      // retainedAuthorities authenticates the entire chain, including the PR
      // binding of every settlement. Pre-binding captures must belong to the
      // same run and PR even when several finders share a cycle coordinate.
      for (const { kind, authority: { snapshot } } of entries) {
        if (snapshot.run_id !== record.run_id) throw new Error('retained authority belongs to a different run')
        if (unboundProbe && kind !== 'reserve' && kind !== 'attach') {
          throw new Error('retained authority requires a PR binding')
        }
        if (snapshot.repo !== state.repo || snapshot.pr !== state.pr) {
          // A rebound run can retain captures for a previous bound PR.
          if (unboundProbe || !record.pr_bindings.some((binding) => matchesPrBinding({ pr_bindings: [binding] }, snapshot))) {
            throw new Error('retained authority belongs to a different PR')
          }
        }
      }
      const cycleOrdinal = Number(state.charged_cycles) + Number(state.exempt_cycles)
      if (settledTerminalReview(state, entries) ||
          entries.some((entry) => entry.kind === 'settle' &&
            chronologyIdentity(entry.authority.snapshot) === chronologyIdentity(state) &&
            (entry.authority.snapshot.head === state.head ||
             entry.authority.snapshot.charged_cycles + entry.authority.snapshot.exempt_cycles === cycleOrdinal))) {
        throw new Error('integration-settled-review-no-carry: this review cycle was settled as spent history and cannot be carried; reserve a fresh cycle')
      }
    } else {
      const mode = assertTerminalReviewReceipted(record, state, { recordDir: ownerDir, catchUpHead })
      if (command === 'require-receipt' && mode === 'settled') process.stdout.write('settled\n')
    }
  } catch (error) {
    process.stderr.write(`${error.message}\n`)
    process.exitCode = 1
  }
}
