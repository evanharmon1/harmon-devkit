#!/usr/bin/env bash
# Focused proofs for the owner-retained integration review authority boundary.
set -euo pipefail

asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/integrator-receipt-auth.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    printf 'TEST FAIL: %s\n' "$*" >&2
    exit 1
}

RUN_RECORD="$asset_dir/run-record.mjs" ASSET="$asset_dir/lib/integrator-receipt-auth.mjs" AUTHORITY="$asset_dir/lib/integrator-review-authority.mjs" AUTH_UNIT_DIR="$tmp" node --input-type=module <<'NODE'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { chmodSync, mkdirSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const { passAttestsCheckerCycle, trustedSettlements } = await import(pathToFileURL(process.env.ASSET).href)
const { assertTerminalReviewReceipted, authorityForEnvelope, authorityIdentity, authorityNote, conservativeLegacyControls, digestBytes, retainedAuthorities, retainedCarryPredecessor, retainedCarryReplay, retainedCycleOrigin, retainedReservation, retainedRetryReservation, validateAuthority } = await import(pathToFileURL(process.env.AUTHORITY).href)
const h1 = 'a'.repeat(40), h2 = 'b'.repeat(40), h3 = 'c'.repeat(40)
const common = join(process.env.AUTH_UNIT_DIR, 'common')
const runId = 'run', runRoot = join(common, 'dev-flow-v2', 'runs', runId)
mkdirSync(join(runRoot, 'rulings'), { recursive: true })
const finder = { slug: 'codex-cloud', actor_id: '199175422', clean_verdict: 'clean' }
const state = { repo: 'example/repo', pr: 1, head: h1, phase: 'attached', trigger_comment_id: '200', first_trigger_comment_id: '200', requested_at: '2026-01-01T00:01:00Z', timeout_min: 15, charged_cycles: 1, exempt_cycles: 0, attempt: 1, finder }
const terminalState = { ...state, last_reviewed_head: h1, last_reviewed_base_sha: 'd'.repeat(40), last_reviewed_verdict: 'clean' }
const reserve = { schema: 1, kind: 'reserve', captured_at: '2026-01-01T00:00:00Z', previous_authority_digest: null,
  snapshot: { ...state, phase: 'reserved', trigger_comment_id: null, first_trigger_comment_id: null, requested_at: null } }
const reserveBytes = Buffer.from(`${JSON.stringify(reserve)}\n`), reserveDigest = digestBytes(reserveBytes)
writeFileSync(join(runRoot, 'rulings', reserveDigest), reserveBytes)
const attach = { schema: 1, kind: 'attach', captured_at: '2026-01-01T00:01:00Z', previous_authority_digest: reserveDigest, snapshot: terminalState }
const terminalAttachBytes = Buffer.from(`${JSON.stringify(attach)}\n`), terminalAttachDigest = digestBytes(terminalAttachBytes)
writeFileSync(join(runRoot, 'rulings', terminalAttachDigest), terminalAttachBytes)
const carry2 = { schema: 1, kind: 'carry', captured_at: '2026-01-01T00:02:00Z', previous_authority_digest: terminalAttachDigest,
  parent_authority_digest: terminalAttachDigest, snapshot: { ...terminalState, carry: { from_head: h1, attests_head: h2 } } }
const terminalCarry2Bytes = Buffer.from(`${JSON.stringify(carry2)}\n`), terminalCarry2Digest = digestBytes(terminalCarry2Bytes)
writeFileSync(join(runRoot, 'rulings', terminalCarry2Digest), terminalCarry2Bytes)
const carry3 = { schema: 1, kind: 'carry', captured_at: '2026-01-01T00:03:00Z', previous_authority_digest: terminalCarry2Digest,
  parent_authority_digest: terminalCarry2Digest, snapshot: { ...terminalState, carry: { from_head: h2, attests_head: h3 } } }
const terminalCarry3Bytes = Buffer.from(`${JSON.stringify(carry3)}\n`), terminalCarry3Digest = digestBytes(terminalCarry3Bytes)
writeFileSync(join(runRoot, 'rulings', terminalCarry3Digest), terminalCarry3Bytes)
const note = (kind, digest) => `${authorityNote(kind, digest)} [ruling dev-flow-v2/runs/${runId}/rulings/${digest} sha256=${digest}]`
const record = {
  interventions: [
  { kind: 'other', note: note('reserve', reserveDigest) }, { kind: 'other', note: note('attach', terminalAttachDigest) },
  { kind: 'other', note: note('carry', terminalCarry2Digest) }, { kind: 'other', note: note('carry', terminalCarry3Digest) },
  ],
  run_id: runId,
  pr_bindings: [{ number: 1, url: 'https://github.com/example/repo/pull/1' }],
  receipts: [{ kind: 'pass', file: 'integration-r1-integrator' }],
}
const initialRecord = { ...record, interventions: record.interventions.slice(0, 2) }
mkdirSync(join(runRoot, 'passes'), { recursive: true })
writeFileSync(join(runRoot, 'passes', 'integration-r1-integrator.json'), JSON.stringify({
  run: { run_id: runId }, role: 'integrator', status: 'completed', head: h1,
  payload: { verdict: 'clean', codex_cycle: { head: h1, exit_code: 0, cycle: 1, attempt: 1, trigger_comment_id: '200' } },
}))
// Finder ordinals are independent; a Codex mirror is one observation.
const { assertFinderOrdinals } = await import(pathToFileURL(process.env.RUN_RECORD).href)
const codexCycle = { head: h1, exit_code: 0, cycle: 1, attempt: 1, trigger_comment_id: '200' }
assert.throws(() => assertFinderOrdinals(record, { payload: { finder_cycles: [{ finder: 'other-reviewer', ...codexCycle, cycle: 3 }] } }, runRoot), /integration-history-incomplete/)
assert.doesNotThrow(() => assertFinderOrdinals(record, { payload: { codex_cycle: codexCycle, finder_cycles: [{ finder: 'codex-cloud', ...codexCycle }] } }, runRoot))
// A terminal captured cycle must be receipted before catch-up/remediation.
assert.doesNotThrow(() => assertTerminalReviewReceipted(record, terminalState, { recordDir: runRoot }))
assert.throws(() => assertTerminalReviewReceipted({ ...record, receipts: [] }, terminalState, { recordDir: runRoot }), /integration-receipt-required/)
assert.doesNotThrow(() => assertTerminalReviewReceipted({ ...record, receipts: [] }, state, { recordDir: runRoot }))
assert.throws(() => assertTerminalReviewReceipted(record, { ...terminalState, charged_cycles: 2 }, { recordDir: runRoot }), /integration-receipt-required/)
const envelope = { head: h1, payload: { codex_cycle: { cycle: 1, attempt: 1, trigger_comment_id: '200' } } }
assert.equal(authorityForEnvelope({ interventions: [] }, envelope, { common, runId }), null)
assert.equal(retainedAuthorities(record, { common, runId }).length, 4)
assert.equal(authorityForEnvelope(initialRecord, envelope, { common, runId }).digest, terminalAttachDigest)
const poisonedAttachReport = { ...terminalState, finder: { slug: 'foreign' }, run_id: 'foreign-run',
  reserved_at: '1999-01-01T00:00:00Z', timeout_min: 1, carry: { from_head: 'f'.repeat(40), attests_head: 'e'.repeat(40) } }
assert.equal(retainedReservation(initialRecord, poisonedAttachReport, { common, runId }).finder.slug, 'codex-cloud')
assert.equal(retainedCycleOrigin(initialRecord, { ...poisonedAttachReport, attempt: 2, finder: undefined }, { common, runId }).finder.slug, 'codex-cloud')

// Independent finders can reserve the same PR/head/cycle/attempt coordinates.
// Their durable chains may interleave, but another finder's later attachment
// must never supersede the Codex authority that this receipt authenticates.
const otherFinder = { slug: 'other-reviewer', actor_id: '42', clean_verdict: 'clean' }
const otherReserve = { schema: 1, kind: 'reserve', captured_at: '2026-01-01T00:01:30Z', previous_authority_digest: terminalAttachDigest,
  snapshot: { ...state, finder: otherFinder, phase: 'reserved', trigger_comment_id: null, first_trigger_comment_id: null, requested_at: null } }
const otherReserveBytes = Buffer.from(`${JSON.stringify(otherReserve)}\n`), otherReserveDigest = digestBytes(otherReserveBytes)
writeFileSync(join(runRoot, 'rulings', otherReserveDigest), otherReserveBytes)
const otherAttach = { schema: 1, kind: 'attach', captured_at: '2026-01-01T00:01:45Z', previous_authority_digest: otherReserveDigest,
  snapshot: { ...terminalState, finder: otherFinder, trigger_comment_id: '300', first_trigger_comment_id: '300' } }
const otherAttachBytes = Buffer.from(`${JSON.stringify(otherAttach)}\n`), otherAttachDigest = digestBytes(otherAttachBytes)
writeFileSync(join(runRoot, 'rulings', otherAttachDigest), otherAttachBytes)
const interleavedRecord = { ...initialRecord, interventions: [...initialRecord.interventions,
  { kind: 'other', note: note('reserve', otherReserveDigest) }, { kind: 'other', note: note('attach', otherAttachDigest) },
] }
assert.equal(authorityForEnvelope(interleavedRecord, envelope, { common, runId }).digest, terminalAttachDigest)
assert.throws(() => retainedReservation(interleavedRecord, poisonedAttachReport, { common, runId }), /ambiguous across retained finder authorities/)
assert.throws(() => retainedCycleOrigin(interleavedRecord, { ...poisonedAttachReport, attempt: 2, finder: undefined }, { common, runId }), /ambiguous across retained finder authorities/)
// Public coordinates alone remain ambiguous. A new capture can name one
// immutable retained ruling, while preserving the selected request controls.
assert.equal(retainedReservation(interleavedRecord, poisonedAttachReport, { common, runId }, reserveDigest).finder.slug, 'codex-cloud')
assert.equal(retainedReservation(interleavedRecord, poisonedAttachReport, { common, runId }, otherReserveDigest).finder.slug, 'other-reviewer')
const serialOtherAttach = { ...otherAttach, parent_authority_digest: otherReserveDigest }
const serialPrior = retainedAuthorities({ ...initialRecord, interventions: [...initialRecord.interventions, { kind: 'other', note: note('reserve', otherReserveDigest) }] }, { common, runId })
assert.doesNotThrow(() => validateAuthority(serialOtherAttach, serialPrior, interleavedRecord, { common, runId }))
// A selector disambiguates the retained parent; it must not manufacture a
// second immutable attachment for the same owner request.
assert.equal(authorityIdentity(otherAttach), authorityIdentity(serialOtherAttach))
assert.throws(() => validateAuthority({ ...serialOtherAttach, parent_authority_digest: reserveDigest }, serialPrior, interleavedRecord, { common, runId }), /reservation controls/)
assert.throws(() => validateAuthority({ ...serialOtherAttach, parent_authority_digest: 'f'.repeat(64) }, serialPrior, interleavedRecord, { common, runId }), /selector does not name/)

// Named and legacy Codex captures share one chronological admission frontier.
function appendCapturePair(source, profile, head, trigger, cycle = 1) {
  const history = retainedAuthorities(source, { common, runId })
  const reservation = { ...reserve, previous_authority_digest: history.at(-1)?.digest ?? null,
    snapshot: { ...reserve.snapshot, finder: profile, head, charged_cycles: cycle } }
  const bytes = Buffer.from(JSON.stringify(reservation)), digest = digestBytes(bytes)
  writeFileSync(join(runRoot, 'rulings', digest), bytes)
  const attachment = { ...attach, previous_authority_digest: digest,
    snapshot: { ...terminalState, finder: profile, head, charged_cycles: cycle, last_reviewed_head: head,
      trigger_comment_id: trigger, first_trigger_comment_id: trigger } }
  const attachedBytes = Buffer.from(JSON.stringify(attachment)), attachedDigest = digestBytes(attachedBytes)
  writeFileSync(join(runRoot, 'rulings', attachedDigest), attachedBytes)
  return { ...source, interventions: [...source.interventions,
    { kind: 'other', note: note('reserve', digest) }, { kind: 'other', note: note('attach', attachedDigest) }] }
}
const emptyHistory = { ...initialRecord, interventions: [] }
for (const profiles of [[finder, null], [null, finder]]) {
  const older = appendCapturePair(emptyHistory, profiles[0], h1, '200')
  const newer = appendCapturePair(older, profiles[1], h2, '400')
  assert.equal(authorityForEnvelope(newer, { head: h2, payload: { codex_cycle: {
    cycle: 1, attempt: 1, trigger_comment_id: '400' } } }, { common, runId }).authority.snapshot.head, h2)
  assert.throws(() => authorityForEnvelope(newer, envelope, { common, runId }), /current retained owner authority/)
}
// A named/legacy switch cannot revive an older same-head cycle through a
// retry, attachment replay, or carry selector. Exercise both history orders;
// the immutable identity/digest of each capture remains unchanged.
const transitionRejections = []
function refusedTransition(label, action, pattern) {
  try { action() } catch (error) {
    assert.match(error.message, pattern)
    transitionRejections.push({ label, refused: true })
    return
  }
  transitionRejections.push({ label, refused: false })
}
for (const profiles of [[finder, null], [null, finder]]) {
  const order = profiles[0] ? 'named-legacy' : 'legacy-named'
  const older = appendCapturePair(emptyHistory, profiles[0], h1, '200')
  const newer = appendCapturePair(older, profiles[1], h1, '400', 2)
  const history = retainedAuthorities(newer, { common, runId })
  const oldOrigin = history[1], current = history.at(-1)
  const retry = (origin) => ({ schema: 1, kind: 'reserve',
    previous_authority_digest: current.digest,
    snapshot: { ...origin.authority.snapshot, phase: 'reserved', attempt: 2,
      trigger_comment_id: null, requested_at: null } })
  const carry = (origin) => ({ schema: 1, kind: 'carry',
    previous_authority_digest: current.digest,
    snapshot: { ...origin.authority.snapshot, carry: { from_head: h1, attests_head: h2 } } })
  for (const selected of [false, true]) {
    const staleRetry = retry(oldOrigin), currentRetry = retry(current)
    const staleCarry = carry(oldOrigin), currentCarry = carry(current)
    if (selected) {
      staleRetry.parent_authority_digest = staleCarry.parent_authority_digest = oldOrigin.digest
      currentRetry.parent_authority_digest = currentCarry.parent_authority_digest = current.digest
    }
    refusedTransition(`${order} stale retry selected=${selected}`,
      () => validateAuthority(staleRetry, history, newer, { common, runId }), /current cycle frontier/)
    refusedTransition(`${order} stale carry selected=${selected}`,
      () => validateAuthority(staleCarry, history, newer, { common, runId }), /selector does not name|origin or immediate predecessor/)
    assert.doesNotThrow(() => validateAuthority(currentRetry, history, newer, { common, runId }))
    assert.doesNotThrow(() => validateAuthority(currentCarry, history, newer, { common, runId }))
  }
  refusedTransition(`${order} stale reservation replay`,
    () => retainedReservation(newer, oldOrigin.authority.snapshot, { common, runId }, history[0].digest), /selector does not name/)
  refusedTransition(`${order} stale public carry`,
    () => retainedCarryPredecessor(newer, carry(oldOrigin).snapshot, { common, runId }, oldOrigin.digest), /selector does not name/)
  assert.deepEqual(retainedReservation(newer, current.authority.snapshot, { common, runId }, history[2].digest), history[2].authority.snapshot)
  assert.equal(authorityForEnvelope(newer, { head: h1, payload: { codex_cycle: {
    cycle: 2, attempt: 1, trigger_comment_id: '400' } } }, { common, runId }).digest, current.digest)
  assert.equal(authorityIdentity(history[1].authority), authorityIdentity(retainedAuthorities(older, { common, runId })[1].authority))
}
assert.deepEqual(transitionRejections, transitionRejections.map((entry) => ({ ...entry, refused: true })))
console.log('both named/legacy chronology orders refuse stale transitions and allow the current cycle')
const unrelatedOnly = appendCapturePair(emptyHistory, otherFinder, h2, '300')
assert.equal(authorityForEnvelope(unrelatedOnly, envelope, { common, runId }), null)
assert.throws(() => authorityForEnvelope({ ...unrelatedOnly, interventions: [
  ...unrelatedOnly.interventions, { note: 'integration-review-authority v1 damaged' }
] }, envelope, { common, runId }), /malformed/)
assert.doesNotThrow(() => conservativeLegacyControls(state))
for (const changes of [{ charged_cycles: 2 }, { exempt_cycles: 1 }, { attempt: 2 },
  { carry: { from_head: h1, attests_head: h2 } }]) {
  assert.throws(() => conservativeLegacyControls({ ...state, ...changes }), /legacy review evidence/)
}
console.log('mixed named/legacy Codex chronology and unrelated-finder fallback OK')

// Both independent reservations can exist before either attachment. Each
// attachment names its retained parent; a cross-finder selection is refused.
const concurrentOtherReserve = { ...otherReserve, previous_authority_digest: reserveDigest }
const concurrentOtherReserveBytes = Buffer.from(`${JSON.stringify(concurrentOtherReserve)}\n`)
const concurrentOtherReserveDigest = digestBytes(concurrentOtherReserveBytes)
writeFileSync(join(runRoot, 'rulings', concurrentOtherReserveDigest), concurrentOtherReserveBytes)
const concurrentPrior = [{ kind: 'reserve', digest: reserveDigest, authority: reserve }, { kind: 'reserve', digest: concurrentOtherReserveDigest, authority: concurrentOtherReserve }]
const concurrentCodexAttach = { ...attach, previous_authority_digest: concurrentOtherReserveDigest, parent_authority_digest: reserveDigest }
assert.doesNotThrow(() => validateAuthority(concurrentCodexAttach, concurrentPrior, record, { common, runId }))
const concurrentOtherAttach = { ...otherAttach, previous_authority_digest: concurrentOtherReserveDigest, parent_authority_digest: concurrentOtherReserveDigest }
assert.doesNotThrow(() => validateAuthority(concurrentOtherAttach, concurrentPrior, record, { common, runId }))
assert.throws(() => validateAuthority({ ...concurrentCodexAttach, parent_authority_digest: concurrentOtherReserveDigest }, concurrentPrior, record, { common, runId }), /reservation controls/)
const interleavedCodexRetry = { schema: 1, kind: 'reserve', captured_at: '2026-01-01T00:02:00Z', previous_authority_digest: otherAttachDigest,
  snapshot: { ...state, phase: 'reserved', attempt: 2, trigger_comment_id: null, requested_at: null } }
assert.doesNotThrow(() => validateAuthority(interleavedCodexRetry, retainedAuthorities(interleavedRecord, { common, runId }), interleavedRecord, { common, runId }))
const interleavedCodexRetryBytes = Buffer.from(`${JSON.stringify(interleavedCodexRetry)}\n`), interleavedCodexRetryDigest = digestBytes(interleavedCodexRetryBytes)
writeFileSync(join(runRoot, 'rulings', interleavedCodexRetryDigest), interleavedCodexRetryBytes)
const afterCodexRetry = { ...interleavedRecord, interventions: [...interleavedRecord.interventions, { kind: 'other', note: note('reserve', interleavedCodexRetryDigest) }] }
const otherRetrySource = { ...interleavedCodexRetry.snapshot, finder: otherFinder, first_trigger_comment_id: '300' }
assert.equal(retainedRetryReservation(afterCodexRetry, otherRetrySource, { common, runId }, otherAttachDigest), null)
const selectedOtherRetry = { ...interleavedCodexRetry, previous_authority_digest: interleavedCodexRetryDigest, parent_authority_digest: otherAttachDigest,
  snapshot: { ...interleavedCodexRetry.snapshot, finder: otherFinder, first_trigger_comment_id: '300' } }
const selectedOtherRetryBytes = Buffer.from(`${JSON.stringify(selectedOtherRetry)}\n`), selectedOtherRetryDigest = digestBytes(selectedOtherRetryBytes)
writeFileSync(join(runRoot, 'rulings', selectedOtherRetryDigest), selectedOtherRetryBytes)
const selectedRetryRecord = { ...afterCodexRetry, interventions: [...afterCodexRetry.interventions, { kind: 'other', note: note('reserve', selectedOtherRetryDigest) }] }
const selectedOtherSource = { ...selectedOtherRetry.snapshot }
assert.equal(retainedRetryReservation(selectedRetryRecord, selectedOtherSource, { common, runId }, otherAttachDigest).finder.slug, 'other-reviewer')
assert.equal(retainedRetryReservation(selectedRetryRecord, selectedOtherSource, { common, runId }, otherAttachDigest).attempt, 2)
assert.throws(() => authorityForEnvelope(record, { ...envelope, head: 'd'.repeat(40) }, { common, runId }), /current retained owner authority/)
assert.equal(authorityForEnvelope(record, { ...envelope, head: h3 }, { common, runId }).digest, terminalCarry3Digest)
assert.throws(() => authorityForEnvelope(record, envelope, { common, runId }), /current retained owner authority/)
assert.equal(retainedAuthorities({ ...record, interventions: [...record.interventions, { note: 'ordinary intervention prose' }] }, { common, runId }).length, 4)
assert.throws(() => retainedAuthorities({ ...record, interventions: [...record.interventions, { note: 'integration-review-authority v1 damaged' }] }, { common, runId }), /recognized retained authority intervention is malformed/)
assert.throws(() => retainedAuthorities({ ...record, interventions: [...record.interventions.slice(0, 3), { kind: 'asked', note: note('carry', terminalCarry3Digest) }] }, { common, runId }), /not an owner capture/)
const terminalCarry3Path = join(runRoot, 'rulings', terminalCarry3Digest)
unlinkSync(terminalCarry3Path)
assert.throws(() => retainedAuthorities(record, { common, runId }), /recognized retained authority ruling is missing/)
assert.throws(() => authorityForEnvelope(record, { ...envelope, head: h3 }, { common, runId }), /recognized retained authority ruling is missing/)
writeFileSync(terminalCarry3Path, terminalCarry3Bytes)
writeFileSync(terminalCarry3Path, Buffer.from('tampered'))
assert.throws(() => retainedAuthorities(record, { common, runId }), /ruling digest does not match/)
writeFileSync(terminalCarry3Path, terminalCarry3Bytes)
const badSchema = { ...carry3, schema: 2 }
const badSchemaBytes = Buffer.from(`${JSON.stringify(badSchema)}\n`), badSchemaDigest = digestBytes(badSchemaBytes)
writeFileSync(join(runRoot, 'rulings', badSchemaDigest), badSchemaBytes)
const badSchemaRecord = { ...record, interventions: [...record.interventions.slice(0, 3), { kind: 'other', note: note('carry', badSchemaDigest) }] }
assert.throws(() => retainedAuthorities(badSchemaRecord, { common, runId }), /invalid schema or snapshot/)
const invalidCarry = { ...carry3, snapshot: { ...carry3.snapshot, carry: { from_head: h1, attests_head: h3 } } }
const invalidCarryBytes = Buffer.from(`${JSON.stringify(invalidCarry)}\n`), invalidCarryDigest = digestBytes(invalidCarryBytes)
writeFileSync(join(runRoot, 'rulings', invalidCarryDigest), invalidCarryBytes)
const invalidCarryRecord = { ...record, interventions: [...record.interventions.slice(0, 3), { kind: 'other', note: note('carry', invalidCarryDigest) }] }
assert.throws(() => retainedAuthorities(invalidCarryRecord, { common, runId }), /ruling is invalid/)
assert.equal(retainedCarryReplay(record, carry2.snapshot, { common, runId }), null)
assert.equal(retainedCarryReplay(record, carry3.snapshot, { common, runId })?.carry?.attests_head, h3)
assert.throws(() => retainedCarryPredecessor(record, carry2.snapshot, { common, runId }), /retained carry predecessor/)
assert.equal(retainedCarryPredecessor(initialRecord, carry2.snapshot, { common, runId }, terminalAttachDigest).head, h1)
assert.equal(retainedCarryReplay(record, carry3.snapshot, { common, runId }, terminalCarry2Digest)?.carry?.attests_head, h3)
assert.equal(retainedCarryReplay(record, carry3.snapshot, { common, runId }, terminalCarry3Digest), null)
const poisonedCarryReport = { ...carry3.snapshot, finder: { slug: 'foreign' }, run_id: 'foreign-run',
  reserved_at: '1999-01-01T00:00:00Z', timeout_min: 1 }
assert.equal(retainedCarryReplay(record, poisonedCarryReport, { common, runId })?.carry?.attests_head, h3)
assert.equal(retainedCarryPredecessor(record, { ...poisonedCarryReport,
  carry: { from_head: h3, attests_head: 'e'.repeat(40) } }, { common, runId }).carry?.attests_head, h3)
writeFileSync(join(runRoot, 'passes', 'integration-r1-integrator.json'), JSON.stringify({
  run: { run_id: runId }, role: 'integrator', status: 'completed', head: h1,
  payload: { verdict: 'clean', codex_cycle: { head: h1, exit_code: 0, cycle: 1, attempt: 2, trigger_comment_id: '200' } },
}))
assert.throws(() => retainedCarryPredecessor(initialRecord, carry2.snapshot, { common, runId }), /matching admitted authenticated terminal receipt/)
writeFileSync(join(runRoot, 'passes', 'integration-r1-integrator.json'), JSON.stringify({
  run: { run_id: runId }, role: 'integrator', status: 'completed', head: h1,
  payload: { verdict: 'clean', codex_cycle: { head: h1, exit_code: 0, cycle: 1, attempt: 1, trigger_comment_id: '200' } },
}))
const findingsAttach = { ...attach, snapshot: { ...terminalState, last_reviewed_verdict: 'findings' } }
const findingsBytes = Buffer.from(JSON.stringify(findingsAttach) + '\n'), findingsDigest = digestBytes(findingsBytes)
writeFileSync(join(runRoot, 'rulings', findingsDigest), findingsBytes)
const findingsRecord = { ...record, interventions: [
  { kind: 'other', note: note('reserve', reserveDigest) }, { kind: 'other', note: note('attach', findingsDigest) },
] }
const findingsCarryScratch = retainedCarryPredecessor(findingsRecord,
  { ...carry2.snapshot, last_reviewed_verdict: 'findings' }, { common, runId })
assert.equal(findingsCarryScratch.last_reviewed_verdict, 'clean')
const retainedFindings = retainedAuthorities(findingsRecord, { common, runId })
  .find((entry) => entry.kind === 'attach').authority.snapshot
assert.equal(retainedFindings.last_reviewed_verdict, 'findings')
assert.equal(retainedFindings.last_reviewed_base_sha, terminalState.last_reviewed_base_sha)
assert.deepEqual(retainedFindings.finder, terminalState.finder)
writeFileSync(join(runRoot, 'passes', 'integration-r2-integrator.json'), JSON.stringify({
  run: { run_id: runId }, role: 'integrator', status: 'completed', head: h1,
  payload: { verdict: 'clean', codex_cycle: { head: h1, exit_code: 0, cycle: 1, attempt: 1, trigger_comment_id: '200' } },
}))
const corroboratingRecord = { ...initialRecord, receipts: [
  { kind: 'pass', file: 'integration-r1-integrator' }, { kind: 'pass', file: 'integration-r2-integrator' },
] }
assert.equal(retainedCarryPredecessor(corroboratingRecord, carry2.snapshot, { common, runId }).head, h1)
assert.doesNotThrow(() => validateAuthority({ ...carry2, snapshot: { ...carry2.snapshot, charged_cycles: 0, exempt_cycles: 1 } },
  [{ kind: 'reserve', digest: reserveDigest, authority: reserve }, { kind: 'attach', digest: terminalAttachDigest, authority: attach }], record, { common, runId }))
assert.throws(() => validateAuthority({ ...carry2, snapshot: { ...carry2.snapshot, first_trigger_comment_id: '50' } },
  [{ kind: 'reserve', digest: reserveDigest, authority: reserve }, { kind: 'attach', digest: terminalAttachDigest, authority: attach }], record, { common, runId }), /predecessor request controls/)
assert.throws(() => validateAuthority({ ...carry2, snapshot: { ...carry2.snapshot, requested_at: '2025-12-31T23:00:00Z' } },
  [{ kind: 'reserve', digest: reserveDigest, authority: reserve }, { kind: 'attach', digest: terminalAttachDigest, authority: attach }], record, { common, runId }), /predecessor request controls/)
assert.equal(passAttestsCheckerCycle({ head: h2, payload: { codex_cycle: { carried: { origin_head: h1, attests_head: h2 } } } },
  { head: h1, carry: { attests_head: h3 } }), true)
assert.equal(passAttestsCheckerCycle({ head: h2, payload: { codex_cycle: { carried: { origin_head: h1, attests_head: h3 } } } },
  { head: h1 }), false)

// An old head-bound receipt remains admission evidence, but it cannot create
// a first carry without an owner-retained request/base capture.
const legacyCarry = { schema: 1, kind: 'carry', captured_at: '2026-01-01T00:00:00Z', previous_authority_digest: null,
  snapshot: { ...state, carry: { from_head: h1, attests_head: h2 } } }
assert.throws(() => validateAuthority(legacyCarry, [], { interventions: [] }, { common, runId }), /origin or immediate predecessor/)
const retryReserve = { schema: 1, kind: 'reserve', captured_at: '2026-01-01T00:02:00Z', previous_authority_digest: terminalAttachDigest,
  snapshot: { ...state, phase: 'reserved', attempt: 2, trigger_comment_id: null, requested_at: null } }
const retryPrior = [{ kind: 'reserve', digest: reserveDigest, authority: reserve }, { kind: 'attach', digest: terminalAttachDigest, authority: attach }]
assert.doesNotThrow(() => validateAuthority(retryReserve, retryPrior, record, { common, runId }))
const shortOrigin = { ...attach, snapshot: { ...attach.snapshot, timeout_min: 5 } }
const shortPrior = [{ kind: 'reserve', digest: reserveDigest, authority: reserve }, { kind: 'attach', digest: terminalAttachDigest, authority: shortOrigin }]
assert.doesNotThrow(() => validateAuthority({ ...retryReserve, snapshot: { ...retryReserve.snapshot, timeout_min: 5 } }, shortPrior, record, { common, runId }))
assert.throws(() => validateAuthority({ ...retryReserve, snapshot: { ...retryReserve.snapshot, first_trigger_comment_id: '50' } }, retryPrior, record, { common, runId }), /retained first-request controls/)
assert.throws(() => validateAuthority({ ...retryReserve, snapshot: { ...retryReserve.snapshot, finder: { ...finder, clean_verdict: 'drifted' } } }, retryPrior, record, { common, runId }), /retry reserve authority/)
// A historical origin supports a same-cycle retry, but cannot revive it after
// the same finder has advanced to a later cycle.
const advancedReserve = { schema: 1, kind: 'reserve', captured_at: '2026-01-01T00:03:00Z', previous_authority_digest: terminalAttachDigest,
  snapshot: { ...reserve.snapshot, charged_cycles: 2 } }
const advancedPrior = [...retryPrior, { kind: 'reserve', digest: 'e'.repeat(64), authority: advancedReserve }]
assert.throws(() => validateAuthority({ ...retryReserve, previous_authority_digest: 'e'.repeat(64) }, advancedPrior, record, { common, runId }), /current cycle frontier/)

const requestedFinder = { slug: 'copilot-cloud', actor_id: '175728472', trigger_mechanism: 'requested-reviewer' }
const requestedReserve = { ...reserve, snapshot: { ...reserve.snapshot, finder: requestedFinder } }
const requestedReserveDigest = digestBytes(Buffer.from(`${JSON.stringify(requestedReserve)}\n`))
const requestedAttach = { ...attach, previous_authority_digest: requestedReserveDigest,
  snapshot: { ...terminalState, finder: requestedFinder, trigger_comment_id: null, first_trigger_comment_id: null,
    requested_at: '2026-01-01T00:01:00Z', first_requested_at: '2026-01-01T00:01:00Z' } }
assert.doesNotThrow(() => validateAuthority(requestedAttach, [{ kind: 'reserve', digest: requestedReserveDigest, authority: requestedReserve }], null, { common, runId }))
assert.throws(() => validateAuthority({ ...requestedAttach, snapshot: { ...requestedAttach.snapshot, first_requested_at: null } }, [{ kind: 'reserve', digest: requestedReserveDigest, authority: requestedReserve }], null, { common, runId }), /attached trigger/)

// Requested-reviewer passes may omit the trigger id because their request
// has no comment. Exercise the public catch-up receipt guard with that pass.
const requestedRoot = join(process.env.AUTH_UNIT_DIR, 'requested-receipt')
mkdirSync(join(requestedRoot, 'passes'), { recursive: true })
writeFileSync(join(requestedRoot, 'run.json'), JSON.stringify({
  run_id: runId, pr_bindings: record.pr_bindings,
  receipts: [{ kind: 'pass', file: 'integration-r1-integrator' }],
}))
const requestedStatePath = join(requestedRoot, 'state.json')
writeFileSync(requestedStatePath, JSON.stringify({ ...requestedAttach.snapshot, run_id: runId }))
const requestedPass = {
  run: { run_id: runId }, role: 'integrator', status: 'completed', head: h1,
  payload: { verdict: 'clean', finder_cycles: [
    { finder: requestedFinder.slug, head: h1, exit_code: 0, cycle: 1, attempt: 1 },
  ] },
}
const requireRequestedReceipt = () => spawnSync(process.execPath,
  [process.env.AUTHORITY, 'require-receipt', requestedRoot, requestedStatePath], { encoding: 'utf8' })
for (const triggerId of [undefined, null, '999']) {
  requestedPass.payload.finder_cycles[0].trigger_comment_id = triggerId
  writeFileSync(join(requestedRoot, 'passes', 'integration-r1-integrator.json'), JSON.stringify(requestedPass))
  const result = requireRequestedReceipt()
  if (triggerId == null) assert.equal(result.status, 0, result.stderr)
  else {
    assert.equal(result.status, 1)
    assert.match(result.stderr, /integration-receipt-required/, JSON.stringify(result))
  }
}
console.log('require-receipt accepts absent/null requested-reviewer trigger ids and refuses mismatches')

// A symlinked CLI must enforce the same receipt boundary as the real path.
const authorityLink = join(process.env.AUTH_UNIT_DIR, 'authority-link.mjs')
symlinkSync(process.env.AUTHORITY, authorityLink)
for (const entry of [process.env.AUTHORITY, authorityLink]) {
  writeFileSync(join(requestedRoot, 'run.json'), JSON.stringify({
    run_id: runId, pr_bindings: record.pr_bindings, receipts: [],
  }))
  const missing = spawnSync(process.execPath,
    [entry, 'require-receipt', requestedRoot, requestedStatePath], { encoding: 'utf8' })
  assert.equal(missing.status, 1, missing.stderr)
  assert.match(missing.stderr, /integration-receipt-required/)
  requestedPass.payload.finder_cycles[0].trigger_comment_id = null
  writeFileSync(join(requestedRoot, 'passes', 'integration-r1-integrator.json'), JSON.stringify(requestedPass))
  writeFileSync(join(requestedRoot, 'run.json'), JSON.stringify({
    run_id: runId, pr_bindings: record.pr_bindings,
    receipts: [{ kind: 'pass', file: 'integration-r1-integrator' }],
  }))
  const receipted = spawnSync(process.execPath,
    [entry, 'require-receipt', requestedRoot, requestedStatePath], { encoding: 'utf8' })
  assert.equal(receipted.status, 0, receipted.stderr)
}
console.log('real and symlinked require-receipt enforce missing receipts and accept valid receipts')

// These two distinct, equal-length JSON bodies have the same POSIX cksum:
// 2635492108-38. A caller-writable checker state carrying that checksum must
// not let an adjudication of the first body settle the live second body.
const collisionA = 'review body e94d71764d5f3e558c523e6a'
const collisionB = 'review body 2153b23429bc42dafa7a0b9d'
const ghBin = join(process.env.AUTH_UNIT_DIR, 'gh-bin')
mkdirSync(ghBin, { recursive: true })
const ghStub = join(ghBin, 'gh')
writeFileSync(ghStub, `#!/usr/bin/env node\nconsole.log(JSON.stringify({id:77,body:process.env.AUTH_LIVE_BODY,user:{id:Number(process.env.AUTH_LIVE_ACTOR ?? 199175422)},issue_url:'https://api.github.com/repos/example/repo/issues/1'}))\n`)
chmodSync(ghStub, 0o755)
process.env.PATH = `${ghBin}:${process.env.PATH}`
mkdirSync(join(runRoot, 'adjudications'), { recursive: true })
writeFileSync(join(runRoot, 'passes', 'integration-r9-integrator.json'), JSON.stringify({
  run: { run_id: runId }, role: 'integrator', status: 'completed', head: h1,
  payload: { findings: [{ id: 'integration-r9-codex-cloud-1', source_id: '77', body: collisionA }] },
}))
writeFileSync(join(runRoot, 'adjudications', 'integration-r9.json'), JSON.stringify({
  run_id: runId, stage: 'integration', round: 9, reviewed_head: h1,
  adjudications: [{ finding_id: 'integration-r9-codex-cloud-1', disposition: 'decline' }],
}))
const collisionRecord = { run_id: runId, receipts: [{ kind: 'pass', file: 'integration-r9-integrator' }], settlements: [] }
const collisionState = { repo: 'example/repo', pr: 1, head: h1, settled: [{ surface: 'comment', id: 77, disposition: 'declined', content_fingerprint: `fixture|2635492108-38` }] }
process.env.AUTH_LIVE_BODY = collisionB
assert.deepEqual(trustedSettlements(collisionState, collisionRecord, runRoot), [])
process.env.AUTH_LIVE_BODY = collisionA
assert.equal(trustedSettlements(collisionState, collisionRecord, runRoot).length, 1)
const customSettlementState = { ...collisionState, finder: otherFinder }
process.env.AUTH_LIVE_ACTOR = '42'
assert.equal(trustedSettlements(customSettlementState, collisionRecord, runRoot).length, 1)
process.env.AUTH_LIVE_ACTOR = '199175422'
assert.deepEqual(trustedSettlements(customSettlementState, collisionRecord, runRoot), [])
process.env.AUTH_LIVE_ACTOR = '42'
assert.deepEqual(trustedSettlements(customSettlementState, { ...collisionRecord, receipts: [] }, runRoot), [])
process.env.AUTH_LIVE_BODY = collisionB
assert.deepEqual(trustedSettlements(customSettlementState, collisionRecord, runRoot), [])
console.log('custom finder settlement authenticates its own actor, receipt and exact live body OK')
// #1630: checker history stays a distinct immutable evidence type. The
// historical reader and both debt guards consume the same admitted bytes.
const { checkerCycleHistory, terminalReviewHistory } = await import(new URL('./checker-cycle-history.mjs', pathToFileURL(process.env.AUTHORITY)))
const checkerReserve = { ...reserve, snapshot: { ...reserve.snapshot, run_id: runId } }
const checkerReserveBytes = Buffer.from(JSON.stringify(checkerReserve)), checkerReserveDigest = digestBytes(checkerReserveBytes)
writeFileSync(join(runRoot, 'rulings', checkerReserveDigest), checkerReserveBytes)
const checkerAttach = { ...attach, previous_authority_digest: checkerReserveDigest, snapshot: { ...attach.snapshot, run_id: runId } }
const checkerAttachBytes = Buffer.from(JSON.stringify(checkerAttach)), checkerAttachDigest = digestBytes(checkerAttachBytes)
writeFileSync(join(runRoot, 'rulings', checkerAttachDigest), checkerAttachBytes)
mkdirSync(join(runRoot, 'checker-cycles'), { recursive: true })
const checkerReceipt = { schema: 1, kind: 'checker-cycle', run_id: runId, initiated_by: 'human',
  head: h1, captured_at: '2026-01-01T00:02:00Z', authority_digest: checkerAttachDigest,
  cycle: { head: h1, cycle: 1, charged: 1, exempt: 0, attempt: 1, trigger_comment_id: '200', exit_code: 0,
    accepted: { surface: 'comment', id: '901', reviewed_commit: h1 } } }
const checkerBytes = Buffer.from(JSON.stringify(checkerReceipt)), checkerDigest = digestBytes(checkerBytes)
const checkerFile = join(runRoot, 'checker-cycles', `${checkerDigest}.json`)
writeFileSync(checkerFile, checkerBytes)
const checkerRecord = { ...initialRecord, initiated_by: 'human', started_at: '2026-01-01T00:00:00Z', receipts: [],
  interventions: [{ kind: 'other', note: note('reserve', checkerReserveDigest) }, { kind: 'other', note: note('attach', checkerAttachDigest) }],
  checker_cycle_receipts: [{ digest: checkerDigest, at: checkerReceipt.captured_at }] }
assert.equal(checkerCycleHistory(checkerRecord, runRoot).length, 1)
assert.deepEqual(terminalReviewHistory(checkerRecord, runRoot).map((item) => item.source), ['checker'])
assert.doesNotThrow(() => assertTerminalReviewReceipted(checkerRecord, { ...terminalState, run_id: runId }, { recordDir: runRoot }))
assert.throws(() => checkerCycleHistory({ ...checkerRecord, interventions: [] }, runRoot), /not bound/)
assert.throws(() => checkerCycleHistory({ ...checkerRecord, checker_cycle_receipts: [checkerRecord.checker_cycle_receipts[0], checkerRecord.checker_cycle_receipts[0]] }, runRoot), /exactly one/)
for (const mutation of [
  (r) => { r.run_id = 'foreign-run' }, (r) => { r.head = h2 },
  (r) => { r.cycle.cycle = 2 }, (r) => { r.cycle.charged = 0; r.cycle.exempt = 1 },
  (r) => { r.cycle.trigger_comment_id = '999' }, (r) => { r.cycle.exit_code = 10 },
  (r) => { r.authority_digest = '0'.repeat(64) },
]) {
  const changed = structuredClone(checkerReceipt)
  mutation(changed)
  const bytes = Buffer.from(JSON.stringify(changed)), digest = digestBytes(bytes)
  writeFileSync(join(runRoot, 'checker-cycles', `${digest}.json`), bytes)
  assert.throws(() => checkerCycleHistory({ ...checkerRecord,
    checker_cycle_receipts: [{ digest, at: changed.captured_at }] }, runRoot), /not bound/)
}
writeFileSync(checkerFile, Buffer.concat([checkerBytes, Buffer.from('\n')]))
assert.throws(() => checkerCycleHistory(checkerRecord, runRoot), /digest mismatch/)
writeFileSync(checkerFile, checkerBytes)
unlinkSync(checkerFile)
assert.throws(() => checkerCycleHistory(checkerRecord, runRoot), /ENOENT/)
writeFileSync(checkerFile, checkerBytes)
console.log('checker receipt history rejects missing, altered, cross-run and inconsistent evidence without synthetic role results')

console.log('integrator owner authority authentication OK')
NODE

# The receipt boundary must turn malformed legacy checker state into an
# ordinary validator diagnostic.  Use the production resolver and a valid
# integrator envelope so this exercises the public strict-validator path,
# rather than only the internal authority helper.  The supported object-shaped
# legacy fixture above remains accepted by conservativeLegacyControls.
legacy_context="$tmp/legacy-diagnostic-context"
mkdir -p "$legacy_context/record"
node "$asset_dir/devflow-policy.mjs" resolve --policy "$asset_dir/../../../../../.devflow.toml" \
    --registry "$asset_dir/../../../../../agent-registry.json" --taskfile-dir "$asset_dir/../../../../.." --json \
    >"$legacy_context/record/policy.json"
jq '.run.run_id = "legacy-diagnostic"' \
    "$asset_dir/../../../../schemas/fixtures/result.integrator.schema/valid/verdict-clean.json" \
    >"$legacy_context/envelope.json"
printf '%s\n' '{"run_id":"legacy-diagnostic","pr_bindings":[{"number":1,"url":"https://github.com/example/repo/pull/1"}]}' \
    >"$legacy_context/record/run.json"
printf '%s\n' '[]' >"$legacy_context/known.json"

for malformed_state in 'null' '[]' '"scalar"' '{}'; do
    printf '%s\n' "$malformed_state" >"$legacy_context/state.json"
    if diagnostic="$(node "$asset_dir/validate-result-schemas.mjs" integrator "$legacy_context/envelope.json" \
        --receipt --run-id legacy-diagnostic --initiated-by human --known-ids "$legacy_context/known.json" \
        --integrator-record "$legacy_context/record/run.json" --codex-state "$legacy_context/state.json" \
        --codex-repo-dir "$asset_dir/../../../../.." 2>&1)"; then
        fail "strict validator accepted malformed legacy state $malformed_state"
    fi
    case "$diagnostic" in
    *'FAIL: $result.payload.codex_cycle: cannot derive conservative legacy checker controls:'*) ;;
    *) fail "malformed legacy state $malformed_state did not produce the containment diagnostic: $diagnostic" ;;
    esac
    case "$diagnostic" in
    *'integrator-review-authority.mjs:'* | *'Error:'*)
        fail "malformed legacy state $malformed_state escaped with a stack trace: $diagnostic"
        ;;
    esac
