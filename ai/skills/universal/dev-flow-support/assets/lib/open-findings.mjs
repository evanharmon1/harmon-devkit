// open-findings.mjs — which adjudicated findings are still open
// (harmon-devkit#2525). Two named rules, never mixed:
//
//   unsettled        a deferred finding, or one a directive carried out of a
//                    stage, with no settlement in run.json. This is the pull
//                    request's deferred work: render-dev-flow.mjs renders it.
//   awaiting review  a fix, restructure or delete that nothing has reviewed
//                    yet. Only the slate projection reports it: a finding is
//                    not closed because somebody pushed an answer to it.
//
// `decline`, `file` and `split` are final under both rules. Pure functions over
// parsed records; reading and validating them stays with the caller.
import { carriedFindings } from './directives.mjs'

const REMEDIES = new Set(['fix', 'restructure', 'delete'])
const LATER_STAGES = { challenge: ['review', 'security', 'integration'], review: ['security', 'integration'] }

export function carriedIndex(run) {
  return new Map(run ? carriedFindings(run).map((entry) => [entry.finding_id, entry]) : [])
}

export function isDeferredWork(entry, carried) {
  return entry.disposition === 'defer' || carried.has(entry.finding_id)
}

// `settlements` is anything that answers has(finding_id).
export function isUnsettled(entry, carried, settlements) {
  return isDeferredWork(entry, carried) && !settlements.has(entry.finding_id)
}

// The configured finder slots of a confidence stage, as the run's policy
// projection names them plus any per-run finder selection; null when the
// projection names none (a legacy or adjudication-only record).
export function configuredSlots(policy, run, stage) {
  const finders = policy?.stages?.[stage]?.finders
  if (!Array.isArray(finders) || finders.length === 0) return null
  const selected = (run?.finder_selection ?? []).filter((entry) => entry.stage === stage).flatMap((entry) => entry.effective ?? [])
  return [...new Set([...finders, ...selected])]
}

// The promotion a record holds: the run's own, or the one a takeover recorded
// after the run had ended another way.
export function recordedPromotion(run) {
  return run?.promotion ?? (run?.takeover_history ?? []).filter((entry) => entry.kind === 'promotion').at(-1) ?? null
}

// Receipted passes in receipt order. Only a receipt makes a pass file evidence.
export function receiptedRounds(run) {
  return (run?.receipts ?? []).flatMap((receipt, index) => {
    const match = receipt?.kind === 'pass' ? /^(challenge|review|integration)-r([1-9][0-9]*)-(.+)$/.exec(receipt.file ?? '') : null
    return match ? [{ index, file: receipt.file, stage: match[1], round: Number(match[2]), slot: match[3] }] : []
  })
}

// A round without an adjudication passes earlier fixes only when it is complete
// and found nothing: every configured slot receipted, and no finding in any of
// its passes. An integrator round must also have ended clean: `pending` is an
// unfinished look, not a review.
function completeWithoutFinding({ run, policy, passOf }, stage, passes) {
  const envelopes = passes.map((pass) => passOf(pass.file))
  if (envelopes.length === 0 || envelopes.some((envelope) => (envelope.payload?.findings ?? []).length > 0)) return false
  if (stage === 'integration') return envelopes.every((envelope) => envelope.payload?.verdict === 'clean')
  const slots = configuredSlots(policy, run, stage)
  return slots !== null && slots.every((slot) => passes.some((pass) => pass.slot === slot))
}

// Has anything reviewed the answers given in this round? A later round of the
// stage has, and so has the end of the stage: for challenge and review, a later
// stage entered after this round (the receipts hold rounds and transitions in
// one order, so a reopened stage is judged by its own later exit); for
// integration, the promotion. A run that ended any other way passed nothing.
function roundPassed(context, stage, round) {
  const { run, adjudications } = context
  if (adjudications.some((doc) => doc.stage === stage && doc.round > round)) return true
  const receipted = receiptedRounds(run).filter((pass) => pass.stage === stage)
  const later = new Set(receipted.map((pass) => pass.round).filter((number) => number > round))
  if ([...later].some((number) => completeWithoutFinding(context, stage, receipted.filter((pass) => pass.round === number)))) return true
  if (stage === 'integration') return recordedPromotion(run) !== null
  const last = receipted.filter((pass) => pass.round === round).at(-1)
  if (last) {
    return run.receipts.some((receipt, index) => index > last.index && receipt.kind === 'transition' && LATER_STAGES[stage].includes(receipt.stage))
  }
  // A record from before receipts: only the last visit of each stage is certain.
  const entered = (run.stage_transitions ?? []).map((entry) => entry.stage)
  return LATER_STAGES[stage].some((name) => entered.lastIndexOf(name) > entered.lastIndexOf(stage))
}

// Every open finding of a run, once: { finding_id, stage, round, priority,
// adjudicated, part }. `adjudicated` is false for a finding a directive carried
// out of a round that could never be adjudicated; its priority is its finder's.
// `passOf(file)` returns the envelope of a receipted pass, or throws.
export function openFindings({ run, policy, adjudications, passOf }) {
  const context = { run, policy, adjudications, passOf }
  const carried = carriedIndex(run)
  const settled = new Set((run.settlements ?? []).map((entry) => entry.finding_id))
  const open = []
  for (const doc of adjudications) {
    const remedies = doc.adjudications.filter((entry) => !isDeferredWork(entry, carried) && REMEDIES.has(entry.disposition))
    const awaiting = remedies.length > 0 && !roundPassed(context, doc.stage, doc.round) ? new Set(remedies) : new Set()
    for (const entry of doc.adjudications) {
      const part = isUnsettled(entry, carried, settled) ? 'unsettled' : awaiting.has(entry) ? 'awaiting_review' : null
      if (part) open.push({ finding_id: entry.finding_id, stage: doc.stage, round: doc.round, priority: entry.adjudicated_priority, adjudicated: true, part })
    }
  }
  for (const entry of carried.values()) {
    if (entry.reported_priority === undefined || settled.has(entry.finding_id)) continue
    const [, stage, round] = /^(challenge|review)-r([1-9][0-9]*)-/.exec(entry.finding_id)
    open.push({ finding_id: entry.finding_id, stage, round: Number(round), priority: entry.reported_priority, adjudicated: false, part: 'unsettled' })
  }
  return open
}