done
echo "public strict validator contains malformed legacy checker-state diagnostics"

# Exercise mirror disagreement through receipt authentication, with the
# external checker and GitHub reads stubbed but the real registry parser used.
mirror_bin="$tmp/mirror-bin"
mkdir -p "$mirror_bin"
cat >"$mirror_bin/gh" <<'STUB'
#!/bin/bash
if [ "$1" = pr ]; then
    printf '%040d\n' 1
else
    base64 <"$MIRROR_REGISTRY"
fi
STUB
cat >"$mirror_bin/bash" <<'STUB'
#!/bin/bash
case "${1:-}:${2:-}" in
*check-codex-cloud-review.sh:check) printf '%s\n' '{"status":"clean","attempt":1}' ;;
*check-codex-cloud-review.sh:ci-split) printf '%s\n' '{}' ;;
*) exec /bin/bash "$@" ;;
esac
STUB
chmod +x "$mirror_bin/gh" "$mirror_bin/bash"
PATH="$mirror_bin:$PATH" MIRROR_REGISTRY="$asset_dir/../../../../../agent-registry.json" \
    MIRROR_POLICY="$legacy_context/record/policy.json" MIRROR_ROOT="$asset_dir/../../../../.." \
    MIRROR_ASSET="$asset_dir/lib/integrator-receipt-auth.mjs" MIRROR_TMP="$tmp" node --input-type=module <<'NODE'
import assert from 'node:assert/strict'
import { readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'
const { authenticateIntegratorReceipt } = await import(pathToFileURL(process.env.MIRROR_ASSET).href)
const head = 'a'.repeat(40)
const cycle = { head, cycle: 1, charged: 1, exempt: 0, attempt: 1, trigger_comment_id: '200', exit_code: 0 }
const envelope = { run: { run_id: 'mirror-test' }, head, payload: {
  codex_cycle: cycle, finder_cycles: [{ finder: 'codex-cloud', ...cycle, charged: 2 }],
} }
const record = { run_id: 'mirror-test', pr_bindings: [{ number: 1, url: 'https://github.com/example/repo/pull/1' }] }
const stateFile = join(process.env.MIRROR_TMP, 'mirror-state.json')
writeFileSync(stateFile, JSON.stringify({ repo: 'example/repo', pr: 1, head, phase: 'attached',
  charged_cycles: 1, exempt_cycles: 0, attempt: 1, trigger_comment_id: '200' }))
const errors = authenticateIntegratorReceipt(envelope, { record,
  policy: JSON.parse(readFileSync(process.env.MIRROR_POLICY)), stateFile, repoDir: process.env.MIRROR_ROOT })
assert(errors.some((error) => error.includes('must exactly mirror codex_cycle')), errors.join('\n'))
console.log('receipt authentication refuses a mismatched Codex mirror')
// harmon-devkit#2406: a record written before the reader had a cross-role floor
// (a companion below the implementer) still replays at receipt admission.
const preFloor = JSON.parse(readFileSync(process.env.MIRROR_POLICY))
Object.assign(preFloor.roles.reviewer, { tier: 'economy', profile_tier: 'economy' })
const replayed = authenticateIntegratorReceipt(envelope, { record, policy: preFloor, stateFile, repoDir: process.env.MIRROR_ROOT })
assert.deepEqual(replayed, errors, replayed.join('\n'))
console.log('receipt authentication replays a record from before the cross-role floor')
NODE

# Bound pre-cycle retrieval to the two retained comment IDs before Node buffers
# the CLI output. Unrelated comments span more than execFileSync's 1 MiB default.
AUTH_ASSET="$asset_dir/lib/integrator-receipt-auth.mjs" AUTH_LARGE_DIR="$tmp/large-comments" node --input-type=module <<'NODE'
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { chmodSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { spawnSync } from 'node:child_process'
import { pathToFileURL } from 'node:url'

const { authenticatePreCycleRemediation } = await import(pathToFileURL(process.env.AUTH_ASSET).href)
const root = process.env.AUTH_LARGE_DIR
const bin = join(root, 'bin')
mkdirSync(bin, { recursive: true })
const sourceBody = '**P1** recovery finding'
const head = spawnSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).stdout.trim()
const attestation = { disposition: 'fix', finding_id: 'pre-cycle-fixture-1', source_comment_id: 7001,
  fixed_head: head, original_priority: 'P1', adjudicated_priority: 'P1' }
const replyBody = `<!-- dev-flow-pre-cycle-remediation: ${JSON.stringify(attestation)} -->`
const source = { id: 7001, user: { id: 42 }, commit_id: head, created_at: '2026-01-01T00:00:00Z',
  updated_at: '2026-01-01T00:00:00Z', body: sourceBody }
const reply = { id: 7002, in_reply_to_id: 7001, user: { id: 37220977 }, commit_id: head,
  created_at: '2026-01-01T00:01:00Z', updated_at: '2026-01-01T00:01:00Z', body: replyBody }
writeFileSync(join(root, 'comments.json'), JSON.stringify([[source, { id: 8000, body: 'x'.repeat(1200000) }], [reply]]))
const stub = join(bin, 'gh')
writeFileSync(stub, `#!/usr/bin/env node
const fs = require('fs')
const args = process.argv.slice(2)
if (args.includes('--slurp') && (args.includes('--jq') || args.includes('--template'))) {
  console.error('the \`--slurp\` option is not supported with \`--jq\` or \`--template\`')
  process.exit(1)
}
if (args[0] === 'pr' && args[1] === 'view') { console.log(process.env.AUTH_BASE); process.exit(0) }
if (args[0] === 'api' && args[1].includes('/contents/agent-registry.json')) {
  console.log(Buffer.from(fs.readFileSync(process.env.AUTH_REGISTRY)).toString('base64')); process.exit(0)
}
const pages = JSON.parse(fs.readFileSync(process.env.AUTH_FIXTURE, 'utf8'))
const index = args.indexOf('--jq')
if (index >= 0) {
  const query = args[index + 1]
  if (!query.includes('7001') || !query.includes('7002')) process.exit(8)
  for (const page of pages) {
    for (const item of page.filter(item => item.id === 7001 || item.id === 7002)) {
      process.stdout.write(JSON.stringify(item) + '\\n')
    }
  }
} else {
  process.stdout.write(JSON.stringify(pages))
}
`)
chmodSync(stub, 0o755)
process.env.PATH = `${bin}:${process.env.PATH}`
process.env.AUTH_FIXTURE = join(root, 'comments.json')
process.env.AUTH_BASE = spawnSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).stdout.trim()
process.env.AUTH_REGISTRY = join(root, 'registry.json')
writeFileSync(process.env.AUTH_REGISTRY,
  spawnSync('git', ['show', 'HEAD:agent-registry.json'], { encoding: 'utf8' }).stdout)
const digest = body => `sha256:${createHash('sha256').update(body, 'utf8').digest('hex')}`
const pre = { finding_id: 'pre-cycle-fixture-1', original_priority: 'P1', adjudicated_priority: 'P1',
  source: { comment_id: 7001, author_actor_id: 42, created_at: source.created_at, updated_at: source.updated_at,
    head, body_digest: digest(sourceBody) },
  verification: { head, reply_id: 7002, author_actor_id: 37220977, created_at: reply.created_at,
    updated_at: reply.updated_at, body_digest: digest(replyBody) } }
const unsupported = spawnSync(stub, ['api', '--paginate', '--slurp', '--jq', '.',
  'repos/evanharmon1/harmon-devkit/pulls/1/comments?per_page=100'], { encoding: 'utf8' })
assert.equal(unsupported.status, 1)
assert.equal(unsupported.stderr.trim(), 'the `--slurp` option is not supported with `--jq` or `--template`')
const authenticate = () => authenticatePreCycleRemediation(pre,
  { record: { pr_bindings: [{ number: 1, url: 'https://github.com/evanharmon1/harmon-devkit/pull/1' }] }, repoDir: process.cwd() })
assert.deepEqual(authenticate(), [])
for (const [name, change, expected] of [
  ['missing evidence', pages => { pages[0] = pages[0].filter(item => item.id !== 7001) }, /^.*source: paginated review comment does not match the retained id, actor, commit\/original_commit, timestamp, and digest$/m],
  ['altered body', pages => { pages[0][0].body += ' altered' }, /^.*source: paginated review comment does not match the retained id, actor, commit\/original_commit, timestamp, and digest$/m],
  ['mismatched author', pages => { pages[0][0].user.id = 999 }, /^.*source: paginated review comment does not match the retained id, actor, commit\/original_commit, timestamp, and digest$/m],
  ['incorrect thread', pages => { pages[1][0].in_reply_to_id = 8000 }, /verification/],
]) {
  const pages = JSON.parse(readFileSync(process.env.AUTH_FIXTURE, 'utf8'))
  change(pages)
  writeFileSync(process.env.AUTH_FIXTURE, JSON.stringify(pages))
  assert.match(authenticate().join('\n'), expected, name)
  writeFileSync(process.env.AUTH_FIXTURE, JSON.stringify([[source, { id: 8000, body: 'x'.repeat(1200000) }], [reply]]))
}
console.log('pre-cycle authentication filters large paginated responses and fails closed for missing, altered, mismatched-author, and misthreaded evidence')
NODE

# The legacy-terminal commit read projects the sha in gh, so a commit response
# larger than execFileSync's 1 MiB default still authenticates by sha alone.
AUTH_ASSET="$asset_dir/lib/integrator-receipt-auth.mjs" AUTH_COMMIT_DIR="$tmp/large-commit" node --input-type=module <<'NODE'
import assert from 'node:assert/strict'
import { chmodSync, mkdirSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const { headFromReviewedCommit } = await import(pathToFileURL(process.env.AUTH_ASSET).href)
const bin = join(process.env.AUTH_COMMIT_DIR, 'bin')
mkdirSync(bin, { recursive: true })
const head = 'a'.repeat(40)
writeFileSync(join(bin, 'gh'), `#!/usr/bin/env node
const { execFileSync } = require('child_process')
const args = process.argv.slice(2)
if (args[0] !== 'api' || args[1] !== 'repos/example/repo/commits/aaaaaaa') process.exit(8)
const commit = JSON.stringify({ sha: '${head}', files: [{ patch: 'x'.repeat(1200000) }] })
const jq = args.indexOf('--jq')
process.stdout.write(jq < 0 ? commit : execFileSync('jq', ['-c', args[jq + 1]], { input: commit }))
`)
chmodSync(join(bin, 'gh'), 0o755)
process.env.PATH = `${bin}:${process.env.PATH}`
const body = '**Reviewed commit:** `aaaaaaa`'
for (const [name, expected, error] of [
  ['valid reviewed commit', head, null],
  ['mismatched sha', 'b'.repeat(40), /legacy terminal source names a different immutable commit/],
]) {
  if (error) assert.throws(() => headFromReviewedCommit(body, 'example/repo', expected), error, name)
  else assert.doesNotThrow(() => headFromReviewedCommit(body, 'example/repo', expected), name)
}
console.log('legacy-terminal commit read projects the sha from a >1 MiB response and fails closed on a mismatched sha')
NODE

# #1940: a receipted quota-exhausted (exit 15) cycle discharges remediation
# debt only when the caller classifies that finder in its advisoryFinders set.
AUTHORITY="$asset_dir/lib/integrator-review-authority.mjs" \
    AUTH_QUOTA_DIR="$tmp/quota-advisory" \
    node --input-type=module <<'NODE'
import assert from 'node:assert/strict'
import { mkdirSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const { assertRemediationReviewSettled, digestBytes, retainedAuthorities, unreceiptedReviewReservations } =
  await import(pathToFileURL(process.env.AUTHORITY).href)

const h1 = 'a'.repeat(40)
const common = join(process.env.AUTH_QUOTA_DIR, 'common')
mkdirSync(common, { recursive: true })

const cases = [
  {
    name: 'advisory non-codex finder exit 15 is discharged once receipted',
    slug: 'greptile',
    advisoryFinders: new Set(['greptile']),
    receiptExit: 15,
    expectedDebts: 0,
  },
  {
    name: 'advisory codex-cloud finder exit 15 is discharged once receipted',
    slug: 'codex-cloud',
    advisoryFinders: new Set(['codex-cloud']),
    receiptExit: 15,
    expectedDebts: 0,
  },
  {
    name: 'gating finder stays a debt even when another finder is in advisoryFinders',
    slug: 'greptile',
    advisoryFinders: new Set(['codex-cloud']),
    receiptExit: 15,
    expectedDebts: 1,
  },
  {
    name: 'empty advisoryFinders treats every finder as gating on exit 15',
    slug: 'codex-cloud',
    advisoryFinders: new Set(),
    receiptExit: 15,
    expectedDebts: 1,
  },
  {
    name: 'omitted advisoryFinders fails closed to gating on exit 15',
    slug: 'greptile',
    omitAdvisory: true,
    receiptExit: 15,
    expectedDebts: 1,
  },
  {
    name: 'advisory finder exit 13 remains an outstanding debt',
    slug: 'greptile',
    advisoryFinders: new Set(['greptile']),
    receiptExit: 13,
    expectedDebts: 1,
  },
  {
    name: 'advisory finder exit 14 remains an outstanding debt',
    slug: 'greptile',
    advisoryFinders: new Set(['greptile']),
    receiptExit: 14,
    expectedDebts: 1,
  },
  {
    name: 'unreceipted advisory reservation remains an outstanding debt',
    slug: 'greptile',
    advisoryFinders: new Set(['greptile']),
    receiptExit: null,
    expectedDebts: 1,
  },
  {
    name: 'retry attempt-2 reservation stays unreceipted when only attempt 1 exited 15',
    slug: 'greptile',
    advisoryFinders: new Set(['greptile']),
    receiptExit: 15,
    reserveAttempt: 2,
    expectedDebts: 1,
  },
]

for (const [index, tc] of cases.entries()) {
  const runId = `quota-case-${index}`
  const runRoot = join(common, 'dev-flow-v2', 'runs', runId)
  mkdirSync(join(runRoot, 'rulings'), { recursive: true })
  mkdirSync(join(runRoot, 'passes'), { recursive: true })

  const finder = tc.slug === 'codex-cloud'
    ? { slug: 'codex-cloud', actor_id: '199175422', clean_verdict: 'clean' }
    : { slug: tc.slug, actor_id: '165735046', clean_verdict: 'clean' }
  const baseState = {
    repo: 'example/repo', pr: 1, head: h1, phase: 'reserved',
    trigger_comment_id: null, first_trigger_comment_id: null,
    requested_at: null, timeout_min: 15, charged_cycles: 1, exempt_cycles: 0,
    attempt: 1, run_id: runId, reserved_at: '2026-01-01T00:00:00Z', finder,
  }

  const interventions = []
  const writeRuling = (kind, snapshot, prev = null) => {
    const ruling = { schema: 1, kind, captured_at: '2026-01-01T00:01:00Z', previous_authority_digest: prev, snapshot }
    const bytes = Buffer.from(`${JSON.stringify(ruling)}\n`)
    const digest = digestBytes(bytes)
    writeFileSync(join(runRoot, 'rulings', digest), bytes)
    interventions.push({
      kind: 'other',
      note: `integration-review-authority v1 ${kind} sha256=${digest} [ruling dev-flow-v2/runs/${runId}/rulings/${digest} sha256=${digest}]`,
    })
    return digest
  }

  const d1 = writeRuling('reserve', baseState, null)
  const attached = {
    ...baseState, phase: 'attached', trigger_comment_id: '200', first_trigger_comment_id: '200',
    requested_at: '2026-01-01T00:01:00Z', quota_exhausted_at: '2026-01-01T00:02:00Z',
  }
  const d2 = writeRuling('attach', attached, d1)
  let liveState = attached
  if (tc.reserveAttempt === 2) {
    const retryReserve = {
      ...baseState, attempt: 2, first_trigger_comment_id: '200', reserved_at: '2026-01-01T00:03:00Z',
    }
    writeRuling('reserve', retryReserve, d2)
    liveState = retryReserve
  }

  const receipts = []
  if (tc.receiptExit !== null) {
    const cyclePayload = { head: h1, cycle: 1, charged: 1, exempt: 0, attempt: 1, trigger_comment_id: '200', exit_code: tc.receiptExit }
    const payload = tc.slug === 'codex-cloud'
      ? { verdict: 'escalate', codex_cycle: cyclePayload, finder_cycles: [{ finder: 'codex-cloud', ...cyclePayload }] }
      : { verdict: 'escalate', codex_cycle: null, finder_cycles: [{ finder: tc.slug, ...cyclePayload }] }
    writeFileSync(join(runRoot, 'passes', 'integration-r1-integrator.json'), JSON.stringify({
      run: { run_id: runId }, role: 'integrator', status: 'completed', head: h1, payload,
    }))
    receipts.push({ kind: 'pass', file: 'integration-r1-integrator' })
  }

  const record = {
    run_id: runId,
    pr_bindings: [{ number: 1, url: 'https://github.com/example/repo/pull/1' }],
    interventions,
    receipts,
  }
  const options = {
    recordDir: runRoot,
    ...(tc.omitAdvisory ? {} : { advisoryFinders: tc.advisoryFinders }),
  }
  const entries = retainedAuthorities(record, { common, runId })
  const debts = unreceiptedReviewReservations(record, entries, options)
  const expectedDebtCount = tc.reserveAttempt === 2 ? 1 : tc.expectedDebts
  assert.equal(debts.length, expectedDebtCount, `${tc.name}: unexpected debt count`)
  if (tc.expectedDebts === 0) {
    assert.doesNotThrow(() => assertRemediationReviewSettled(record, liveState, entries, options), tc.name)
  } else {
    assert.throws(() => assertRemediationReviewSettled(record, liveState, entries, options), /integration-receipt-required/, tc.name)
  }
}
console.log('advisory quota-exhausted (exit 15) remediation debt discharge checks OK')
NODE

# Verify lib/integrator-review-authority.mjs loads and behaves consistently when lib/ is copied standalone without ../devflow-policy.mjs.
standalone_dir="$tmp/standalone-lib"
mkdir -p "$standalone_dir"
cp -R "${asset_dir}/lib" "$standalone_dir/lib"
STANDALONE_DIR="$standalone_dir" \
    node --input-type=module <<'NODE'
import assert from 'node:assert/strict'
import { mkdirSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const standaloneDir = process.env.STANDALONE_DIR
const {
  assertRemediationReviewSettled,
  digestBytes,
  retainedAuthorities,
  unreceiptedReviewReservations,
} = await import(pathToFileURL(join(standaloneDir, 'lib', 'integrator-review-authority.mjs')).href)

const runId = 'quota-standalone'
const common = join(standaloneDir, 'common')
const runRoot = join(common, 'dev-flow-v2', 'runs', runId)
mkdirSync(join(runRoot, 'rulings'), { recursive: true })
mkdirSync(join(runRoot, 'passes'), { recursive: true })

const h1 = 'a'.repeat(40)
const finder = { slug: 'greptile', actor_id: '165735046', clean_verdict: 'clean' }
const reserve = {
  schema: 1, kind: 'reserve', captured_at: '2026-01-01T00:00:00Z', previous_authority_digest: null,
  snapshot: {
    repo: 'example/repo', pr: 1, head: h1, phase: 'reserved',
    trigger_comment_id: null, first_trigger_comment_id: null,
    requested_at: null, timeout_min: 15, charged_cycles: 1, exempt_cycles: 0,
    attempt: 1, run_id: runId, reserved_at: '2026-01-01T00:00:00Z', finder,
  },
}
const reserveBytes = Buffer.from(`${JSON.stringify(reserve)}\n`)
const reserveDigest = digestBytes(reserveBytes)
writeFileSync(join(runRoot, 'rulings', reserveDigest), reserveBytes)

const attachedState = {
  ...reserve.snapshot, phase: 'attached', trigger_comment_id: '200', first_trigger_comment_id: '200',
  requested_at: '2026-01-01T00:01:00Z', quota_exhausted_at: '2026-01-01T00:02:00Z',
}
const attach = {
  schema: 1, kind: 'attach', captured_at: '2026-01-01T00:01:00Z',
  previous_authority_digest: reserveDigest, snapshot: attachedState,
}
const attachBytes = Buffer.from(`${JSON.stringify(attach)}\n`)
const attachDigest = digestBytes(attachBytes)
writeFileSync(join(runRoot, 'rulings', attachDigest), attachBytes)

writeFileSync(join(runRoot, 'passes', 'integration-r1-integrator.json'), JSON.stringify({
  run: { run_id: runId }, role: 'integrator', status: 'completed', head: h1,
  payload: {
    verdict: 'escalate', codex_cycle: null,
    finder_cycles: [{ finder: 'greptile', head: h1, cycle: 1, charged: 1, exempt: 0, attempt: 1, trigger_comment_id: '200', exit_code: 15 }],
  },
}))

const record = {
  run_id: runId,
  pr_bindings: [{ number: 1, url: 'https://github.com/example/repo/pull/1' }],
  interventions: [
    { kind: 'other', note: `integration-review-authority v1 reserve sha256=${reserveDigest} [ruling dev-flow-v2/runs/${runId}/rulings/${reserveDigest} sha256=${reserveDigest}]` },
    { kind: 'other', note: `integration-review-authority v1 attach sha256=${attachDigest} [ruling dev-flow-v2/runs/${runId}/rulings/${attachDigest} sha256=${attachDigest}]` },
  ],
  receipts: [{ kind: 'pass', file: 'integration-r1-integrator' }],
}

const entries = retainedAuthorities(record, { common, runId })
assert.equal(unreceiptedReviewReservations(record, entries, { recordDir: runRoot }).length, 1, 'standalone lib/ with omitted advisoryFinders stays gating')
assert.throws(
  () => assertRemediationReviewSettled(record, attachedState, entries, { recordDir: runRoot }),
  /integration-receipt-required/,
  'standalone lib/ with omitted advisoryFinders rejects exit 15 settlement',
)
assert.equal(
  unreceiptedReviewReservations(record, entries, { recordDir: runRoot, advisoryFinders: new Set(['greptile']) }).length,
  0,
  'standalone lib/ discharges exit 15 when caller supplies advisory slug',
)
assert.doesNotThrow(
  () => assertRemediationReviewSettled(record, attachedState, entries, { recordDir: runRoot, advisoryFinders: new Set(['greptile']) }),
)
console.log('standalone lib/ fail-closed load check OK')
NODE

# Settlement validation pins exact identity independently of the earlier debt
# inventory: a missing live-frontier guard cannot hide behind an old debt.
AUTHORITY="$asset_dir/lib/integrator-review-authority.mjs" AUTH_UNIT_DIR="$tmp" node --input-type=module <<'NODE'
import assert from 'node:assert/strict'
import { mkdirSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'
const { validateAuthority, settledReviewReservation, assertRemediationReviewSettled,
  unreceiptedReviewReservations, retainedCycleOrigin, digestBytes, authorityNote } =
  await import(pathToFileURL(process.env.AUTHORITY).href)
const state = { repo:'example/repo', pr:493, run_id:'run-spent', head:'a'.repeat(40),
  reservation_id:'1'.repeat(32), reserved_at:'2026-10-01T00:00:00Z',
  attempt:1, charged_cycles:1, exempt_cycles:0, phase:'reserved', trigger_comment_id:null,
  timeout_min:10, finder:{slug:'codex-cloud', trigger_mechanism:'review-comment', trigger_body:'@codex review'} }
const reserve = { kind:'reserve', digest:'1'.repeat(64), authority:{snapshot:state} }
const record = { run_id:state.run_id, pr_bindings:[{number:493,url:'https://github.com/example/repo/pull/493'}] }
const spent = { head:state.head, attempt:1, reserved_at:state.reserved_at,
  settled_at:'2026-10-01T00:02:00Z', reason:'uncertain POST after head change' }
const settlement = { schema:1, kind:'settle', captured_at:'2026-10-01T00:03:00Z',
  previous_authority_digest:reserve.digest, parent_authority_digest:reserve.digest,
  snapshot:{...state, phase:'spent', post_intent:true, settlement_head:'b'.repeat(40), spent_reservations:[spent]} }
assert.doesNotThrow(() => validateAuthority(settlement, [reserve], record))
const cases = [
  ['reservation id', s => {s.reservation_id='2'.repeat(32)}],
  ['run', s => {s.run_id='another-run'}],
  ['repo', s => {s.repo='other/repo'}],
  ['PR', s => {s.pr=494}],
  ['finder', s => {s.finder.slug='other'}],
  ['head', s => {s.head='c'.repeat(40)}],
  ['attempt', s => {s.attempt=2}],
  ['reservation time', s => {s.reserved_at='2026-10-01T00:01:00Z'}],
  ['owner timeout', s => {s.timeout_min=11}],
  ['charged split', s => {s.charged_cycles=0;s.exempt_cycles=1}],
  ['phase', s => {s.phase='reserved'}],
  ['uncertain intent', s => {s.post_intent=false}],
  ['attached request', s => {s.trigger_comment_id='200'}],
  ['carry', s => {s.carry={}}],
  ['unchanged head', s => {s.settlement_head=s.head}],
  ['foreign explicit history id', s => {s.spent_reservations[0].reservation_id='2'.repeat(32)}],
  ['foreign explicit history run', s => {s.spent_reservations[0].run_id='another-run'}],
  ['history identity', s => {s.spent_reservations[0].head='c'.repeat(40)}],
  ['history attempt', s => {s.spent_reservations[0].attempt=2}],
  ['history time', s => {s.spent_reservations[0].reserved_at='2026-10-01T00:01:00Z'}],
  ['empty reason', s => {s.spent_reservations[0].reason=' '}],
  ['early settlement', s => {s.spent_reservations[0].settled_at='2025-01-01T00:00:00Z'}],
  ['future settlement', s => {s.spent_reservations[0].settled_at='2027-01-01T00:00:00Z'}],
  ['duplicate settlement', s => {s.spent_reservations.push({...spent})}],
]
for (const [name, mutate] of cases) {
  const candidate=structuredClone(settlement)
  mutate(candidate.snapshot)
  assert.throws(() => validateAuthority(candidate,[reserve],record), /settlement/, name)
}
const paid = {kind:'settle',digest:'2'.repeat(64),authority:settlement}
const entries=[reserve,paid]
assert.equal(settledReviewReservation(reserve,entries),true)
assert.doesNotThrow(() => assertRemediationReviewSettled(record,settlement.snapshot,entries))
const replacement={...state,reservation_id:'3'.repeat(32),head:'b'.repeat(40),reserved_at:'2026-10-01T00:04:00Z'}
assert.throws(() => assertRemediationReviewSettled(record,replacement,entries), /uncaptured reservation/)
// Keep the public tuple identical to isolate the live id guard, not a debt or
// control mismatch: removal of this guard MUST make this assertion fail.
assert.throws(() => assertRemediationReviewSettled(record,
  {...settlement.snapshot,reservation_id:'3'.repeat(32)},entries), /integration-receipt-required/)
const foreign={...reserve,digest:'3'.repeat(64)}
assert.equal(settledReviewReservation(foreign,entries),false)
assert.deepEqual(unreceiptedReviewReservations(record,entries),[])
assert.throws(()=>assertRemediationReviewSettled(record,
  {...settlement.snapshot,timeout_min:11},entries),/uncaptured reservation/)
assert.throws(()=>assertRemediationReviewSettled(record,settlement.snapshot,[reserve]),/integration-receipt-required/)
assert.throws(()=>validateAuthority({...settlement,parent_authority_digest:'9'.repeat(64)},[reserve],record),/settlement/)
for (const binding of [{number:494,url:record.pr_bindings[0].url},
  {number:493,url:'https://github.com/other/repo/pull/493'}]) {
  assert.throws(()=>validateAuthority(settlement,[reserve],{...record,pr_bindings:[binding]}),/settlement/)
}
for (const [key,value] of [['trigger_mechanism','requested-reviewer'],['trigger_body','another request']]) {
  const candidate=structuredClone(settlement), parent=structuredClone(reserve)
  candidate.snapshot.finder[key]=value
  parent.authority.snapshot.finder[key]=value
  assert.throws(()=>validateAuthority(candidate,[parent],record),/settlement/)
}
// Retry discharge must follow exactly the first attachment's retained reserve,
// including nonterminal origin, owning run, live id, controls and attempt pair.
const origin={kind:'attach',digest:'3'.repeat(64),authority:{snapshot:{...state,phase:'attached',trigger_comment_id:'200'}}}
const retry={kind:'reserve',digest:'4'.repeat(64),authority:{parent_authority_digest:origin.digest,
  snapshot:{...state,attempt:2,reservation_id:'4'.repeat(32)}}}
const retryPaid={kind:'settle',digest:'5'.repeat(64),authority:{parent_authority_digest:retry.digest}}
const lineage=[reserve,origin,retry,retryPaid]
assert.equal(settledReviewReservation(reserve,lineage),true)
for (const [label,change] of [
  ['terminal origin', o=>{o.authority.snapshot.last_reviewed_verdict='clean'}],
  ['foreign origin run', o=>{o.authority.snapshot.run_id='foreign'}],
  ['foreign origin id', o=>{o.authority.snapshot.reservation_id='f'.repeat(32)}],
  ['different origin controls', o=>{o.authority.snapshot.timeout_min=11}],
  ['unattached origin', o=>{o.kind='reserve'}],
]) {
  const modified=structuredClone(lineage)
  change(modified[1])
  assert.equal(settledReviewReservation(modified[0],modified),false,label)
}
const wrongAttempt=structuredClone(lineage)
wrongAttempt[2].authority.snapshot.attempt=1
assert.equal(settledReviewReservation(wrongAttempt[0],wrongAttempt),false,'only retry attempt 2 pays attempt 1')
// Exercise the public retained-origin reader with an otherwise valid chain:
// a paid retry cannot be revived after its current frontier is settlement.
const common=join(process.env.AUTH_UNIT_DIR,'settled-frontier'), runRoot=join(common,'dev-flow-v2','runs',state.run_id)
mkdirSync(join(runRoot,'rulings'),{recursive:true})
let previous=null
const retained={...record,interventions:[]}
const retain=(kind,snapshot,parent) => {
  const authority={schema:1,kind,captured_at:'2026-10-01T00:03:00Z',previous_authority_digest:previous,
    ...(parent?{parent_authority_digest:parent}:{}),snapshot}
  const bytes=Buffer.from(JSON.stringify(authority)), digest=digestBytes(bytes)
  writeFileSync(join(runRoot,'rulings',digest),bytes)
  retained.interventions.push({kind:'other',note:`${authorityNote(kind,digest)} [ruling dev-flow-v2/runs/${state.run_id}/rulings/${digest} sha256=${digest}]`})
  previous=digest
  return digest
}
retain('reserve',state)
const attached={...state,phase:'attached',trigger_comment_id:'200',first_trigger_comment_id:'200'}
const originDigest=retain('attach',attached)
const retryState={...state,attempt:2,first_trigger_comment_id:'200',reservation_id:'4'.repeat(32)}
const retryDigest=retain('reserve',retryState,originDigest)
retain('settle',{...settlement.snapshot,...retryState,phase:'spent',
  spent_reservations:[{...spent,attempt:2}]},retryDigest)
assert.throws(()=>retainedCycleOrigin(retained,retryState,{common,runId:state.run_id},originDigest),/current cycle frontier/)
const {assertFinderOrdinals}=await import(new URL('../run-record.mjs',pathToFileURL(process.env.AUTHORITY)))
const replacementPass={produced_at:'2026-10-01T00:05:00Z',payload:{settled_at:'2026-10-01T00:02:30Z',
  codex_cycle:{cycle:2}}}
assert.throws(()=>assertFinderOrdinals(retained,replacementPass,runRoot),/integration-history-incomplete/,
  'settlement captured after cycle completion cannot authorize admission even if the envelope was produced later')
replacementPass.payload.settled_at='2026-10-01T00:04:00Z'
assert.doesNotThrow(()=>assertFinderOrdinals(retained,replacementPass,runRoot))
console.log('settlement exact identity, counter and uncaptured-frontier guards OK')

// Retained clean terminal Codex review settlement (harmon-devkit#1928):
// validates immutable reserve + clean terminal attach lineage, rejects every
// non-clean / nonterminal / ambiguous / already-receipted / mutated shape,
// settles debt without granting carry or catch-up clean-receipt eligibility.
const {
  RETAINED_TERMINAL_SETTLEMENT,
  settledTerminalReview,
  assertTerminalReviewReceipted,
} = await import(pathToFileURL(process.env.AUTHORITY).href)
const { spawnSync } = await import('node:child_process')

const rtrCommon = join(process.env.AUTH_UNIT_DIR, 'retained-terminal-settlement')
const rtrRunId = 'run-rtr-unit'
const rtrRunDir = join(rtrCommon, 'dev-flow-v2', 'runs', rtrRunId)
mkdirSync(join(rtrRunDir, 'rulings'), { recursive: true })
mkdirSync(join(rtrRunDir, 'passes'), { recursive: true })
const rtrBase = {
  repo: 'example/repo',
  pr: 493,
  run_id: rtrRunId,
  head: 'a'.repeat(40),
  reservation_id: '5'.repeat(32),
  reserved_at: '2026-10-01T00:00:00Z',
  attempt: 1,
  charged_cycles: 1,
  exempt_cycles: 0,
  phase: 'reserved',
  trigger_comment_id: null,
  timeout_min: 15,
  finder: { slug: 'codex-cloud', trigger_mechanism: 'review-comment', trigger_body: '@codex review' },
}
const rtrAttachState = {
  ...rtrBase,
  phase: 'attached',
  trigger_comment_id: '200',
  first_trigger_comment_id: '200',
  requested_at: '2026-10-01T00:01:00Z',
  last_reviewed_head: rtrBase.head,
  last_reviewed_verdict: 'clean',
  last_reviewed_base_sha: '9'.repeat(40),
}
const rtrRecord = {
  run_id: rtrRunId,
  pr: { number: 493, url: 'https://github.com/example/repo/pull/493' },
  pr_bindings: [{ number: 493, url: 'https://github.com/example/repo/pull/493' }],
  receipts: [],
  checker_cycle_receipts: [],
  interventions: [],
}
const rtrResEntry = { kind: 'reserve', digest: 'a'.repeat(64), authority: { schema: 1, kind: 'reserve', captured_at: '2026-10-01T00:00:10Z', snapshot: rtrBase } }
const rtrAttEntry = { kind: 'attach', digest: 'b'.repeat(64), authority: { schema: 1, kind: 'attach', captured_at: '2026-10-01T00:05:00Z', previous_authority_digest: rtrResEntry.digest, snapshot: rtrAttachState } }
const rtrSpent = {
  head: rtrAttachState.head,
  attempt: 1,
  reserved_at: rtrAttachState.reserved_at,
  trigger_comment_id: rtrAttachState.trigger_comment_id,
  reservation_id: rtrAttachState.reservation_id,
  run_id: rtrRunId,
  settled_at: '2026-10-01T00:06:00Z',
  reason: 'PR head advanced via signed base merge before receipt',
}
const rtrSettle = {
  schema: 1,
  kind: 'settle',
  captured_at: '2026-10-01T00:06:00Z',
  previous_authority_digest: rtrAttEntry.digest,
  parent_authority_digest: rtrAttEntry.digest,
  snapshot: {
    ...rtrAttachState,
    phase: 'spent',
    settlement_kind: RETAINED_TERMINAL_SETTLEMENT,
    settlement_head: 'b'.repeat(40),
    spent_reservations: [rtrSpent],
  },
}
const rtrOpts = { common: rtrCommon, runId: rtrRunId }
assert.doesNotThrow(() => validateAuthority(rtrSettle, [rtrResEntry, rtrAttEntry], rtrRecord, rtrOpts))
assert.throws(() => validateAuthority({ ...rtrSettle, snapshot: { ...rtrSettle.snapshot, settlement_kind: 'bogus' } }, [rtrResEntry, rtrAttEntry], rtrRecord, rtrOpts), /unknown settlement_kind/)

// Rejection mutations on retained-terminal-review settlement.
const rtrMutations = [
  ['wrong parent digest', (a) => { a.parent_authority_digest = 'f'.repeat(64) }],
  ['findings verdict', (a, p) => { p[1].authority.snapshot.last_reviewed_verdict = 'findings'; a.snapshot.last_reviewed_verdict = 'findings' }],
  ['nonterminal attach', (a, p) => { delete p[1].authority.snapshot.last_reviewed_verdict; delete a.snapshot.last_reviewed_verdict }],
  ['missing reserve', (a, p) => { p.splice(0, 1) }],
  ['ambiguous duplicate reserve', (a, p) => { p.unshift({ ...rtrResEntry, digest: 'c'.repeat(64) }) }],
  ['non-Codex finder', (a, p) => { p[0].authority.snapshot.finder.slug = 'other'; p[1].authority.snapshot.finder.slug = 'other'; a.snapshot.finder.slug = 'other' }],
  ['requested-reviewer finder', (a, p) => { p[0].authority.snapshot.finder.trigger_mechanism = 'requested-reviewer'; p[1].authority.snapshot.finder.trigger_mechanism = 'requested-reviewer'; a.snapshot.finder.trigger_mechanism = 'requested-reviewer' }],
  ['changed spend', (a) => { a.snapshot.charged_cycles = 0; a.snapshot.exempt_cycles = 1 }],
  ['unchanged settlement head', (a) => { a.snapshot.settlement_head = a.snapshot.head }],
  ['wrong phase', (a) => { a.snapshot.phase = 'attached' }],
  ['carry present', (a) => { a.snapshot.carry = { from_head: 'a'.repeat(40), attests_head: 'b'.repeat(40) } }],
  ['quota exhausted', (a, p) => { p[1].authority.snapshot.quota_exhausted_at = '2026-10-01T00:04:00Z'; a.snapshot.quota_exhausted_at = '2026-10-01T00:04:00Z' }],
  ['empty reason', (a) => { a.snapshot.spent_reservations[0].reason = '   ' }],
  ['settled before attach capture', (a) => { a.snapshot.spent_reservations[0].settled_at = '2026-10-01T00:04:59Z' }],
  ['settled after capture', (a) => { a.snapshot.spent_reservations[0].settled_at = '2026-10-01T00:07:00Z' }],
  ['wrong trigger id in spent', (a) => { a.snapshot.spent_reservations[0].trigger_comment_id = '999' }],
  ['wrong reservation id in spent', (a) => { a.snapshot.spent_reservations[0].reservation_id = '9'.repeat(32) }],
  ['duplicate spent entries', (a) => { a.snapshot.spent_reservations.push({ ...rtrSpent }) }],
  ['mismatched PR binding', (a, p, r) => { r.pr.number = 494; r.pr_bindings[0].number = 494 }],
]
for (const [label, mutate] of rtrMutations) {
  const cand = structuredClone(rtrSettle)
  const prior = structuredClone([rtrResEntry, rtrAttEntry])
  const rec = structuredClone(rtrRecord)
  mutate(cand, prior, rec)
  assert.throws(() => validateAuthority(cand, prior, rec, rtrOpts), /retained terminal|settlement/, label)
}
// Already receipted (either via checker_cycle_receipts or via a completed
// integrator pass) must emit a distinct duplicate-receipt refusal.
assert.throws(
  () => validateAuthority(rtrSettle, [rtrResEntry, rtrAttEntry], { ...rtrRecord, checker_cycle_receipts: [{ seq: 0 }] }, rtrOpts),
  /already has an admitted receipt/,
  'already receipted checker_cycle_receipts',
)
writeFileSync(join(rtrRunDir, 'passes', 'integration-r1-integrator.json'), JSON.stringify({
  run: { run_id: rtrRunId }, role: 'integrator', status: 'completed',
  payload: { codex_cycle: { cycle: 1, head: rtrBase.head, exit_code: 0 } },
}))
assert.throws(
  () => validateAuthority(rtrSettle, [rtrResEntry, rtrAttEntry], { ...rtrRecord, receipts: [{ kind: 'pass', file: 'integration-r1-integrator' }] }, rtrOpts),
  /already has an admitted receipt/,
  'already receipted integrator pass',
)

// Multi-attempt (attempt 2) clean terminal Codex review settlement is rejected:
// recovery is intentionally restricted to single-attempt (attempt 1) cycles.
const rtrA1Attach = {
  kind: 'attach',
  digest: 'd'.repeat(64),
  authority: {
    schema: 1, kind: 'attach', captured_at: '2026-10-01T00:02:00Z',
    snapshot: { ...rtrBase, phase: 'attached', trigger_comment_id: '200', first_trigger_comment_id: '200', requested_at: '2026-10-01T00:01:00Z' },
  },
}
const rtrA2Base = {
  ...rtrBase,
  attempt: 2,
  reservation_id: '6'.repeat(32),
  reserved_at: '2026-10-01T00:18:00Z',
  first_trigger_comment_id: '200',
}
const rtrA2Reserve = {
  kind: 'reserve',
  digest: 'e'.repeat(64),
  authority: { schema: 1, kind: 'reserve', captured_at: '2026-10-01T00:18:10Z', parent_authority_digest: rtrA1Attach.digest, snapshot: rtrA2Base },
}
const rtrA2AttachState = {
  ...rtrA2Base,
  phase: 'attached',
  trigger_comment_id: '201',
  requested_at: '2026-10-01T00:19:00Z',
  last_reviewed_head: rtrA2Base.head,
  last_reviewed_verdict: 'clean',
  last_reviewed_base_sha: '9'.repeat(40),
}
const rtrA2Attach = {
  kind: 'attach',
  digest: 'f'.repeat(64),
  authority: { schema: 1, kind: 'attach', captured_at: '2026-10-01T00:22:00Z', snapshot: rtrA2AttachState },
}
const rtrA2Settle = {
  schema: 1,
  kind: 'settle',
  captured_at: '2026-10-01T00:25:00Z',
  previous_authority_digest: rtrA2Attach.digest,
  parent_authority_digest: rtrA2Attach.digest,
  snapshot: {
    ...rtrA2AttachState,
    phase: 'spent',
    settlement_kind: RETAINED_TERMINAL_SETTLEMENT,
    settlement_head: 'b'.repeat(40),
    spent_reservations: [{
      head: rtrA2AttachState.head,
      attempt: 2,
      reserved_at: rtrA2AttachState.reserved_at,
      trigger_comment_id: '201',
      reservation_id: rtrA2AttachState.reservation_id,
      run_id: rtrRunId,
      settled_at: '2026-10-01T00:25:00Z',
      reason: 'retry cycle clean before signed head move',
    }],
  },
}
const rtrA2Prior = [rtrResEntry, rtrA1Attach, rtrA2Reserve, rtrA2Attach]
assert.throws(() => validateAuthority(rtrA2Settle, rtrA2Prior, rtrRecord, rtrOpts), /single-attempt \(attempt 1\)/)
const rtrA2Entries = [...rtrA2Prior, { kind: 'settle', digest: '0'.repeat(64), authority: rtrA2Settle }]
assert.equal(settledTerminalReview(rtrA2AttachState, rtrA2Entries), false)
assert.equal(settledReviewReservation(rtrA2Reserve, rtrA2Entries), false)
assert.equal(settledReviewReservation(rtrResEntry, rtrA2Entries), false)

// Attempt-1 retained-terminal-review settlement discharges attempt-1 reserve debt.
const rtrA1Entries = [rtrResEntry, rtrAttEntry, { kind: 'settle', digest: '0'.repeat(64), authority: rtrSettle }]
assert.equal(settledTerminalReview(rtrAttachState, rtrA1Entries), true)
assert.equal(settledReviewReservation(rtrResEntry, rtrA1Entries), true)
assert.deepEqual(unreceiptedReviewReservations(rtrRecord, rtrA1Entries), [])
assert.doesNotThrow(() => assertRemediationReviewSettled(rtrRecord, rtrAttachState, rtrA1Entries))

// Persist a real attempt-1 retained-terminal-review chain on disk to exercise
// assertTerminalReviewReceipted + CLI require-receipt / require-catch-up-receipt / require-carry-eligible.
let rtrPrev = null
const rtrDiskRec = structuredClone(rtrRecord)
const rtrRetain = (kind, snapshot, capturedAt, parent) => {
  const auth = { schema: 1, kind, captured_at: capturedAt, previous_authority_digest: rtrPrev, ...(parent ? { parent_authority_digest: parent } : {}), snapshot }
  const bytes = Buffer.from(`${JSON.stringify(auth, null, 2)}\n`)
  const dig = digestBytes(bytes)
  writeFileSync(join(rtrRunDir, 'rulings', dig), bytes)
  rtrDiskRec.interventions.push({ kind: 'other', at: capturedAt, note: `${authorityNote(kind, dig)} [ruling dev-flow-v2/runs/${rtrRunId}/rulings/${dig} sha256=${dig}]` })
  rtrPrev = dig
  return dig
}
rtrRetain('reserve', rtrBase, '2026-10-01T00:00:10Z')
const rtrAttDig = rtrRetain('attach', rtrAttachState, '2026-10-01T00:05:00Z')
rtrRetain('settle', rtrSettle.snapshot, '2026-10-01T00:06:00Z', rtrAttDig)
writeFileSync(join(rtrRunDir, 'run.json'), `${JSON.stringify(rtrDiskRec, null, 2)}\n`)
const rtrStatePath = join(rtrCommon, 'state.json')
writeFileSync(rtrStatePath, `${JSON.stringify(rtrAttachState, null, 2)}\n`)
assert.equal(assertTerminalReviewReceipted(rtrDiskRec, rtrAttachState, { recordDir: rtrRunDir }), 'settled')
assert.throws(
  () => assertTerminalReviewReceipted(rtrDiskRec, rtrAttachState, { recordDir: rtrRunDir, catchUpHead: rtrAttachState.head }),
  /integration-receipt-required/,
  'settled terminal review must never satisfy catch-up clean receipt requirement',
)
const cliReceipt = spawnSync(process.execPath, [process.env.AUTHORITY, 'require-receipt', rtrRunDir, rtrStatePath], { encoding: 'utf8' })
assert.equal(cliReceipt.status, 0, cliReceipt.stderr)
assert.equal(cliReceipt.stdout.trim(), 'settled')
const cliCarry = spawnSync(process.execPath, [process.env.AUTHORITY, 'require-carry-eligible', rtrRunDir, rtrStatePath], { encoding: 'utf8' })
assert.equal(cliCarry.status, 1)
assert.match(cliCarry.stderr, /integration-settled-review-no-carry:/)
// Before bind-pr the owner can retry a captured request, but cannot carry
// it, receipt it or claim that it has been settled.
const probeRecord = (record, command = 'require-reserve-eligible', candidate = rtrAttachState) => {
  writeFileSync(join(rtrRunDir, 'run.json'), JSON.stringify(record))
  writeFileSync(rtrStatePath, JSON.stringify(candidate))
  return spawnSync(process.execPath, [process.env.AUTHORITY, command, rtrRunDir, rtrStatePath], { encoding: 'utf8' })
}
const capOnly = { run_id: rtrRunId, cap_authorizations: [] }
const preBinding = { ...capOnly, pr: null, pr_bindings: [], interventions: rtrDiskRec.interventions.slice(0, 2) }
assert.equal(probeRecord(capOnly).status, 0)
for (const count of [1, 2]) {
  const probe = probeRecord({ ...preBinding, interventions: preBinding.interventions.slice(0, count) })
  assert.equal(probe.status, 0, probe.stderr)
}
for (const [record, command, reason, candidate] of [
  [capOnly, 'require-receipt', /PR binding/],
  [preBinding, 'require-receipt', /PR binding/],
  [preBinding, 'require-carry-eligible', /PR binding/],
  [preBinding, undefined, /different PR/, { ...rtrAttachState, pr: 494 }],
  [{ ...preBinding, interventions: rtrDiskRec.interventions }, undefined, /settlement does not bind/],
  [rtrDiskRec, undefined, /integration-settled-review-no-carry:/],
  [{ ...capOnly, run_id: 'foreign' }, undefined, /cannot bind checker state/],
  [{ ...capOnly, pr_bindings: [{ number: 494, url: 'https://github.com/example/repo/pull/494' }] }, undefined, /PR binding/],
  [{ ...rtrDiskRec, pr: { ...rtrDiskRec.pr, number: 494 } }, undefined, /PR binding/],
  [{ ...preBinding, interventions: preBinding.interventions.slice(1) }, undefined, /not linked/],
  [{ ...capOnly, interventions: [{ kind: 'other', note: 'integration-review-authority v1 settle malformed' }] }, undefined, /malformed/],
]) {
  const refused = probeRecord(record, command, candidate)
  assert.equal(refused.status, 1)
  assert.match(refused.stderr, reason)
}
writeFileSync(join(rtrRunDir, 'run.json'), `${JSON.stringify(rtrDiskRec, null, 2)}\n`)
writeFileSync(rtrStatePath, `${JSON.stringify(rtrAttachState, null, 2)}\n`)
console.log('retained-terminal-review settlement validation and CLI guards OK')
NODE

# harmon-devkit#2580: a promoted run and its later heads. The binding exists
# twice, as promotedCarryBinds() here and as a jq filter in readiness-gate.sh.
# The filter is read out of the gate, and both must answer every record alike,
# so a change to one side alone fails here.
RUN_AUTHORITY="$asset_dir/lib/integrator-review-authority.mjs" GATE="$asset_dir/../../integrate/assets/readiness-gate.sh" \
    PROMOTED_DIR="$tmp/promoted" node --input-type=module <<'NODE'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const { assertPromotedCatchUp, promotedCarryBinds } = await import(pathToFileURL(process.env.RUN_AUTHORITY).href)
const [reviewed, promoted, later, other] = ['a', 'b', 'c', 'd'].map((digit) => digit.repeat(40))
const change = 'e'.repeat(40)

const gate = readFileSync(process.env.GATE, 'utf8')
const block = gate.slice(gate.indexOf('# A promoted catch-up may keep its terminal run'))
const filter = /--argjson receipt "\$promotion_receipt" '([^']+)' "\$codex_recheck_state"/.exec(block)?.[1]
assert.ok(filter, 'readiness-gate.sh no longer holds the promoted carry binding where promotedCarryBinds() says it does')
const gateBinds = (state, receipt) => {
  const run = spawnSync('jq', ['-e', '--arg', 'promoted', promoted, '--arg', 'head', later, '--argjson', 'receipt', JSON.stringify(receipt), filter],
    { input: JSON.stringify(state), encoding: 'utf8' })
  assert.ok([0, 1].includes(run.status), run.stderr)
  return run.status === 0
}
const heads = [undefined, reviewed, promoted, later, other]
const changes = [undefined, change, other]
let accepted = 0, compared = 0
const compare = (state, receipt) => {
  const here = promotedCarryBinds(state, promoted, later, receipt) === true
  assert.equal(here, gateBinds(state, receipt), `the two bindings differ for ${JSON.stringify({ state, receipt })}`)
  compared += 1
  accepted += here ? 1 : 0
}
// One field at a time moves off each of the two shapes that bind.
const direct = { head: promoted, carry: { attests_head: later, change_id: change } }
const chained = { head: reviewed, carry: { attests_head: later, change_id: change } }
const receiptOf = (head, carried) => ({ head, cycle: { ...(carried ? { carried } : {}) } })
const carried = { attests_head: promoted, origin_head: reviewed, change_id: change }
for (const state of [direct, chained]) {
  for (const receipt of [null, receiptOf(promoted), receiptOf(promoted, carried)]) {
    compare({ head: state.head }, receipt)
    for (const value of heads) compare({ ...state, head: value }, receipt)
    for (const value of heads) compare({ ...state, carry: { ...state.carry, attests_head: value } }, receipt)
    for (const value of changes) compare({ ...state, carry: { ...state.carry, change_id: value } }, receipt)
  }
  for (const value of heads) {
    compare(state, receiptOf(value, carried))
    compare(state, receiptOf(promoted, { ...carried, attests_head: value }))
    compare(state, receiptOf(promoted, { ...carried, origin_head: value }))
  }
  for (const value of changes) compare(state, receiptOf(promoted, { ...carried, change_id: value }))
}
assert.ok(accepted > 0 && accepted < compared, 'the comparison must hold accepted and refused records')

// The record's half of the proof, one broken condition at a time.
const recordDir = process.env.PROMOTED_DIR
mkdirSync(join(recordDir, 'passes'), { recursive: true })
const base = { run_id: 'run-promoted', outcome: 'ready-for-review', promotion: { head: promoted },
  receipts: [{ kind: 'pass', file: 'integration-r1-integrator' }] }
const cycleState = { run_id: 'run-promoted', repo: 'example/repo', pr: 1, head: promoted, phase: 'attached', attempt: 1,
  charged_cycles: 1, exempt_cycles: 0, trigger_comment_id: '200', last_reviewed_head: promoted, last_reviewed_verdict: 'clean' }
const policy = (carry) => ({ stages: { integration: { finder: [{ id: 'codex-cloud', carry }, { id: 'claude', carry: 'identity' }] } } })
const pass = (changes = {}, verdict = 'clean') => writeFileSync(join(recordDir, 'passes', 'integration-r1-integrator.json'), JSON.stringify({
  run: { run_id: 'run-promoted' }, role: 'integrator', status: 'completed', head: promoted,
  payload: { verdict, finder_cycles: [{ finder: 'claude', head: promoted, cycle: 1, attempt: 1, trigger_comment_id: '200', exit_code: 0 }],
    codex_cycle: { head: promoted, cycle: 1, attempt: 1, trigger_comment_id: '200', exit_code: 0, ...changes } } }))
const carry = (head) => ({ carry: { attests_head: head, from_head: promoted, change_id: change } })
const check = (state, { record = base, head = later, carries = 'identity' } = {}) =>
  assertPromotedCatchUp(record, { ...cycleState, ...state }, { recordDir, catchUpHead: head, policy: policy(carries) })

pass()
assert.doesNotThrow(() => check({}, { head: promoted }), 'the promoted head itself')
assert.doesNotThrow(() => check({}, { head: promoted, carries: 'fresh' }), 'a fresh-only reviewer covers the head it read')
assert.doesNotThrow(() => check(carry(later)), 'a carry of the promoted head')
assert.throws(() => check({}), /^Error: promoted-carry-required: .*run the checker's carry.*return the pull request to draft/)
assert.throws(() => check(carry(other)), /^Error: promoted-carry-required:/)
assert.throws(() => check(carry(later), { record: { ...base, outcome: 'capped' } }), /^Error: promoted-record-mismatch: .*own promotion/)
assert.throws(() => check(carry(later), { record: { ...base, promotion: null } }), /^Error: promoted-record-mismatch:/)
assert.throws(() => check({ ...carry(later), run_id: 'run-other' }), /^Error: promoted-record-mismatch: .*run-other/)
assert.throws(() => check(carry(later), { carries: 'fresh' }), /^Error: promoted-review-owed:/)
assert.throws(() => check({ ...carry(later), finder: { slug: 'claude' } }), /^Error: promoted-review-owed: a claude verdict counts only for the exact head it was given on,/)
// Where no carry can help, the fresh review is named before a missing carry.
assert.throws(() => check({}, { carries: 'fresh' }), /^Error: promoted-review-owed:/)
assert.throws(() => check({ finder: { slug: 'claude' } }), /^Error: promoted-review-owed:/)
assert.throws(() => check({ ...carry(later), head: reviewed, last_reviewed_head: reviewed }), /^Error: promoted-record-mismatch: .*does not start at the review/)
for (const [label, changes, verdict] of [['another cycle', { cycle: 2 }], ['another attempt', { attempt: 2 }],
  ['another request', { trigger_comment_id: '201' }], ['another head', { head: other }], ['findings', { exit_code: 10 }, 'findings']]) {
  pass(changes, verdict)
  assert.throws(() => check(carry(later)), /^Error: promoted-receipt-missing: .*; return the pull request to draft and get a fresh review under a follow-up run$/, label)
  assert.throws(() => check({}, { head: promoted }), /^Error: promoted-receipt-missing:/, label)
}
// A promotion that itself rested on a carry binds through its own receipt.
pass({ carried })
assert.doesNotThrow(() => check({ ...carry(later), head: reviewed, last_reviewed_head: reviewed }))
pass({ carried: { ...carried, change_id: other } })
assert.throws(() => check({ ...carry(later), head: reviewed, last_reviewed_head: reviewed }), /^Error: promoted-record-mismatch:/)

// The command validates the whole record strictly before any of the above.
pass()
writeFileSync(join(recordDir, 'run.json'), JSON.stringify({ ...base, pr_bindings: [{ number: 1, url: 'https://github.com/example/repo/pull/1' }] }))
writeFileSync(join(recordDir, 'state.json'), JSON.stringify({ ...cycleState, ...carry(later) }))
const loose = spawnSync(process.execPath, [process.env.RUN_AUTHORITY, 'require-promoted-catch-up', recordDir, 'example/repo', '1', later, recordDir, join(recordDir, 'state.json')], { encoding: 'utf8' })
assert.equal(loose.status, 1)
assert.match(loose.stderr, /^promoted-record-mismatch: the promoted run record failed strict validation/)
console.log(`promoted catch-up record guard OK; ${compared} records bind alike here and in readiness-gate.sh`)
NODE
