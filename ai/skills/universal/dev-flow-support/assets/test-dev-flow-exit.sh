#!/usr/bin/env bash
# ai/skills/universal/dev-flow-support/assets/test-dev-flow-exit.sh — behavioral test for ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs and
# ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs against the conformance fixture corpus under
# ai/schemas/fixtures/exit/ (see ai/schemas/README.md).
#
# Deliberately never touches this repository's own live .devflow.toml —
# every case here resolves a fixture policy under ai/schemas/fixtures/exit/,
# per AGENTS.md's "Round caps are resolved" / design.md decision 13: this
# repo's own config is still legacy-shaped (pending the harmon-init v2
# template migration), so a v2 consumer must refuse it, and this test must
# not make that refusal look like a test failure.
set -euo pipefail

repo="$(git rev-parse --show-toplevel)"
cd "${repo}"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}

# Every scratch file below lives in this per-run directory rather than in a
# shared-tmp `<name>-$$` path. `$$` is unique only among *live* processes: a
# crashed run leaves its files behind, and a later run whose PID has been
# recycled reads them. A private directory removed on exit cannot collide with
# a concurrent run or inherit a stale one's leftovers.
scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT

command -v node >/dev/null 2>&1 || fail "node is required"
command -v task >/dev/null 2>&1 || fail "task is required"
[ -f ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs ] || fail "missing required asset: ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs"
[ -f ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs ] || fail "missing required asset: ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs"
[ -x ai/skills/universal/dev-flow-support/assets/dev-flow-exit.sh ] || fail "ai/skills/universal/dev-flow-support/assets/dev-flow-exit.sh must exist and be executable"
[ -f ai/skills/universal/dev-flow-support/assets/lib/toml-lite.mjs ] || fail "missing required asset: ai/skills/universal/dev-flow-support/assets/lib/toml-lite.mjs"

echo "== pass receipts bind exact bytes in exit and finder history =="
node --input-type=module - "$scratch" <<'NODE'
import assert from "node:assert/strict";
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { loadRunDir, validateReceipts, validatedIntegrationPasses } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
import { receiptDigest } from "./ai/skills/universal/dev-flow-support/assets/run-record.mjs";

const tmpDir = process.argv[2];
const validatorPath = "ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs";
const name = "review-r1-codex-cli";
const file = tmpDir + "/passes/" + name + ".json";
mkdirSync(tmpDir + "/passes");
const source = "ai/schemas/fixtures/exit/cross-stage-authorized-challenge-round-review-computes/run/passes/";
const envelope = JSON.parse(readFileSync(source + name + ".json"));
const bytes = Buffer.from(JSON.stringify(envelope, null, "\t") + "\r\n");
const receipt = { kind: "pass", file: name };
const run = { ...envelope.run, receipts: [{ kind: "transition", stage: "review" }, receipt] };
function check(history) {
  writeFileSync(tmpDir + "/run.json", JSON.stringify(run));
  const passes = history ? [{ name, file, envelope: JSON.parse(readFileSync(file)) }] : loadRunDir(tmpDir).passes;
  return validateReceipts(run, passes, { validatorPath, tmpDir }).validPasses.length;
}
writeFileSync(file, bytes);
assert.equal(check(false), 1, "legacy pass");
receipt.digest = receiptDigest(bytes);
for (const history of [false, true]) {
  writeFileSync(file, bytes);
  assert.equal(check(history), 1, "matching bytes");
  writeFileSync(file, JSON.stringify(envelope));
  assert.throws(() => check(history), /pass digest mismatch/, "whitespace replacement");
  writeFileSync(file, JSON.stringify({ ...envelope, producer: { ...envelope.producer, model: "replacement" } }));
  assert.throws(() => check(history), /pass digest mismatch/, "same binding with changed producer");
}
assert.throws(() => validatedIntegrationPasses(loadRunDir(tmpDir)), /pass digest mismatch/);
NODE

echo "== TOML parser smoke checks =="
node --input-type=module -e '
import { parseToml, TomlError } from "./ai/skills/universal/dev-flow-support/assets/lib/toml-lite.mjs";
import assert from "node:assert/strict";

// Round-trips the multi-line inline-table shape specs/dev-flow-v2.md ships
// for [convergence] — the one construct this hand-rolled parser exists to
// get right without a dependency.
const doc = parseToml(`
[convergence]
diverging = { any = [
  { predicate = "count_rising", increases = 2 },
  { predicate = "provenance_share", min = 0.5, exclude_classes = ["design"] },
] }
`);
assert.equal(doc.convergence.diverging.any.length, 2);
assert.equal(doc.convergence.diverging.any[1].min, 0.5);
assert.deepEqual(doc.convergence.diverging.any[1].exclude_classes, ["design"]);

// This repository'"'"'s own live .devflow.toml must still parse
// structurally (shape REFUSAL is ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs'"'"'s job, not the
// parser'"'"'s — the parser has no opinion on shape).
import { readFileSync } from "node:fs";
const live = parseToml(readFileSync(".devflow.toml", "utf8"));
assert.equal(live.schema_version, 2);
assert.equal(live.default_rigor, "standard");
assert.equal(live.rounds.standard.integration, 4);

// array-of-tables and triple-quoted strings are explicitly unsupported —
// rejected loudly, never silently mis-parsed.
assert.throws(() => parseToml("[[a]]\nx = 1\n"), TomlError);
assert.throws(() => parseToml(`x = """multi\nline"""\n`), TomlError);

// .devflow.toml is branch-controlled, untrusted content: a table header or
// key named "__proto__"/"constructor"/"prototype" must never reach the
// shared Object.prototype (a plain {} object'"'"'s inherited accessors turn
// `"__proto__" in {}` true even on a fresh object, letting a hostile header
// walk `cur[key]` onto Object.prototype itself and corrupt every object in
// the process for the rest of its lifetime).
const before = ({}).polluted;
const evil = parseToml(`
[__proto__]
polluted = "yes"
`);
assert.equal(({}).polluted, before, "an ordinary object must not observe a property from parsing untrusted TOML");
assert.deepEqual(Object.keys(evil), ["__proto__"], "__proto__ must parse as an ordinary own key, not a prototype write");

console.log("TOML parser smoke checks OK");
'

echo "== #2300: resolved breadth, disclosed shortfalls and exhausted rounds =="
node --input-type=module - <<'NODE'
import assert from 'node:assert/strict';
import { confidenceFinderPlan, confidenceFindingGroups, mismatchedGroup, assembleLogicalRounds, applyVerification, computeVerdict, evalPredicate } from './ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs';
import { readBranchPolicy, resolvePolicy, stageRounds } from './ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs';

const doc = readBranchPolicy('ai/schemas/fixtures/devflow-conformance/v3/base.toml');
assert.throws(() => resolvePolicy(doc, { acceptSchemaV3: true, rigor: 'deep',
  finderEvidence: { implementer_family: 'gpt', available: {} } }), /finder unavailable/);
const finding = (finder, n, evidence) => ({
  id: `review-r1-${finder}-${n}`, finder, path: 'x', line: 1, priority: 'P2', evidence,
});
const inputs = [finding('z', 1, 'same defect'), finding('z', 2, 'same defect'),
  finding('b', 1, '  [P2]   same defect  '), finding('a', 1, 'same defect')];
const [shared, separate] = confidenceFindingGroups(inputs);
assert.equal(shared.finding_id, 'review-r1-a-1');
assert.deepEqual(shared.sources.map((source) => source.finder), ['z', 'b', 'a']);
assert.deepEqual(separate, { finding_id: 'review-r1-z-2', reviewer_priority: 'P2' });
assert.equal(confidenceFindingGroups([inputs[3], inputs[2], ...inputs.slice(0, 2)])[0].finding_id, shared.finding_id);
const quoted = confidenceFindingGroups([finding('a', 1, 'Parser rejects "a b"'),
  finding('b', 1, 'Parser rejects "a  b"'), finding('c', 1, 'P2: Parser rejects "a  b"')]);
assert.equal(quoted.length, 2);
assert.deepEqual(quoted[1].sources.map((source) => source.finder), ['b', 'c']);
// At file scope, three identical reports can describe two distinct defects.
{
  const reports = ['a', 'b', 'c'].map((finder) => ({
    ...finding(finder, 1, 'The client has no request policy'), line: null,
  }));
  const [suggestion] = confidenceFindingGroups(reports);
  assert.equal(suggestion.sources.length, 3);
  const pair = { ...suggestion, sources: suggestion.sources.slice(0, 2),
    match_reason: 'Both attacks show that a stalled request has no deadline.' };
  const [single] = confidenceFindingGroups(reports.slice(2));
  const separate = { ...single, match_reason: 'The third attack duplicates a write on retry.' };
  assert.equal(mismatchedGroup([pair, separate], reports), undefined);
  assert.equal(mismatchedGroup([pair, single], reports), single);
  const unexplained = { ...pair, match_reason: '  ' };
  assert.equal(mismatchedGroup([unexplained, separate], reports), unexplained);
  const repeated = { ...reports[1], finder: 'a', id: 'review-r1-a-2' };
  const duplicate = { ...pair, sources: [pair.sources[0],
    { finding_id: repeated.id, finder: repeated.finder, reviewer_priority: repeated.priority }] };
  assert.equal(mismatchedGroup([duplicate], [reports[0], repeated]), duplicate);
}
// The v3 reader supplies breadth and caps. Use an existing resolved predicate
// fixture for the independent exit computation while v3 stage entry is gated.
const { convergence } = resolvePolicy(readBranchPolicy('ai/schemas/fixtures/exit/multi-finder-round-codex-and-copilot/policy.toml'));
const head = 'a'.repeat(40);
// A design representative cannot hide a correctness report about an earlier
// fix. Exercise both slot orders and both choices of strongest source.
for (const finders of [['a', 'b'], ['b', 'a']]) {
  for (const [a, b] of [['P1', 'P1'], ['P1', 'P2'], ['P2', 'P1']]) {
    const reports = finders.map((finder) => ({
      ...finding(finder, 1, 'same defect'), id: `review-r2-${finder}-1`, fingerprint: 'new',
      priority: finder === 'a' ? a : b, class: finder === 'a' ? 'design' : 'correctness',
      provenance: b === 'P1' ? 'round:1' : 'original',
    }));
    const passes = reports.map(({ finder, ...report }) => {
      const payload = { stage: 'review', round: 2, finder, findings: [report] };
      return { envelope: { head, payload }, payload };
    });
    const [group] = confidenceFindingGroups(reports);
    assert.equal(group.finding_id, a === 'P1' ? 'review-r2-a-1' : 'review-r2-b-1');
    const adjudications = [{ ...group, adjudicated_priority: 'P1', disposition: 'fix' }];
    const rounds = assembleLogicalRounds('review', passes, [{ doc: { stage: 'review', round: 2, adjudications } }],
      { finders, finder_fallbacks: [] }, {});
    applyVerification(rounds, [{ round: 1, path: 'x', added_lines: [1], deleted_lines: [] }]);
    const verdict = computeVerdict({ stage: 'review', rounds, convergence, cap: 5, minRounds: 1,
      currentHead: head, ancestryOpts: {} });
    assert.deepEqual([verdict.outcome, verdict.reason], ['diverging', 'provenance_share']);
  }
}
{
  const share = (findings, min) => evalPredicate('provenance_share', { min, exclude_classes: ['design'] },
    { currentRound: { findings } });
  const primary = { id: 'a', representative: 'a', adjudicated_priority: 'P1', class: 'correctness',
    verifiedProvenance: 'round:1', provenanceStatus: 'verified' };
  const secondary = { ...primary, id: 'b', provenanceStatus: 'corrected' };
  const original = { id: 'c', adjudicated_priority: 'P0', class: 'correctness',
    verifiedProvenance: 'original', provenanceStatus: 'verified' };
  // One of two decisions comes from a fix, even with two eligible sources.
  assert.equal(share([primary, secondary, original], 0.5), true);
  assert.equal(share([primary, secondary, original], 0.6), false);
  const unverified = { ...primary, provenanceStatus: 'unverified' };
  assert.equal(share([unverified, secondary], 1), true);
  assert.equal(share([unverified, { ...secondary, class: 'design' }], 0), false);
  assert.equal(share([{ ...primary, class: 'design' }, { ...secondary, verifiedProvenance: 'original' }], 0.5), false);
}
// A v2 replay can filter a schema-valid pass after adjudication validation.
// A shared P1 must never become clean because its representative disappeared.
{
  const reports = ['a', 'b'].map((finder) => ({ ...finding(finder, 1, 'same defect'), priority: 'P1' }));
  const passes = reports.map(({ finder, ...report }) => {
    const payload = { stage: 'review', round: 1, finder, findings: [report] };
    return { envelope: { head, payload }, payload };
  });
  const decisions = (findings) => confidenceFindingGroups(findings).map((entry) => ({
    ...entry, adjudicated_priority: 'P1', disposition: 'fix',
  }));
  const replay = (finders, adjudications) => assembleLogicalRounds('review', passes,
    [{ doc: { stage: 'review', round: 1, adjudications } }], { finders, finder_fallbacks: [] }, {})[0];
  const grouped = decisions(reports);
  assert.equal(grouped[0].finding_id, reports[0].id);
  assert.equal(evalPredicate('no_gating_findings', {}, { currentRound: replay(['a', 'b'], grouped) }), false);
  const separated = reports.flatMap((report) => decisions([report]));
  separated[0].match_reason = 'A request with no deadline can hang on its first attempt.';
  assert.throws(() => replay(['a', 'b'], separated), /sources of review-r1-b-1.*accepted/);
  separated[1].match_reason = 'Retrying can duplicate the write after a lost response.';
  const distinct = replay(['b', 'a'], separated);
  assert.ok(distinct.findings.every((f) => f.representative === undefined));
  assert.throws(() => replay(['a', 'b'], separated.slice(0, 1)), /sources of review-r1-b-1.*accepted/);
  for (const finder of ['a', 'b']) {
    assert.throws(() => replay([finder], grouped), /sources of review-r1-a-1.*accepted/);
    assert.throws(() => replay([finder], separated), /sources of review-r1-.*accepted/);
    const legacy = replay([finder], reports.flatMap((report) => decisions([report])));
    assert.deepEqual(legacy.findings.map((f) => f.finder), [finder]);
    assert.equal(evalPredicate('no_gating_findings', {}, { currentRound: legacy }), false);
  }
}
// A and B share a decision. Round 2 fixes a verified repeat of B. Round 3
// names A on the line that fix wrote, so the repeat must reach B's fix.
for (const mode of ['automatic', 'confirmed', 'separate']) {
  const passes = [], documents = [];
  const addRound = (round, evidence, targets, together) => {
    const reports = evidence.map((text, i) => {
      const finder = ['a', 'b'][i];
      return { ...finding(finder, 1, text), id: `review-r${round}-${finder}-1`, provenance: 'original',
        priority: round === 1 ? 'P2' : 'P1', fingerprint: targets[i] ? `repeat-of:${targets[i]}` : 'new' };
    });
    for (const finder of ['a', 'b']) {
      const payload = { stage: 'review', round, finder, findings: reports.filter((f) => f.finder === finder) };
      passes.push({ envelope: { head, payload }, payload });
    }
    const sources = reports.map(({ id, finder, priority }) => ({ finding_id: id, finder, reviewer_priority: priority }));
    const decisions = confidenceFindingGroups(reports);
    if (together && decisions.length > 1) {
      decisions.splice(1);
      Object.assign(decisions[0], { sources, match_reason: 'Both reads dereference the same missing user before the guard.' });
    }
    const adjudications = decisions.map((entry) => ({ ...entry, adjudicated_priority: entry.reviewer_priority,
      disposition: round === 1 ? 'defer' : 'fix' }));
    documents.push({ doc: { stage: 'review', round, adjudications } });
    return reports.map((f) => f.id);
  };
  const claim = 'Missing null check before user.name';
  const [a, b] = addRound(1, [claim, mode === 'automatic' ? claim : mode === 'confirmed'
    ? 'Reading user.name throws for a null user' : 'Incorrect name encoding'], [], mode !== 'separate');
  addRound(2, ['Unchanged read'], [b], false);
  addRound(3, ['Read after fix'], [a], false);
  // A future decision must never connect otherwise separate earlier claims,
  // even when its repeat links have already been verified on a prior replay.
  addRound(4, ['later', 'later'], [a, b], true);
  const plan = { finders: ['a', 'b'], finder_fallbacks: [] };
  const rounds = assembleLogicalRounds('review', passes, documents, plan, {});
  applyVerification(rounds, []);
  assert.ok(rounds[3].findings.every((f) => f.fingerprintStatus === 'verified'));
  applyVerification(rounds, [{ round: 2, path: 'x', added_lines: [1], deleted_lines: [1] }]);
  assert.equal(rounds[1].findings[0].fingerprintStatus, 'verified');
  const currentRound = rounds[2];
  assert.equal(currentRound.findings[0].verifiedFingerprint, mode === 'separate' ? 'new' : `repeat-of:${a}`);
  assert.equal(evalPredicate('repeat_after_fix', {}, { currentRound }), mode !== 'separate');
  if (mode === 'confirmed') {
    assert.throws(() => assembleLogicalRounds('review', passes, documents, { ...plan, finders: ['a'] }, {}), /sources.*accepted/);
    delete documents[0].doc.adjudications[0].match_reason;
    assert.throws(() => assembleLogicalRounds('review', passes, documents, plan, {}), /sources.*accepted/);
  }
}
for (const stage of ['challenge', 'review']) {
  const [own, first, second] = doc.stage[stage].finders;
  const policy = structuredClone(doc);
  const backup = `backup-${stage}`;
  policy.stage[stage].finder_fallbacks = [backup];
  const resolve = (available) => resolvePolicy(policy, {
    acceptSchemaV3: true, rigor: 'deep', finderEvidence: {
      implementer_family: 'gpt', available: { 'codex-verification': 'gpt', 'codex-adversarial': 'gpt', [backup]: 'other', ...available },
    },
  });
  const full = resolve({ [first]: 'gemini', [second]: 'claude' });
  const plan = confidenceFinderPlan(full, stage);
  assert.deepEqual(plan.finders, [first, second]);
  assert.deepEqual(plan.finder_fallbacks, [backup]);
  const pass = (finder) => ({ envelope: { head }, payload: { stage, round: 1, finder, findings: [] } });
  const failure = (slot) => ({ stage, round: 1, slot, head, reason: 'finder_unavailable' });
  const verdict = (slots, failed, selected = plan) => {
    const rounds = assembleLogicalRounds(stage, slots.map(pass), [], selected, { slot_failures: failed.map(failure) });
    return computeVerdict({ stage, rounds, convergence, cap: stageRounds(full)[stage],
      minRounds: 1, currentHead: head, ancestryOpts: {} });
  };
  const both = verdict([second, first], []);
  assert.equal(both.rounds_counted, 1);
  assert.equal(both.shortfalls, undefined);
  const substitute = pass(backup);
  Object.assign(substitute.payload, { slot: first, substitutes_for: first });
  const [replaced] = assembleLogicalRounds(stage, [pass(second), substitute], [], plan, {});
  assert.equal(replaced.status, 'complete');
  assert.deepEqual(replaced.substitutions, [{ slot: first, ran: backup, round: 1 }]);
  assert.equal(replaced.shortfall, undefined);
  assert.throws(() => verdict([first, second, backup], []), /outside the resolved/);
  const unauthorized = pass(own);
  Object.assign(unauthorized.payload, { slot: first, substitutes_for: first });
  assert.throws(() => assembleLogicalRounds(stage, [pass(second), unauthorized], [], plan, {}), /still pending/);
  const narrow = resolve({});
  assert.deepEqual(confidenceFinderPlan(narrow, stage).finders, [own]);
  const one = verdict([own], [], confidenceFinderPlan(narrow, stage));
  assert.equal(one.rounds_counted, 1);
  assert.deepEqual(one.shortfalls[0].completed, [own]);
  assert.equal(one.shortfalls[0].requested, 2);
  assert.throws(() => confidenceFinderPlan({ ...narrow, exceptions: [] }, stage), /undisclosed/);
  const partial = verdict([second], [first]);
  assert.deepEqual([partial.action, partial.rounds_counted], ['advance', 1]);
  assert.deepEqual(partial.shortfalls, [{ code: 'finder-shortfall', stage, round: 1, requested: 2,
    selected: [first, second], completed: [second], unavailable: [first] }]);
  for (const stopped of [verdict([], [first, second]), verdict([second], [first], { ...plan, on_shortfall: 'refuse' })]) {
    assert.deepEqual([stopped.reason, stopped.action, stopped.rounds_counted], ['finder_unavailable', 'escalate', 0]);
  }
  assert.throws(() => verdict([first], []), /still pending/);
  assert.throws(() => verdict([], [first]), /still pending/);
  assert.throws(() => verdict([first, second], [own]), /outside the resolved/);
  assert.throws(() => assembleLogicalRounds(stage, [pass(first)], [], plan, {
    slot_failures: [{ ...failure(second), head: undefined }],
  }), /omits it/);
  assert.throws(() => verdict([first, second, own], []), /outside the resolved/);
  assert.throws(() => verdict([first, second], [first]), /contradict/);
  assert.throws(() => assembleLogicalRounds(stage, [pass(first)], [], plan, {
    slot_failures: [{ ...failure(second), head: 'b'.repeat(40) }],
  }), /different head/);
  const pending = resolvePolicy(doc, { acceptSchemaV3: true, rigor: 'deep' });
  assert.throws(() => confidenceFinderPlan(pending, stage), /missing or invalid/);
}
NODE

echo "== repeat fingerprint evidence =="
node --input-type=module <<'NODE'
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { applyVerification, computeVerdict, evalPredicate } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
const target = { id: "challenge-r1-test-1", round: 1, path: "src/a.js", line: 12, provenance: "original", fingerprint: "new" };
const repeat = { id: "challenge-r3-test-1", round: 3, path: "src/a.js", line: 12, provenance: "original", fingerprint: `repeat-of:${target.id}` };
function check(disposition, ledger) {
  const a = { ...target, disposition }, b = { ...repeat };
  const corrections = applyVerification([{ findings: [a] }, { findings: [] }, { findings: [b] }], ledger);
  return { status: b.fingerprintStatus, value: b.verifiedFingerprint, corrections };
}
for (const disposition of ["defer", "decline", "file"]) {
  assert.deepEqual(check(disposition, []).status, "verified");
  const changed = check(disposition, [{ round: 2, path: "src/a.js", added_lines: [12], deleted_lines: [12] }]);
  assert.equal(changed.status, "corrected");
  assert.equal(changed.value, "new");
  assert.equal(changed.corrections.filter((c) => c.finding_id === repeat.id && c.field === "fingerprint" && c.corrected === "new").length, 1);
  assert.equal(check(disposition, null).status, "unverified");
}
assert.equal(check("fix", [{ round: 1, path: "src/a.js", added_lines: [12], deleted_lines: [] }]).status, "verified");
assert.equal(check("fix", []).status, "corrected");
assert.equal(check("fix", null).status, "unverified");

// Follow verified repeat chain when a later repeat took a code-changing disposition (#2508, challenge-r4-codex-adversarial-1).
for (const disp of ["fix", "restructure", "delete", "split"]) {
  const f1 = { id: "challenge-r1-chain-1", round: 1, path: "src/a.js", line: 12, provenance: "original", fingerprint: "new", disposition: "defer", adjudicated_priority: "P2" };
  const f2 = { id: "challenge-r2-chain-1", round: 2, path: "src/a.js", line: 12, provenance: "original", fingerprint: "repeat-of:challenge-r1-chain-1", disposition: disp, adjudicated_priority: "P1" };
  const f3 = { id: "challenge-r3-chain-1", round: 3, path: "src/a.js", line: 12, provenance: "original", fingerprint: "repeat-of:challenge-r1-chain-1", disposition: "defer", adjudicated_priority: "P1" };
  applyVerification(
    [{ round: 1, findings: [f1] }, { round: 2, findings: [f2] }, { round: 3, findings: [f3] }],
    [{ round: 2, path: "src/a.js", added_lines: [12], deleted_lines: [12] }],
  );
  assert.equal(f2.fingerprintStatus, "verified", `chain-${disp}: r2 verified`);
  assert.equal(f3.fingerprintStatus, "verified", `chain-${disp}: r3 verified`);
  assert.equal(f3.fingerprintTargetDisposition, disp, `chain-${disp}: r3 inherits ${disp}`);
  assert.equal(evalPredicate("repeat_after_fix", {}, { currentRound: { findings: [f3] } }), true, `chain-${disp}: repeat_after_fix fires`);
}
{
  // Negative control: later repeat was fixed, but ledger does not show the fix touching the anchor.
  const f1 = { id: "challenge-r1-chain-neg-1", round: 1, path: "src/a.js", line: 12, provenance: "original", fingerprint: "new", disposition: "defer", adjudicated_priority: "P2" };
  const f2 = { id: "challenge-r2-chain-neg-1", round: 2, path: "src/a.js", line: 12, provenance: "original", fingerprint: "repeat-of:challenge-r1-chain-neg-1", disposition: "fix", adjudicated_priority: "P1" };
  const f3 = { id: "challenge-r3-chain-neg-1", round: 3, path: "src/a.js", line: 12, provenance: "original", fingerprint: "repeat-of:challenge-r1-chain-neg-1", disposition: "defer", adjudicated_priority: "P1" };
  applyVerification(
    [{ round: 1, findings: [f1] }, { round: 2, findings: [f2] }, { round: 3, findings: [f3] }],
    [{ round: 2, path: "src/a.js", added_lines: [99], deleted_lines: [99] }],
  );
  assert.equal(f3.fingerprintStatus, "corrected");
  assert.equal(f3.verifiedFingerprint, "new");
  assert.equal(evalPredicate("repeat_after_fix", {}, { currentRound: { findings: [f3] } }), false);
}
{
  // 4-round chain: defer -> verified repeat defer -> verified repeat restructure -> cite r1 id.
  const f1 = { id: "challenge-r1-c4-1", round: 1, path: "src/a.js", line: 12, provenance: "original", fingerprint: "new", disposition: "defer", adjudicated_priority: "P2" };
  const f2 = { id: "challenge-r2-c4-1", round: 2, path: "src/a.js", line: 12, provenance: "original", fingerprint: "repeat-of:challenge-r1-c4-1", disposition: "defer", adjudicated_priority: "P2" };
  const f3 = { id: "challenge-r3-c4-1", round: 3, path: "src/a.js", line: 12, provenance: "original", fingerprint: "repeat-of:challenge-r2-c4-1", disposition: "restructure", adjudicated_priority: "P1" };
  const f4 = { id: "challenge-r4-c4-1", round: 4, path: "src/a.js", line: 12, provenance: "original", fingerprint: "repeat-of:challenge-r1-c4-1", disposition: "defer", adjudicated_priority: "P1" };
  applyVerification(
    [{ round: 1, findings: [f1] }, { round: 2, findings: [f2] }, { round: 3, findings: [f3] }, { round: 4, findings: [f4] }],
    [{ round: 3, path: "src/a.js", added_lines: [12], deleted_lines: [12] }],
  );
  assert.equal(f4.fingerprintStatus, "verified");
  assert.equal(f4.fingerprintTargetDisposition, "restructure");
  assert.equal(evalPredicate("repeat_after_fix", {}, { currentRound: { findings: [f4] } }), true);
}

// Trusted Git history verification for repeat-of against deferred/declined/filed findings (#2508).
const root = mkdtempSync(path.join(tmpdir(), "dfe-repeat-git-"));
try {
  const gitEnv = { ...process.env, GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null" };
  for (const k of Object.keys(gitEnv)) if (/^GIT_(DIR|WORK_TREE|INDEX_FILE|COMMON_DIR|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX)$/.test(k)) delete gitEnv[k];
  const makeRepo = (name) => {
    const dir = path.join(root, name);
    mkdirSync(dir, { recursive: true });
    const g = (...a) => execFileSync("git", a, { cwd: dir, env: gitEnv, encoding: "utf8" }).trim();
    g("init", "-q", "-b", "main");
    g("config", "user.name", "Test");
    g("config", "user.email", "test@example.invalid");
    g("config", "commit.gpgsign", "false");
    const commit = (files, msg) => {
      for (const [rel, body] of Object.entries(files)) {
        const full = path.join(dir, rel);
        if (body === null) {
          rmSync(full);
          continue;
        }
        mkdirSync(path.dirname(full), { recursive: true });
        writeFileSync(full, body);
      }
      g("add", ".");
      g("commit", "-qm", msg);
      return g("rev-parse", "HEAD");
    };
    const ledgerBetween = (round, from, to) => {
      const out = g("-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-color", "--no-textconv", "-M", "--name-status", "-z", from, to);
      const fields = out.split("\0").filter(Boolean);
      const entries = [];
      for (let i = 0; i < fields.length; ) {
        const st = fields[i];
        const pair = /^[RC]/.test(st);
        const src = fields[i + 1];
        const dst = pair ? fields[i + 2] : src;
        i += pair ? 3 : 2;
        if (st === "D") continue;
        const diff = g("-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-color", "--no-textconv", "-M", "--unified=0", from, to, "--", ...(pair ? [`:(literal)${src}`] : []), `:(literal)${dst}`);
        const added_lines = [], deleted_lines = [];
        for (const line of diff.split("\n")) {
          const m = /^@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@/.exec(line);
          if (!m) continue;
          const oc = Number(m[2] ?? "1"), nc = Number(m[4] ?? "1");
          for (let j = 0; j < oc; j++) deleted_lines.push(Number(m[1]) + j);
          for (let j = 0; j < nc; j++) added_lines.push(Number(m[3]) + j);
        }
        entries.push({ round, path: dst, added_lines, deleted_lines, renamed_from: st.startsWith("R") ? src : null });
      }
      return entries;
    };
    return { dir, commit, ledgerBetween };
  };

  const skillPath = "ai/skills/universal/integrate/SKILL.md";
  const baseLines = Array.from({ length: 3230 }, (_, i) => `line_${i + 1}: unique content for row ${i + 1}\n`);
  const belowEdited = [...baseLines.slice(0, 3218), "added_1\n", "added_2\n", "added_3\n", "added_4\n", ...baseLines.slice(3218)];
  const aboveEdited = ["prep_1\n", "prep_2\n", "prep_3\n", "prep_4\n", ...baseLines];
  const anchorEdited = [...baseLines];
  anchorEdited[3215] = "line_3216: edited anchor content\n";
  const dupLines = [...baseLines];
  dupLines[10] = "duplicated line\n";
  const dupEdited = [...dupLines.slice(0, 10), "duplicated line\n", ...dupLines.slice(10)];
  const loneBase = ["function first() {\n", "  const x = 1;\n", "  return x;\n", "}\n"];
  const loneEdited = ["function second() {\n", "  const y = compute();\n", "  return x;\n", "  // trailing\n"];
  const oneLine = ["export const flag = true;\n"];

  const cases = [
    { name: "run-2024-below-anchor-defer", disp: "defer", p1: skillPath, l1: 3216, b1: baseLines, p2: skillPath, l2: 3216, b2: belowEdited, status: "verified", fp: "repeat-of:challenge-r1-test-1" },
    { name: "below-anchor-decline", disp: "decline", p1: skillPath, l1: 3216, b1: baseLines, p2: skillPath, l2: 3216, b2: belowEdited, status: "verified", fp: "repeat-of:challenge-r1-test-1" },
    { name: "below-anchor-file", disp: "file", p1: skillPath, l1: 3216, b1: baseLines, p2: skillPath, l2: 3216, b2: belowEdited, status: "verified", fp: "repeat-of:challenge-r1-test-1" },
    { name: "shifted-above-anchor", disp: "defer", p1: skillPath, l1: 3216, b1: baseLines, p2: skillPath, l2: 3220, b2: aboveEdited, status: "verified", fp: "repeat-of:challenge-r1-test-1" },
    { name: "one-line-unchanged-blob-verified", disp: "defer", p1: "src/one.js", l1: 1, b1: oneLine, p2: "src/one.js", l2: 1, b2: oneLine, status: "verified", fp: "repeat-of:challenge-r1-test-1", r2Extra: { "other.txt": "unrelated\n" } },
    { name: "modified-anchor-corrected", disp: "defer", p1: skillPath, l1: 3216, b1: baseLines, p2: skillPath, l2: 3216, b2: anchorEdited, status: "corrected", fp: "new" },
    { name: "lone-anchor-no-unchanged-neighbor-corrected", disp: "defer", p1: "src/lone.js", l1: 3, b1: loneBase, p2: "src/lone.js", l2: 3, b2: loneEdited, status: "corrected", fp: "new" },
    { name: "different-unchanged-line-corrected", disp: "defer", p1: skillPath, l1: 3216, b1: baseLines, p2: skillPath, l2: 3217, b2: belowEdited, status: "corrected", fp: "new" },
    { name: "ambiguous-duplicate-corrected", disp: "defer", p1: skillPath, l1: 11, b1: dupLines, p2: skillPath, l2: 12, b2: dupEdited, status: "corrected", fp: "new" },
    { name: "missing-line-anchor-corrected", disp: "defer", p1: skillPath, l1: 3216, b1: baseLines, p2: skillPath, l2: null, b2: belowEdited, status: "corrected", fp: "new" },
    { name: "no-rename-evidence-corrected", disp: "defer", p1: skillPath, l1: 3216, b1: baseLines, p2: "other.md", l2: 3216, b2: belowEdited, status: "corrected", fp: "new", extraFile: true },
    { name: "fixed-target-unchanged-line-corrected", disp: "fix", p1: skillPath, l1: 3216, b1: baseLines, p2: skillPath, l2: 3216, b2: belowEdited, status: "corrected", fp: "new" },
  ];

  for (const tc of cases) {
    const r = makeRepo(tc.name);
    const f1Files = { [tc.p1]: tc.b1.join("") };
    if (tc.extraFile) f1Files[tc.p2] = tc.b2.join("");
    const h1 = r.commit(f1Files, "r1");
    const h2 = r.commit({ [tc.p1]: tc.b2.join(""), ...(tc.r2Extra || {}) }, "r1 fix");
    const f1 = { id: "challenge-r1-test-1", round: 1, reviewedHead: h1, path: tc.p1, line: tc.l1, provenance: "original", fingerprint: "new", disposition: tc.disp, adjudicated_priority: "P2" };
    const f2 = { id: "challenge-r2-test-1", round: 2, reviewedHead: h2, path: tc.p2, line: tc.l2, provenance: "original", fingerprint: tc.fp === "new" ? "repeat-of:challenge-r1-test-1" : tc.fp, disposition: "defer", adjudicated_priority: "P1" };
    const ledger = r.ledgerBetween(1, h1, h2);
    const corr = applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [f1] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [f2] },
      ],
      ledger,
      { repoRoot: r.dir },
    );
    assert.equal(f2.fingerprintStatus, tc.status, `${tc.name}: status`);
    assert.equal(f2.verifiedFingerprint, tc.fp, `${tc.name}: value`);
    if (tc.status === "corrected") {
      const c = corr.find((e) => e.finding_id === f2.id && e.field === "fingerprint");
      assert.ok(c && c.corrected === "new" && c.evidence.length > 0, `${tc.name}: expected correction record`);
      assert.equal(evalPredicate("repeat_after_fix", {}, { currentRound: { findings: [f2] } }), false, `${tc.name}: corrected claim must not trigger repeat_after_fix`);
    }
  }

  // A repeat of a FIXED finding (#2520): verified only when Git proves that the
  // cited line, mapped back through the later rounds, was written by that fix.
  // `trees` are the files each round reviewed, so round N's fix is N -> N+1.
  {
    const rows = Array.from({ length: 30 }, (_, i) => `row ${i + 1} of the file\n`);
    const splice = (lines, at, drop, ...add) => [...lines.slice(0, at - 1), ...add, ...lines.slice(at - 1 + drop)];
    const top = ["new top a\n", "new top b\n", "new top c\n"];
    const fixed = splice(rows, 12, 1, "the fix wrote this\n", "and also this\n");
    const swapped = splice(rows, 12, 2, rows[12], rows[11]);
    const at = (lines) => ({ "a.txt": lines.join("") });
    const claim = (name, trees, finding, { damage, target: over = {}, middle = [], later = [], repoRoot, ledger: useLedger = true } = {}) => {
      const r = makeRepo(`fixed-${name}`);
      const heads = trees.map((files, i) => r.commit(files, `round ${i + 1}`));
      const n = heads.length;
      const history = heads.slice(1).flatMap((to, i) => r.ledgerBetween(i + 1, heads[i], to));
      const first = { id: "challenge-r1-fixed-1", round: 1, path: "a.txt", line: 12, provenance: "original", fingerprint: "new", disposition: "fix", adjudicated_priority: "P1", ...over };
      const last = { id: `challenge-r${n}-again-1`, round: n, path: "a.txt", provenance: "round:1", fingerprint: `repeat-of:${first.id}`, disposition: "defer", adjudicated_priority: "P1", ...finding };
      damage?.({ dir: r.dir, heads, history });
      const rounds = heads.map((head, i) => ({ round: i + 1, status: "complete", reviewedHead: head, findings: [first, ...middle, last, ...later].filter((f) => f.round === i + 1) }));
      for (const round of rounds) for (const f of round.findings) f.reviewedHead = round.reviewedHead;
      const corrections = applyVerification(rounds, useLedger ? history : null, { repoRoot: repoRoot ?? r.dir });
      const why = corrections.find((c) => c.finding_id === last.id && c.field === "fingerprint")?.evidence ?? "";
      return { last, why, rounds, head: heads.at(-1), dir: r.dir, repeats: evalPredicate("repeat_after_fix", {}, { currentRound: rounds.at(-1) }) };
    };
    const proven = (name, got, disposition = "fix") => {
      assert.equal(got.last.fingerprintStatus, "verified", `${name}: verified`);
      assert.equal(got.last.verifiedFingerprint, got.last.fingerprint, `${name}: keeps the claim`);
      assert.equal(got.last.fingerprintTargetDisposition, disposition, `${name}: names what the fix was`);
      assert.equal(got.repeats, got.last.fingerprint.startsWith("repeat-of:"), `${name}: repeat_after_fix`);
    };
    const refused = (name, got, because) => {
      assert.equal(got.last.fingerprintStatus, "corrected", `${name}: corrected`);
      assert.equal(got.last.verifiedFingerprint, "new", `${name}: becomes new`);
      assert.ok(got.why.startsWith(`cannot prove "${got.last.fingerprint}"`), `${name}: names the claim: ${got.why}`);
      assert.match(got.why, because, `${name}: says what was found`);
      assert.ok(got.why.endsWith(`; corrected to "new"`), `${name}: says the outcome: ${got.why}`);
      assert.equal(got.repeats, false, `${name}: never a repeat after a fix`);
    };

    // The line that fix wrote, where it was and after later rounds moved it.
    proven("same-place", claim("same-place", [at(rows), at(fixed)], { line: 12 }));
    const moved = [at(rows), at(fixed), at([...top, ...fixed])];
    const provenRepeat = claim("lines-inserted-above", moved, { line: 15 });
    proven("lines-inserted-above", provenRepeat);
    proven("lines-deleted-above", claim("lines-deleted-above", [at(rows), at(fixed), at(fixed.slice(4))], { line: 8 }));
    proven("two-later-rounds", claim("two-later-rounds", [...moved, at(splice([...top, ...fixed], 1, 5))], { line: 10 }));
    proven("file-renamed-later", claim("file-renamed-later", [at(rows), at(fixed), { "a.txt": null, "b.txt": [...top, ...fixed].join("") }], { path: "b.txt", line: 15 }));
    proven("file-renamed-by-the-fix", claim("file-renamed-by-the-fix", [at(rows), { "a.txt": null, "b.txt": fixed.join("") }], { path: "b.txt", line: 12 }));
    // Accepted limit: another line that the same fix plainly wrote.
    proven("elsewhere-in-that-fix", claim("elsewhere-in-that-fix", [at(rows), at(splice(fixed, 25, 1, "the same fix, elsewhere\n"))], { line: 25 }));

    // The number matches a line that fix added, but it is another line now.
    const wrongRepeat = claim("stale-number", moved, { line: 12 });
    refused("stale-number", wrongRepeat, /round 1's own fix: line 12 at "a\.txt" was written by no round's fix/);
    refused("rewritten-later", claim("rewritten-later", [at(rows), at(fixed), at(splice(fixed, 12, 1, "round two rewrote it\n"))], { line: 12 }), /line 12 at "a\.txt" was written by round 2's fix/);
    refused("unchanged-line", claim("unchanged-line", [at(rows), at(fixed)], { line: 20 }), /was written by no round's fix/);
    refused("fix-of-an-earlier-round", claim("fix-of-an-earlier-round", [at(rows), at(fixed), at(splice(fixed, 25, 1, "round two\n"))], { line: 12, fingerprint: "repeat-of:challenge-r2-mid-1" }, { middle: [{ id: "challenge-r2-mid-1", round: 2, path: "a.txt", line: 25, provenance: "original", fingerprint: "new", disposition: "fix", adjudicated_priority: "P1" }] }), /round 2's own fix: line 12 at "a\.txt" was written by round 1's fix/);

    // A possible origin decides provenance, but it is no proof of a repeat.
    const undecided = /decided, not proven .*round 1's fix is the latest that could have introduced this/;
    for (const [name, tree, finding] of [
      ["swapped-first", at(swapped), { line: 12 }],
      ["swapped-second", at(swapped), { line: 13 }],
      ["duplicated", at(splice(rows, 12, 1, rows[11], rows[11])), { line: 12 }],
      ["no-line", at(fixed), { line: null }],
    ]) {
      const got = claim(name, [at(rows), tree], finding);
      refused(name, got, undecided);
      assert.equal(got.last.provenanceStatus, "verified", `${name}: its origin stays decided`);
      assert.equal(got.last.verifiedProvenance, "round:1", `${name}: its origin stays round 1`);
      assert.ok(got.last.provenanceReason, `${name}: its origin stays marked as decided`);
    }
    const twins = { "a.txt": rows.join(""), "twin.txt": rows.join("") };
    refused("ambiguous-rename", claim("ambiguous-rename", [twins, { "a.txt": null, "twin.txt": null, "b.txt": fixed.join("") }], { path: "b.txt", line: 20 }), undecided);
    refused("no-rename-evidence", claim("no-rename-evidence", [{ ...at(rows), "other.txt": "one\n" }, { ...at(fixed), "other.txt": "two\n" }], { path: "other.txt", line: 1 }), /line 1 at "other\.txt" comes from another file than "a\.txt" of round 1/);
    refused("no-line-untouched", claim("no-line-untouched", [{ ...at(rows), "other.txt": "one\n" }, { ...at(fixed), "other.txt": "one\n" }], { path: "other.txt", line: null }), /the finding names no line, and "other\.txt" was written by no round's fix/);

    // A path that is freed and used again: the fix wrote the line, but in
    // another file than the one the named finding was about.
    const others = rows.map((l) => `other ${l}`);
    const otherFixed = splice(others, 12, 1, "unrelated fix\n").join("");
    const two = { ...at(rows), "b.txt": others.join("") };
    const freed = { "a.txt": null, "c.txt": fixed.join(""), "b.txt": otherFixed };
    const elsewhere = /comes from another file than "a\.txt" of round 1/;
    refused("path-reused", claim("path-reused", [two, freed, { "b.txt": null, "a.txt": otherFixed }], { line: 12 }), elsewhere);
    refused("path-reused-shifted", claim("path-reused-shifted", [two, freed, { "b.txt": null, "a.txt": top.join("") + otherFixed }], { line: 15 }), elsewhere);

    const supersedes = "supersedes:challenge-r1-fixed-1";
    // A deferred finding whose later repeat was fixed is judged by that fix.
    const deferred = { target: { disposition: "defer", adjudicated_priority: "P2" } };
    const repaired = () => [{ id: "challenge-r2-mid-1", round: 2, path: "a.txt", line: 12, provenance: "original", fingerprint: "repeat-of:challenge-r1-fixed-1", disposition: "restructure", adjudicated_priority: "P1" }];
    const chain = [at(rows), at([...rows, "end\n"]), at([...fixed, "end\n"]), at([...top, ...fixed, "end\n"])];
    proven("chain-shifted", claim("chain-shifted", chain, { line: 15 }, { ...deferred, middle: repaired() }), "restructure");
    refused("chain-stale-number", claim("chain-stale-number", chain, { line: 12 }, { ...deferred, middle: repaired() }), /round 2's own fix: line 12/);

    // A fix that failed, and a second fix for a proven repeat of the finding: a
    // claim may name any id of that defect, and either fix can have written the line.
    const again = (id, round, line, names, disposition, more = {}) => ({ id, round, path: "a.txt", line, provenance: "original", fingerprint: `repeat-of:${names}`, disposition, adjudicated_priority: "P1", ...more });
    const refixed = splice(fixed, 12, 1, "the second fix wrote this\n");
    const twice = [at(rows), at(fixed), at(refixed), at([...top, ...refixed])];
    const second = () => ({ middle: [again("challenge-r2-mid-1", 2, 12, "challenge-r1-fixed-1", "delete")] });
    const namesFirst = claim("chain-names-first", twice.slice(0, 3), { line: 12 }, second());
    proven("chain-names-first", namesFirst, "delete");
    proven("chain-names-first-shifted", claim("chain-names-first-shifted", twice, { line: 15 }, second()), "delete");
    proven("chain-names-last", claim("chain-names-last", twice, { line: 15, fingerprint: "repeat-of:challenge-r2-mid-1" }, second()), "delete");
    proven("chain-line-of-the-first-fix", claim("chain-line-of-the-first-fix", twice, { line: 16 }, second()), "fix");
    proven("chain-names-last-line-of-the-first-fix", claim("chain-names-last-line-of-the-first-fix", twice, { line: 16, fingerprint: "repeat-of:challenge-r2-mid-1" }, second()), "fix");
    proven("chain-supersedes", claim("chain-supersedes", twice, { line: 15, fingerprint: "supersedes:challenge-r1-fixed-1" }, second()), "delete");
    const thirdFix = splice(refixed, 12, 1, "the third fix wrote this\n");
    const thrice = [at(rows), at(fixed), at(refixed), at(thirdFix), at([...top, ...thirdFix])];
    const third = () => ({ middle: [...second().middle, again("challenge-r3-mid-1", 3, 12, "challenge-r2-mid-1", "restructure")] });
    proven("chain-names-first-of-three", claim("chain-names-first-of-three", thrice, { line: 15 }, third()), "restructure");
    proven("chain-names-middle-of-three", claim("chain-names-middle-of-three", thrice, { line: 15, fingerprint: "repeat-of:challenge-r2-mid-1" }, third()), "restructure");
    // Rounds 2 and 3 both name round 1's finding. Whichever id round 5 names, the
    // line of the third fix proves it, and so do the lines of the other two.
    const siblings = () => ({ middle: [...second().middle, again("challenge-r3-mid-1", 3, 12, "challenge-r1-fixed-1", "restructure")] });
    const spread = [at(rows), at(fixed), at(splice(fixed, 20, 1, "the second fix, elsewhere\n")), at(thirdFix.map((l, i) => (i === 19 ? "the second fix, elsewhere\n" : l)))];
    const secondSpread = again("challenge-r2-mid-1", 2, 12, "challenge-r1-fixed-1", "delete");
    const thirdSpread = again("challenge-r3-mid-1", 3, 12, "challenge-r1-fixed-1", "restructure");
    for (const id of ["challenge-r1-fixed-1", "challenge-r2-mid-1", "challenge-r3-mid-1"]) {
      proven(`siblings-name-${id}`, claim(`siblings-name-${id}`, thrice, { line: 15, fingerprint: `repeat-of:${id}` }, siblings()), "restructure");
      for (const [line, disposition] of [[13, "fix"], [20, "delete"], [12, "restructure"]]) {
        proven(`siblings-name-${id}-line-${line}`, claim(`siblings-name-${id}-line-${line}`, spread, { line, fingerprint: `repeat-of:${id}` }, { middle: [{ ...secondSpread }, { ...thirdSpread }] }), disposition);
      }
    }
    // Two defects of one file stay two: round 2 fixed the other one.
    const apart = (names) => ({ middle: [again("challenge-r1-other-1", 1, 25, "", "fix", { fingerprint: "new" }), again("challenge-r2-mid-1", 2, 25, names, "fix")] });
    const pair = [at(rows), at(splice(fixed, 25, 1, "first fix of the other defect\n")), at(splice(fixed, 25, 1, "second fix of the other defect\n"))];
    refused("two-defects", claim("two-defects", pair, { line: 25 }, apart("challenge-r1-other-1")), /round 1's own fix: line 25 at "a\.txt" was written by round 2's fix/);
    proven("two-defects-names-the-other", claim("two-defects-names-the-other", pair, { line: 25, fingerprint: "repeat-of:challenge-r1-other-1" }, apart("challenge-r1-other-1")));
    refused("supersedes-is-no-link", claim("supersedes-is-no-link", twice, { line: 15 }, { middle: [again("challenge-r2-mid-1", 2, 12, "", "fix", { fingerprint: "supersedes:challenge-r1-fixed-1" })] }), /round 1's own fix: line 15 at "a\.txt" was written by round 2's fix/);

    // A finding that was left open: a fix made before it does not count, and
    // without another one the check for an unresolved repeat decides.
    const open = [at(rows), at(fixed), at([...fixed, "end\n"])];
    const leftOpen = (disposition) => ({ middle: [again("challenge-r2-mid-1", 2, 12, "challenge-r1-fixed-1", disposition)] });
    for (const disposition of ["defer", "decline", "file"]) {
      const got = claim(`left-open-${disposition}`, open, { line: 12, fingerprint: "repeat-of:challenge-r2-mid-1" }, leftOpen(disposition));
      assert.deepEqual([got.last.fingerprintStatus, got.last.fingerprintTargetDisposition, got.repeats], ["verified", disposition, false], `left-open-${disposition}: an unresolved repeat`);
      const line13 = claim(`left-open-${disposition}-other-line`, open, { line: 13, fingerprint: "repeat-of:challenge-r2-mid-1" }, leftOpen(disposition));
      refused(`left-open-${disposition}-other-line`, line13, /maps to a\.txt:13 in round 2, not a\.txt:12/);
      // supersedes has no such check: with no fix of the defect nothing proves it,
      // also when another fix of that round wrote the line. A fix of the defect does.
      const noFix = claim(`left-open-${disposition}-supersedes`, [at(rows), at(fixed)], { line: 12, fingerprint: supersedes }, { target: { disposition } });
      refused(`left-open-${disposition}-supersedes`, noFix, /^cannot prove "supersedes:challenge-r1-fixed-1": the named finding has no fix;/);
      proven(`left-open-${disposition}-supersedes-fixed`, claim(`left-open-${disposition}-supersedes-fixed`, open, { line: 12, fingerprint: "supersedes:challenge-r2-mid-1" }, leftOpen(disposition)));
      proven(`left-open-${disposition}-names-the-first`, claim(`left-open-${disposition}-names-the-first`, open, { line: 12 }, leftOpen(disposition)));
    }
    proven("chain-deferred-then-fixed-twice", claim("chain-deferred-then-fixed-twice", [at(rows), at([...rows, "end\n"]), at([...fixed, "end\n"]), at([...refixed, "end\n"])], { line: 13 }, { ...deferred, middle: [...repaired(), again("challenge-r3-mid-1", 3, 12, "challenge-r2-mid-1", "fix")] }), "restructure");
    proven("chain-renamed", claim("chain-renamed", [at(rows), { "a.txt": null, "b.txt": fixed.join("") }, { "b.txt": refixed.join("") }], { path: "b.txt", line: 12 }, { middle: [again("challenge-r2-mid-1", 2, 12, "challenge-r1-fixed-1", "fix", { path: "b.txt" })] }));
    // A finding that is not a proven repeat is no link of the chain.
    refused("chain-unproven-link", claim("chain-unproven-link", twice, { line: 15 }, { middle: [again("challenge-r2-mid-1", 2, 20, "challenge-r1-fixed-1", "fix")] }), /round 1's own fix: line 15 at "a\.txt" was written by round 2's fix/);
    refused("chain-declined-link", claim("chain-declined-link", twice, { line: 15 }, { middle: [again("challenge-r2-mid-1", 2, 12, "challenge-r1-fixed-1", "decline")] }), /round 1's own fix: line 15 at "a\.txt" was written by round 2's fix/);
    refused("chain-neither-fix", claim("chain-neither-fix", twice, { line: 1 }, second()), /against round 1's or round 2's own fix: line 1 at "a\.txt" was written by round 3's fix/);

    // supersedes gets the same proof, and never counts as a repeat after a fix.
    proven("supersedes-shifted", claim("supersedes-shifted", moved, { line: 15, fingerprint: supersedes }));
    refused("supersedes-stale-number", claim("supersedes-stale-number", moved, { line: 12, fingerprint: supersedes }), /was written by no round's fix/);

    // Damaged history proves nothing. The claim is corrected, and the origin
    // stays unverified, so the claim is never what makes such a round
    // publishable. Line 12 is one that the change ledger alone would accept.
    for (const [name, damage, because] of [
      ["missing-head", ({ heads }) => { heads[0] = "3".repeat(40); }, /round 1's reviewed head could not be verified as a commit/],
      ["grafted", ({ dir, heads }) => { mkdirSync(path.join(dir, ".git", "info"), { recursive: true }); writeFileSync(path.join(dir, ".git", "info", "grafts"), `${heads[1]}\n`); }, /grafted or unreadable/],
      ["ledger-conflict", ({ history }) => { history[0].added_lines.push(29); }, /conflict with Git diff/],
    ]) {
      const got = claim(name, [at(rows), at(fixed)], { line: 12 }, { damage });
      refused(name, got, because);
      assert.equal(got.last.provenanceStatus, "unverified", `${name}: the origin still blocks the round`);
    }

    // Archived commits: only the change ledger is left, and it cannot follow a
    // line that a later round's edit at or above it may have moved.
    const archive = path.join(root, "fixed-archive");
    mkdirSync(archive);
    execFileSync("git", ["init", "-q", "-b", "main"], { cwd: archive, env: gitEnv });
    const below = [at(rows), at(fixed), at(splice(fixed, 25, 1, "later, below\n"))];
    proven("archived", claim("archived", below, { line: 12 }, { repoRoot: archive }));
    refused("archived-moved", claim("archived-moved", moved, { line: 12 }, { repoRoot: archive }), /its region was later modified/);
    refused("archived-other-line", claim("archived-other-line", below, { line: 5 }, { repoRoot: archive }), /was written by no round's fix/);
    const blind = claim("no-ledger", [at(rows), at(fixed)], { line: 12 }, { ledger: false });
    assert.equal(blind.last.fingerprintStatus, "unverified", "no-ledger: nothing is decided without a change ledger");
    assert.equal(blind.repeats, false);

    // The stage exit: the same P1 on the same history ends the stage when the
    // repeat is proven, and does not when the claim was corrected.
    const convergence = { converged: { kind: "all", list: [{ predicate: "no_gating_findings" }] }, diverging: { kind: "any", list: [{ predicate: "repeat_after_fix" }] } };
    const outcome = ({ rounds, head, dir }) => computeVerdict({ stage: "challenge", rounds, convergence, cap: 9, minRounds: 1, currentHead: head, ancestryOpts: { headsMap: null, repoRoot: dir } }).outcome;
    assert.equal(outcome(provenRepeat), "diverging");
    assert.equal(outcome(namesFirst), "diverging");
    assert.equal(outcome(wrongRepeat), "continue");

    // A named finding that was left open while its defect was fixed: first the
    // proof by a fix, its own round's included, then the unresolved check.
    const ended = (lines, ...more) => at([...lines, ...more]);
    const beside = splice(rows, 13, 1, "the fix changed only this\n");
    for (const disposition of ["defer", "decline", "file"]) {
      const open = again("challenge-r2-mid-1", 2, 12, "challenge-r1-fixed-1", disposition);
      const naming = (line) => ({ line, fingerprint: "repeat-of:challenge-r2-mid-1" });

      // Round 2 reported it twice, left one report open and fixed the other.
      const sameRound = () => ({ middle: [{ ...open }, again("challenge-r2-mid-2", 2, 12, "challenge-r1-fixed-1", "fix")] });
      // Round 3 fixed a sibling, and that fix wrote the line.
      const sibling = () => ({ middle: [{ ...open }, again("challenge-r3-mid-1", 3, 12, "challenge-r1-fixed-1", "delete")] });
      const later = [at(rows), at(fixed), ended(fixed, "end\n"), ended(refixed, "end\n"), ended([...top, ...refixed], "end\n")];
      for (const [name, trees, line, by, fixedAs] of [
        ["fixed-in-its-round", twice.slice(0, 3), 12, sameRound, "fix"],
        ["fixed-in-its-round-shifted", twice, 15, sameRound, "fix"],
        ["sibling-fixed-later", later.slice(0, 4), 12, sibling, "delete"],
        ["sibling-fixed-later-shifted", later, 15, sibling, "delete"],
      ]) {
        const got = claim(`${name}-${disposition}`, trees, naming(line), by());
        proven(`${name}-${disposition}`, got, fixedAs);
        assert.equal(outcome(got), "diverging", `${name}-${disposition}: exit`);
      }

      // The same sibling's fix left the line alone: the finding recurs unchanged.
      const untouched = [at(rows), ended(rows, "end\n"), ended(rows, "end\n", "end 2\n"), ended(beside, "end\n", "end 2\n"), ended([...top, ...beside], "end\n", "end 2\n")];
      const spared = () => ({ target: { disposition: "defer", adjudicated_priority: "P2" }, ...sibling() });
      for (const [name, trees, line] of [["spared", untouched.slice(0, 4), 12], ["spared-shifted", untouched, 15]]) {
        const got = claim(`${name}-${disposition}`, trees, naming(line), spared());
        assert.deepEqual([got.last.fingerprintStatus, got.last.verifiedFingerprint, got.last.fingerprintTargetDisposition, got.repeats], ["verified", "repeat-of:challenge-r2-mid-1", disposition, false], `${name}-${disposition}: an unresolved repeat`);
        assert.equal(outcome(got), "continue", `${name}-${disposition}: exit`);
      }
      proven(`spared-changed-line-${disposition}`, claim(`spared-changed-line-${disposition}`, untouched.slice(0, 4), naming(13), spared()), "delete");
      refused(`spared-neither-${disposition}`, claim(`spared-neither-${disposition}`, untouched.slice(0, 4), naming(20), spared()), /against round 3's own fix: line 20 at "a\.txt" was written by no round's fix; nor as an unresolved repeat: line 20 at "a\.txt" maps to a\.txt:20 in round 2, not a\.txt:12;/);
    }
  }

  // Archived-repo fallback (commits absent from --repo-root) uses ledger-only check.
  const emptyDir = path.join(root, "archived-empty");
  mkdirSync(emptyDir, { recursive: true });
  execFileSync("git", ["init", "-q", "-b", "main"], { cwd: emptyDir, env: gitEnv });
  const dead1 = "1".repeat(40), dead2 = "2".repeat(40);
  for (const [ledger, wantStatus, wantFp] of [
    [[], "verified", "repeat-of:challenge-r1-test-1"],
    [[{ round: 1, path: skillPath, added_lines: [3220], deleted_lines: [] }], "corrected", "new"],
  ]) {
    const af1 = { id: "challenge-r1-test-1", round: 1, reviewedHead: dead1, path: skillPath, line: 3216, provenance: "original", fingerprint: "new", disposition: "defer" };
    const af2 = { id: "challenge-r2-test-1", round: 2, reviewedHead: dead2, path: skillPath, line: 3216, provenance: "original", fingerprint: "repeat-of:challenge-r1-test-1", disposition: "defer" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: dead1, findings: [af1] },
        { round: 2, status: "complete", reviewedHead: dead2, findings: [af2] },
      ],
      ledger,
      { repoRoot: emptyDir },
    );
    assert.equal(af2.fingerprintStatus, wantStatus);
    assert.equal(af2.verifiedFingerprint, wantFp);
  }
} finally {
  rmSync(root, { recursive: true, force: true });
}
NODE

echo "== a claim that names a finding of another stage (#2579) =="
CROSS_TMP="${scratch}" node --input-type=module <<'NODE'
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { applyVerification } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";

const engine = "ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
const fixture = "ai/schemas/fixtures/exit/cross-stage-authorized-challenge-round-review-computes";
const envelope = JSON.parse(readFileSync(path.join(fixture, "run/passes/review-r1-codex-cli.json"), "utf8"));
const H = ["01", "02", "03", "04"].map((byte) => byte.repeat(20));
const chain = Object.fromEntries(H.map((sha, i) => [sha, { parent: H[i - 1] ?? null }]));
const pass = (stage, round, head, fingerprint = "new", more = {}) => ({ stage, round, head, fingerprint, id: `${stage}-r${round}-codex-cli-1`, disposition: "fix", ...more });

// A whole run on disk, judged by the engine's own command line. `passes` are in
// receipt order; the last one of `stage` holds the claim under test.
function judge(stage, passes, { heads = chain, history = [] } = {}) {
  const dir = mkdtempSync(path.join(process.env.CROSS_TMP, "cross-stage-"));
  for (const sub of ["passes", "adjudications"]) mkdirSync(path.join(dir, sub));
  const put = (name, value) => writeFileSync(path.join(dir, name), JSON.stringify(value));
  const run = { run_id: envelope.run.run_id, initiated_by: "human", receipts: [] };
  let active = null;
  for (const p of passes) {
    if (p.stage !== active) {
      const back = active === "review" ? ["implement", "verify"] : [];
      run.receipts.push(...[...back, p.stage].map((name) => ({ kind: "transition", stage: name })));
      active = p.stage;
    }
    const file = `${p.stage}-r${p.round}-codex-cli`;
    if (!p.unreceipted) run.receipts.push({ kind: "pass", file });
    const doc = structuredClone(envelope);
    doc.head = p.head;
    doc.status = p.status ?? "completed";
    doc.run.run_id = p.runId ?? run.run_id;
    Object.assign(doc.payload, { stage: p.stage, round: p.round, reviewed_head: p.head, counts: { P0: 0, P1: 1, P2: 0, P3: 0 } });
    // Class "design" keeps provenance_share out of every verdict below.
    doc.payload.findings = [{ id: p.id, path: "scripts/a.mjs", line: 5, class: "design", provenance: "original", fingerprint: p.fingerprint, priority: "P1", recommended_disposition: "fix", evidence: "evidence text" }];
    put(`passes/${file}.json`, doc);
    put(`adjudications/${p.stage}-r${p.round}.json`, { schema: 2, run_id: run.run_id, stage: p.stage, round: p.round, reviewed_head: p.head,
      adjudications: [{ finding_id: p.id, reviewer_priority: "P1", adjudicated_priority: "P1", disposition: p.disposition, reason: "confirmed", evidence: "confirmed", override: null }] });
  }
  put("run.json", run);
  put("heads.json", heads);
  put("history.json", history);
  const last = passes.filter((p) => p.stage === stage).at(-1);
  const r = spawnSync(process.execPath, [engine, "--run", dir, "--stage", stage, "--policy", path.join(fixture, "policy.toml"), "--current-head", last.head,
    ...(history === null ? [] : ["--history", path.join(dir, "history.json")]), "--json"], { encoding: "utf8" });
  const verdict = JSON.parse(r.stdout);
  assert.notEqual(verdict.outcome, "indeterminate", verdict.reason);
  const { verified_findings, corrections, ...exit } = verdict;
  const judged = (id) => {
    const f = verified_findings.find((v) => v.id === id);
    return [f.fingerprint_status, f.verified_fingerprint, corrections.find((c) => c.finding_id === id && c.field === "fingerprint")?.evidence ?? null];
  };
  return { ...Object.fromEntries(["status", "value", "why"].map((key, i) => [key, judged(last.id)[i]])), judged, exit };
}
const settled = (name, got, claim, stage, other) => assert.deepEqual([got.status, got.value, got.why],
  ["corrected", "new", `cannot prove "${claim}": it names a finding of ${other}, and a claim is judged only against the ${stage} stage's own rounds; corrected to "new"`], name);
const open = (name, got, claim) => assert.deepEqual([got.status, got.value, got.why], ["unverified", claim, null], name);

for (const kind of ["repeat-of", "supersedes"]) {
  const claim = `${kind}:challenge-r2-codex-cli-1`;
  for (const [disposition, history] of [["fix", []], ["defer", []], ["decline", null]]) {
    const before = [pass("challenge", 1, H[0]), pass("challenge", 2, H[1], "new", { disposition })];
    const got = judge("review", [...before, pass("review", 1, H[2], claim)], { history });
    settled(`${claim} (${disposition})`, got, claim, "review", "challenge round 2");
    // Apart from the claim itself, the stage ends exactly as for a new finding.
    assert.deepEqual(got.exit, judge("review", [...before, pass("review", 1, H[2])], { history }).exit, `${claim} (${disposition}): the exit`);
  }

  // An id that no pass of the run holds, however much it looks like one that could.
  const first = pass("challenge", 1, H[0]);
  for (const id of ["challenge-r9-codex-cli-1", "challenge-r1-codex-cli-2", "integration-r1-human-1", "review-r9-codex-cli-1"]) {
    open(id, judge("review", [first, pass("review", 1, H[1], `${kind}:${id}`)]), `${kind}:${id}`);
  }
  // A pass that the engine does not accept: without a receipt, blocked, of another run.
  for (const rejected of [{ unreceipted: true }, { status: "blocked" }, { runId: "run-another-one" }]) {
    const passes = [{ ...pass("challenge", 1, H[0]), ...rejected }, pass("review", 1, H[1], `${kind}:challenge-r1-codex-cli-1`)];
    open(JSON.stringify(rejected), judge("review", passes), `${kind}:challenge-r1-codex-cli-1`);
  }
  // A dropped round of the claim's own stage: review round 1 is off the branch.
  const dropped = [first, pass("review", 1, H[1]), pass("review", 2, H[2], `${kind}:review-r1-codex-cli-1`)];
  open("a dropped round", judge("review", dropped, { heads: { [H[2]]: { parent: null } } }), `${kind}:review-r1-codex-cli-1`);
  // The other stage's round may be off the branch: its pass was accepted, and nothing is traced.
  settled("a dropped round of the other stage", judge("review", [first, pass("review", 1, H[1], `${kind}:${first.id}`)], { heads: { [H[1]]: { parent: null } } }), `${kind}:${first.id}`, "review", "challenge round 1");

  // Back to challenge after review. Challenge round 2 may name the review finding.
  // Round 1 came before that finding, so its claim is false and stays open, as it
  // was when round 1 was judged.
  const later = `${kind}:review-r1-codex-cli-1`;
  const back = judge("challenge", [pass("challenge", 1, H[0], later), pass("review", 1, H[1]), pass("challenge", 2, H[2], later)]);
  settled("back to challenge", back, later, "challenge", "review round 1");
  assert.deepEqual(back.judged("challenge-r1-codex-cli-1"), ["unverified", later, null], "a finding that did not exist yet");
}

// A repeat within the stage still ends it; the same finding naming the challenge one does not.
const wrote = { history: [{ round: 1, path: "scripts/a.mjs", added_lines: [5], deleted_lines: [] }] };
const naming = (id) => judge("review", [pass("challenge", 1, H[0]), pass("review", 1, H[1]), pass("review", 2, H[2], `repeat-of:${id}`)], wrote);
const own = naming("review-r1-codex-cli-1");
assert.deepEqual([own.status, own.value, own.exit.outcome, own.exit.reason], ["verified", "repeat-of:review-r1-codex-cli-1", "diverging", "repeat_after_fix"]);
const cross = naming("challenge-r1-codex-cli-1");
settled("on a line the stage's own fix wrote", cross, "repeat-of:challenge-r1-codex-cli-1", "review", "challenge round 1");
assert.equal(cross.exit.outcome, "continue");

// The finding's own stage is asked first. No accepted run holds one id twice, so
// only a direct call can show the order.
const mine = { id: "review-r1-codex-cli-1", round: 1, path: "scripts/a.mjs", line: 5, provenance: "original", fingerprint: "new", disposition: "defer", receiptSeq: 3 };
const again = { ...mine, id: "review-r2-codex-cli-1", round: 2, fingerprint: `repeat-of:${mine.id}`, receiptSeq: 4 };
applyVerification([{ round: 1, findings: [mine] }, { round: 2, findings: [again] }], [], { otherStages: new Map([[mine.id, { stage: "challenge", round: 1, receiptSeq: 1 }]]) });
assert.deepEqual([again.fingerprintStatus, again.verifiedFingerprint], ["verified", again.fingerprint], "the own stage comes first");
console.log("claims across stages OK");
NODE

echo "== what a fix changed, whatever Git settings and attributes hide (#2578) =="
SHAPE_TMP="${scratch}" node --input-type=module <<'NODE'
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { chmodSync, mkdtempSync, mkdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { ledgerDiffEnv } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
import { ledgerEntries } from "./ai/skills/universal/dev-flow-support/assets/run-record.mjs";

const engine = "ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
const fixture = "ai/schemas/fixtures/exit/cross-stage-authorized-challenge-round-review-computes";
const envelope = JSON.parse(readFileSync(path.join(fixture, "run/passes/review-r1-codex-cli.json"), "utf8"));
const root = mkdtempSync(path.join(process.env.SHAPE_TMP, "shapes-"));
// Only the settings of each case count, not those of the host.
for (const key of Object.keys(process.env)) if (/^GIT_(DIR|WORK_TREE|INDEX_FILE|COMMON_DIR|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX|DIFF_OPTS|CONFIG.*|ATTR_.*)$/.test(key)) delete process.env[key];
Object.assign(process.env, { GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1", HOME: root, XDG_CONFIG_HOME: root });
const git = (dir, ...args) => execFileSync("git", args, { cwd: dir, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], maxBuffer: 64 * 1024 * 1024 }).trim();
const [, major, minor] = /(\d+)\.(\d+)/.exec(git(root, "version")).map(Number);
const readsMarks = major < 2 || (major === 2 && minor < 41);
if (readsMarks) console.log(`skipped: Git ${major}.${minor} does not know GIT_ATTR_SOURCE, so no case marks a file in .gitattributes`);

// Two commits: `before`, and the fix of round 1. A file is its content, null to
// delete it, a link's { target } or { text, mode }; the key "sub" is a submodule's commit.
function history(name, { before, fix, config = {}, attributes = "", init = [] }) {
  const dir = path.join(root, name.replace(/[^a-z0-9]+/gi, "-"));
  mkdirSync(dir);
  git(dir, "init", "-q", "-b", "main", ...init);
  for (const [key, value] of Object.entries({ "user.name": "Test", "user.email": "test@example.invalid", "commit.gpgsign": "false", ...config })) git(dir, "config", key, value);
  const commit = ({ sub, ...files }) => {
    for (const [file, body] of Object.entries(files)) {
      const full = path.join(dir, file);
      rmSync(full, { force: true });
      if (body === null) continue;
      if (body.target) symlinkSync(body.target, full);
      else writeFileSync(full, body.text ?? body);
      if (body.mode) chmodSync(full, body.mode);
    }
    git(dir, "add", "-A", "--", ".", ":(exclude)sub");
    if (sub) git(dir, "update-index", "--add", "--cacheinfo", `160000,${sub},sub`);
    git(dir, "commit", "-qm", "commit");
    return git(dir, "rev-parse", "HEAD");
  };
  return { dir, heads: [commit({ "still.txt": "still\n", ...(attributes ? { ".gitattributes": attributes } : {}), ...before }), commit(fix)] };
}

// A whole run on disk with one finding per cited place in round 2, judged by the
// engine's own command line on the rows of the real ledger writer.
function judge(name, { dir, heads }, cites) {
  const run = mkdtempSync(path.join(root, "run-"));
  for (const sub of ["passes", "adjudications"]) mkdirSync(path.join(run, sub));
  const put = (file, value) => writeFileSync(path.join(run, file), JSON.stringify(value));
  const receipts = [{ kind: "transition", stage: "review" }];
  for (const [i, places] of [["still.txt:1"], Object.keys(cites)].entries()) {
    const round = i + 1;
    const findings = places.map((place, k) => {
      const [, file, line] = /^([^:]+)(?::([0-9]+))?$/.exec(place);
      // Class "design" keeps provenance_share out of the verdict.
      return { id: `review-r${round}-codex-cli-${k + 1}`, path: file, line: line ? Number(line) : null, class: "design", provenance: "original", fingerprint: "new", priority: "P1", recommended_disposition: "fix", evidence: "evidence text" };
    });
    const doc = structuredClone(envelope);
    doc.head = heads[i];
    Object.assign(doc.payload, { stage: "review", round, reviewed_head: heads[i], findings, counts: { P0: 0, P1: findings.length, P2: 0, P3: 0 } });
    put(`passes/review-r${round}-codex-cli.json`, doc);
    receipts.push({ kind: "pass", file: `review-r${round}-codex-cli` });
    put(`adjudications/review-r${round}.json`, { schema: 2, run_id: envelope.run.run_id, stage: "review", round, reviewed_head: heads[i],
      adjudications: findings.map((f) => ({ finding_id: f.id, reviewer_priority: "P1", adjudicated_priority: "P1", disposition: "fix", reason: "confirmed", evidence: "confirmed", override: null })) });
  }
  put("run.json", { run_id: envelope.run.run_id, initiated_by: "human", receipts });
  const ledger = ledgerEntries(1, heads[0], heads[1], dir);
  put("history.json", ledger);
  const r = spawnSync(process.execPath, [engine, "--run", run, "--stage", "review", "--policy", path.join(fixture, "policy.toml"), "--current-head", heads[1],
    "--repo-root", dir, "--history", path.join(run, "history.json"), "--json"], { encoding: "utf8" });
  const verdict = JSON.parse(r.stdout);
  assert.notEqual(verdict.outcome, "indeterminate", `${name}: ${verdict.reason}`);
  const got = Object.fromEntries(Object.keys(cites).map((place, k) => {
    const f = verdict.verified_findings.find((v) => v.id === `review-r2-codex-cli-${k + 1}`);
    return [place, `${f.provenance_status === "unverified" ? "unverified" : f.verified_provenance}${f.provenance_reason ? " decided" : ""}`];
  }));
  assert.deepEqual(got, cites, name);
  return ledger;
}
const rows = (ledger) => Object.fromEntries(ledger.map((e) => [e.path, [e.added_lines, e.deleted_lines, e.renamed_from]]));
const check = (name, shape, cites, wantRows) => {
  const made = history(name, shape);
  assert.deepEqual(rows(judge(name, made, cites)), wantRows, `${name}: ledger`);
  return made;
};

// 1. A fix that moves a submodule. The rows are the same however it is hidden,
//    and so are the paths that the engine and the ledger compare.
const modules = (more = "") => `[submodule "sub"]\n\tpath = sub\n\turl = https://example.invalid/sub\n${more}`;
for (const [name, more, config] of [
  ["submodule in sight", "", {}],
  ["diff.ignoreSubmodules", "", { "diff.ignoreSubmodules": "all" }],
  ["ignore in .gitmodules", "\tignore = all\n", {}],
  ["submodule.sub.ignore", "", { "submodule.sub.ignore": "all" }],
]) {
  check(name, { config, before: { ".gitmodules": modules(more), "a.txt": "one\n", sub: "1".repeat(40) }, fix: { "a.txt": "one\ntwo\n", sub: "2".repeat(40) } },
    { "a.txt:1": "original", "a.txt:2": "round:1", "a.txt": "round:1 decided", "still.txt": "original", sub: "round:1 decided", "gone.txt": "round:1 decided", "a.txt:9": "round:1 decided" },
    { "a.txt": [[2], [], null], sub: [[1], [1], null] });
}

// 2. A text file that attributes keep out of text diffs is traced like any other.
const text = "a\nb\nc\nd\ne\nf\n";
const edited = "a\nb\nnew\nc\nd\ne\nf\n";
const lines = { "x.lock:1": "original", "x.lock:3": "round:1", "x.lock:7": "original", "x.lock": "round:1 decided" };
const marks = [
  ["no mark", "", {}],
  ["-diff", "*.lock -diff\n", {}],
  ["binary", "*.lock binary\n", {}],
  ["-diff for every path", "* -diff\n", {}],
  ["a binary driver", "*.lock diff=opaque\n", { "diff.opaque.binary": "true" }],
  ["the user's attributes", "", { "core.attributesFile": path.join(root, "user-attributes") }],
];
writeFileSync(path.join(root, "user-attributes"), "*.lock -diff\n");
for (const [name, attributes, config] of marks) {
  if (attributes && readsMarks) continue;
  const at = (what) => `${name}: ${what}`;
  check(at("changed"), { attributes, config, before: { "x.lock": text }, fix: { "x.lock": edited } }, lines, { "x.lock": [[3], [], null] });
  check(at("added"), { attributes, config, before: {}, fix: { "x.lock": "a\nb\n" } }, { "x.lock:2": "round:1" }, { "x.lock": [[1, 2], [], null] });
  check(at("renamed"), { attributes, config, before: { "w.lock": text }, fix: { "w.lock": null, "x.lock": edited } }, lines, { "x.lock": [[3], [], "w.lock"] });
  // The content decides what is binary, with every mark.
  check(at("binary content"), { attributes, config, before: { "x.lock": "\0one\n" }, fix: { "x.lock": "\0two\n" } }, { "x.lock:1": "round:1 decided", "x.lock": "round:1 decided" }, { "x.lock": [[], [], null] });
}
if (!readsMarks) check("a mark that asks for text", { attributes: "*.lock diff\n", before: { "x.lock": "\0one\n" }, fix: { "x.lock": "a\nb\n" } }, { "x.lock:1": "round:1 decided" }, { "x.lock": [[], [], null] });

// 3. Shapes that were settled before and stay as they were.
const long = "x\n".repeat(100001);
check("too many lines", { before: { "x.txt": long }, fix: { "x.txt": `${long}y\n` } }, { "x.txt:1": "round:1 decided", "x.txt": "round:1 decided" }, { "x.txt": [[100002], [], null] });
check("mode only", { before: { "x.sh": { text, mode: 0o644 } }, fix: { "x.sh": { text, mode: 0o755 } } }, { "x.sh:1": "original", "x.sh": "round:1 decided" }, { "x.sh": [[], [], null] });
check("symbolic link", { before: { x: { target: "a" } }, fix: { x: { target: "b" } } }, { "x:1": "round:1 decided", x: "round:1 decided" }, { x: [[1], [1], null] });

// 4. The empty tree is known where it is not stored: here, in a bare clone and in
//    a partial clone that cannot fetch, and under its other id in SHA-256.
const marked = { attributes: readsMarks ? "" : "*.lock -diff\n", before: { "x.lock": text }, fix: { "x.lock": edited } };
const origin = history("origin", { ...marked, config: { "uploadpack.allowFilter": "true" } });
const notStored = (dir, id) => {
  const loose = path.join(git(dir, "rev-parse", "--path-format=absolute", "--git-dir"), "objects", id.slice(0, 2), id.slice(2));
  assert.throws(() => readFileSync(loose), { code: "ENOENT" }, `${dir}: the empty tree is stored`);
};
for (const [name, ...options] of [["bare", "--bare"], ["partial", "--filter=blob:none"]]) {
  const dir = path.join(root, `clone-${name}`);
  git(root, "clone", "-q", ...options, pathToFileURL(origin.dir).href, dir);
  if (name === "partial") {
    // Only the blobs that the diff itself needs are fetched before the remote goes.
    git(dir, "cat-file", "-e", `${origin.heads[0]}:x.lock`);
    git(dir, "config", "remote.origin.url", pathToFileURL(path.join(root, "gone")).href);
  }
  notStored(dir, ledgerDiffEnv(origin.heads[0]).GIT_ATTR_SOURCE);
  assert.deepEqual(rows(judge(`${name} clone`, { dir, heads: origin.heads }, lines)), { "x.lock": [[3], [], null] }, `${name} clone: ledger`);
}
const sha256 = history("sha256", { ...marked, init: ["--object-format=sha256"] });
assert.equal(sha256.heads[0].length, 64);
for (const [dir, head] of [[origin.dir, origin.heads[0]], [sha256.dir, sha256.heads[0]]]) {
  const id = ledgerDiffEnv(head).GIT_ATTR_SOURCE;
  assert.equal(execFileSync("git", ["hash-object", "-t", "tree", "--stdin"], { cwd: dir, input: "", encoding: "utf8" }).trim(), id);
  notStored(dir, id);
}
// The engine reads SHA-1 commits only, so here the writer's rows are the answer.
assert.deepEqual(rows(ledgerEntries(1, ...sha256.heads, sha256.dir)), { "x.lock": [[3], [], null] }, "SHA-256: ledger");

// 5. Settings that change what a diff prints add no unchanged line to a row, and
//    leave the row of a submodule as it is.
const twoEdits = { before: { "x.txt": text }, fix: { "x.txt": "a\nB\nc\nD\ne\nf\n" } };
const between = { "x.txt:2": "round:1", "x.txt:3": "original", "x.txt:4": "round:1" };
const twoRows = { "x.txt": [[2, 4], [2, 4], null] };
check("diff.interHunkContext", { ...twoEdits, config: { "diff.interHunkContext": "1" } }, between, twoRows);
process.env.GIT_DIFF_OPTS = "--unified=3";
check("GIT_DIFF_OPTS", twoEdits, between, twoRows);
delete process.env.GIT_DIFF_OPTS;
for (const format of ["log", "diff"]) {
  check(`diff.submodule ${format}`, { config: { "diff.submodule": format }, before: { ".gitmodules": modules(), sub: "1".repeat(40) }, fix: { sub: "2".repeat(40) } }, { sub: "round:1 decided" }, { sub: [[1], [1], null] });
}

// 6. The settings are written once; no diff of the three programs has its own.
for (const file of ["dev-flow-support/assets/dev-flow-exit.mjs", "dev-flow-support/assets/run-record.mjs", "review/assets/recover-retained-round.mjs"]) {
  const source = readFileSync(`ai/skills/universal/${file}`, "utf8");
  assert.equal(source.split(/--no-textconv/).length - 1, file.endsWith("dev-flow-exit.mjs") ? 1 : 0, `${file}: a diff with its own settings`);
  assert.match(source, /\.\.\.LEDGER_DIFF/, file);
}
// The machine's own attributes file cannot be set up here.
assert.equal(ledgerDiffEnv(origin.heads[0]).GIT_ATTR_NOSYSTEM, "1");
console.log("hidden changes OK");
NODE

echo "== ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs: an unavailable ledger fails safe, distinct from a real-but-empty one =="
node --input-type=module -e '
import { loadLedger, verifyProvenance } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

// --repo-root names the (unimplemented) production git adapter, and passing
// NEITHER --history nor --repo-root is the advertised no-flags usage: both
// must return null (unavailable), never [] (a real ledger that happens to be
// empty) — the two must drive verifyProvenance to different, non-silent
// conclusions for the identical asserted claim, or an "original" assertion
// could evade provenance_share divergence just by there being no evidence
// source configured at all (challenge round 3, confirmed).
assert.equal(loadLedger({ repoRoot: "." }), null);
assert.equal(loadLedger({}), null);

// A genuinely real-but-empty ledger is still reachable — explicitly, via
// --history naming a file that legitimately contains no entries.
const dir = mkdtempSync(path.join(tmpdir(), "dfe-ledger-"));
const emptyHistoryFile = path.join(dir, "history.json");
writeFileSync(emptyHistoryFile, "[]");
assert.deepEqual(loadLedger({ historyFile: emptyHistoryFile }), []);
rmSync(dir, { recursive: true, force: true });

const originalClaim = { provenance: "original", line: 10, path: "scripts/example.mjs", round: 2 };

const withRealEmptyLedger = verifyProvenance(originalClaim, []);
assert.equal(withRealEmptyLedger.status, "verified", "a real, merely-empty ledger legitimately confirms an untouched original claim");

const withUnavailableLedger = verifyProvenance(originalClaim, null);
assert.equal(withUnavailableLedger.status, "unverified", "an UNAVAILABLE ledger must never verify a claim it never actually checked");

console.log("ledger-availability smoke check OK");
'

echo "== ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs: split-candidate boundary cases (#747) =="
node --input-type=module -e '
import { computeSplitCandidate } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
import assert from "node:assert/strict";

// Findings arrive at computeSplitCandidate already carrying the adjudicated
// priority and the VERIFIED provenance applyVerification computed — the same
// state computeVerdict sees. These fixtures build that state directly so the
// boundary cases stay readable; the end-to-end path is the
// omator-648-split-candidate-at-r9 conformance fixture.
const finding = (id, path, round, provenance, priority = "P1", provenanceStatus = "verified") => ({
  id,
  path,
  round,
  adjudicated_priority: priority,
  verifiedProvenance: provenance,
  provenanceStatus,
});
const complete = (round, findings) => ({ round, status: "complete", findings });

// A single round can never be a split candidate: "concentrating across
// consecutive rounds" needs a previous round to have concentrated in.
const loneRound = [complete(1, [finding("review-r1-f-1", "a.ts", 1, "round:0")])];
const lone = computeSplitCandidate(loneRound, 0, []);
assert.equal(lone.detected, false);
assert.equal(lone.reason, "not_consecutive");

// A round with no gating findings has nothing to concentrate, and says so
// distinctly rather than reporting a negative concentration verdict.
const cleanRound = [complete(1, [finding("review-r1-f-1", "a.ts", 1, "original", "P2")])];
const clean = computeSplitCandidate(cleanRound, 0, []);
assert.equal(clean.reason, "no_gating_findings");
assert.equal(clean.mechanism, null);
assert.equal(clean.concentration, 0);

// Two adjacent rounds concentrated in one mechanism, with the current round
// attributed to the previous round s own fix: the detected case.
const detectedRounds = [
  complete(1, [finding("review-r1-f-1", "m.ts", 1, "round:0")]),
  complete(2, [finding("review-r2-f-1", "m.ts", 2, "round:1"), finding("review-r2-f-2", "m.ts", 2, "round:1")]),
];
const detected = computeSplitCandidate(detectedRounds, 1, []);
assert.equal(detected.detected, true);
assert.equal(detected.mechanism, "m.ts");
assert.equal(detected.concentration, 1);
assert.deepEqual(detected.introduced_by_rounds, [1]);
assert.deepEqual(detected.consecutive_rounds, [1, 2]);
assert.deepEqual(detected.finding_ids, ["review-r2-f-1", "review-r2-f-2"]);

// One stray finding elsewhere breaks unanimity — the knob-free concentration
// test is ALL of the round s gating findings, never a tunable majority.
const strayRounds = [
  complete(1, [finding("review-r1-f-1", "m.ts", 1, "round:0")]),
  complete(2, [
    finding("review-r2-f-1", "m.ts", 2, "round:1"),
    finding("review-r2-f-2", "m.ts", 2, "round:1"),
    finding("review-r2-f-3", "other.ts", 2, "original"),
  ]),
];
const stray = computeSplitCandidate(strayRounds, 1, []);
assert.equal(stray.detected, false);
assert.equal(stray.reason, "not_concentrated");
assert.equal(stray.mechanism, "m.ts");
assert.ok(stray.concentration < 1);

// A rename between rounds is ONE mechanism, not two paths that never
// concentrate: the ledger s rename chain resolves both to the origin path.
const renameLedger = [
  { round: 1, path: "m.ts", added_lines: [10], deleted_lines: [], renamed_from: null },
  { round: 2, path: "renamed.ts", added_lines: [10], deleted_lines: [], renamed_from: "m.ts" },
];
const renamedRounds = [
  complete(2, [finding("review-r2-f-1", "m.ts", 2, "round:1")]),
  complete(3, [finding("review-r3-f-1", "renamed.ts", 3, "round:2")]),
];
const renamed = computeSplitCandidate(renamedRounds, 1, renameLedger);
assert.equal(renamed.mechanism, "m.ts", "a renamed mechanism resolves to its origin path");
assert.equal(renamed.detected, true);

// An unverified provenance claim leaves BOTH sides of the share, exactly as
// predicate_provenance_share treats it — evidence nobody could check must
// neither manufacture nor mask the signal.
const unverifiedRounds = [
  complete(1, [finding("review-r1-f-1", "m.ts", 1, "round:0")]),
  complete(2, [
    finding("review-r2-f-1", "m.ts", 2, "round:1"),
    finding("review-r2-f-2", "m.ts", 2, "original", "P1", "unverified"),
  ]),
];
const unverified = computeSplitCandidate(unverifiedRounds, 1, []);
assert.equal(unverified.provenance_share, 1, "the unverified finding leaves the denominator, not just the numerator");
assert.equal(unverified.concentration, 1, "concentration still counts every gating finding, verified or not");
assert.equal(unverified.detected, true);

// Concentration with no round attribution at all is an under-reviewed change,
// not a loop feeding on its own fixes.
const originalRounds = [
  complete(1, [finding("review-r1-f-1", "spec.md", 1, "original")]),
  complete(2, [finding("review-r2-f-1", "spec.md", 2, "original")]),
];
const originals = computeSplitCandidate(originalRounds, 1, []);
assert.equal(originals.detected, false);
assert.equal(originals.reason, "no_round_provenance");

console.log("split-candidate boundary checks OK");
'

echo "== ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs never operates under a legacy .devflow.toml =="
if node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy ai/schemas/fixtures/exit/shape-refusal-legacy/policy.toml >"${scratch}/dfp-live-$$.out" 2>"${scratch}/dfp-live-$$.err"; then
    rm -f "${scratch}/dfp-live-$$.out" "${scratch}/dfp-live-$$.err"
    fail "resolve against the legacy .devflow.toml unexpectedly succeeded — it must refuse the legacy shape"
fi
grep -q "legacy" "${scratch}/dfp-live-$$.err" || {
    cat "${scratch}/dfp-live-$$.err" >&2
    rm -f "${scratch}/dfp-live-$$.out" "${scratch}/dfp-live-$$.err"
    fail "refusal message did not name the legacy shape"
}
rm -f "${scratch}/dfp-live-$$.out" "${scratch}/dfp-live-$$.err"
echo "OK: legacy .devflow.toml is refused as the operating policy"

echo "== --closure refuses a merge base with no reader (never falls back to the branch copy) =="
empty_closure="$(mktemp -d)"
mkdir -p "${empty_closure}/scripts"
if node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy .devflow.toml --closure "${empty_closure}" \
    >/dev/null 2>"${scratch}/dfp-closure-$$.err"; then
    rm -rf "${empty_closure}" "${scratch}/dfp-closure-$$.err"
    fail "--closure with no reader in the closure directory unexpectedly succeeded"
fi
grep -q "reader must land" "${scratch}/dfp-closure-$$.err" || {
    cat "${scratch}/dfp-closure-$$.err" >&2
    rm -rf "${empty_closure}" "${scratch}/dfp-closure-$$.err"
    fail "refusal message did not explain that the reader must land on the merge base first"
}
rm -rf "${empty_closure}" "${scratch}/dfp-closure-$$.err"
echo "OK: a merge base predating the reader itself is refused, not silently satisfied by the branch copy"

echo "== ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs usage errors =="
if node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve >/dev/null 2>"${scratch}/dfp-usage-$$.err"; then
    rm -f "${scratch}/dfp-usage-$$.err"
    fail "resolve with no --policy unexpectedly succeeded"
fi
grep -q -- "--policy" "${scratch}/dfp-usage-$$.err" || fail "usage error did not mention --policy"
rm -f "${scratch}/dfp-usage-$$.err"
echo "OK: resolve without --policy is a usage error"

if node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs detect >/dev/null 2>"${scratch}/dfp-detect-usage-$$.err"; then
    rm -f "${scratch}/dfp-detect-usage-$$.err"
    fail "detect with no --policy unexpectedly succeeded"
fi
grep -q -- "--policy" "${scratch}/dfp-detect-usage-$$.err" || fail "detect usage error did not mention --policy"
rm -f "${scratch}/dfp-detect-usage-$$.err"
echo "OK: detect without --policy is a usage error, not an uncaught exception"

if node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs detect --policy /nonexistent-devflow-policy.toml \
    >"${scratch}/dfp-detect-missing-$$.out" 2>"${scratch}/dfp-detect-missing-$$.err"; then
    rm -f "${scratch}/dfp-detect-missing-$$.out" "${scratch}/dfp-detect-missing-$$.err"
    fail "detect with a missing --policy file unexpectedly succeeded"
fi
grep -q "ENOENT\|could not read/parse" "${scratch}/dfp-detect-missing-$$.err" ||
    fail "detect on a missing --policy file did not report a clean read/parse error"
grep -q "at readFileSync\|at loadTomlFile" "${scratch}/dfp-detect-missing-$$.err" &&
    fail "detect on a missing --policy file leaked a raw Node stack trace instead of a clean error"
rm -f "${scratch}/dfp-detect-missing-$$.out" "${scratch}/dfp-detect-missing-$$.err"
echo "OK: detect on a missing --policy file fails closed, no uncaught stack trace"

if node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs detect --policy /nonexistent-devflow-policy.toml --json \
    >"${scratch}/dfp-detect-json-$$.out" 2>"${scratch}/dfp-detect-json-$$.err"; then
    rm -f "${scratch}/dfp-detect-json-$$.out" "${scratch}/dfp-detect-json-$$.err"
    fail "detect --json with a missing --policy file unexpectedly succeeded"
fi
node -e '
const fs = require("fs");
const body = fs.readFileSync(process.argv[1], "utf8").trim();
if (!body) { console.error("detect --json emitted no stdout body for a read/parse failure"); process.exit(1); }
const parsed = JSON.parse(body);
if (parsed.shape !== null || !parsed.error) { console.error("detect --json body did not report a structured error: " + body); process.exit(1); }
' "${scratch}/dfp-detect-json-$$.out" || fail "detect --json did not emit a structured error body on a read/parse failure"
rm -f "${scratch}/dfp-detect-json-$$.out" "${scratch}/dfp-detect-json-$$.err"
echo "OK: detect --json emits a structured error body (not empty stdout) on a read/parse failure"

echo "== ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs usage errors =="
if node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --stage nonsense --run /nonexistent --policy /nonexistent >/dev/null 2>"${scratch}/dfe-usage-$$.err"; then
    rm -f "${scratch}/dfe-usage-$$.err"
    fail "dev-flow-exit with an invalid --stage unexpectedly succeeded"
fi
grep -q -- "--stage" "${scratch}/dfe-usage-$$.err" || fail "usage error did not mention --stage"
rm -f "${scratch}/dfe-usage-$$.err"
echo "OK: an invalid --stage is a usage error"

echo "== ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs refuses a policy cross-validation would reject, even standalone (no --registry/--task-targets) =="
empty_run="$(mktemp -d)"
mkdir -p "${empty_run}/passes" "${empty_run}/adjudications"
printf '{"run_id":"run-crossval-check","initiated_by":"human","receipts":[]}' >"${empty_run}/run.json"
if node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${empty_run}" --stage review \
    --policy ai/schemas/fixtures/exit/breadth-insufficient-for-fallback-chain/policy.toml \
    --current-head deadbeef --json >/dev/null 2>"${scratch}/dfe-crossval-$$.err"; then
    rm -rf "${empty_run}" "${scratch}/dfe-crossval-$$.err"
    fail "dev-flow-exit against a cross-validation-failing policy unexpectedly succeeded"
fi
grep -q "has no finders configured" "${scratch}/dfe-crossval-$$.err" || {
    cat "${scratch}/dfe-crossval-$$.err" >&2
    rm -rf "${empty_run}" "${scratch}/dfe-crossval-$$.err"
    fail "refusal message did not explain the cross-validation failure"
}
rm -rf "${empty_run}" "${scratch}/dfe-crossval-$$.err"
echo "OK: dev-flow-exit refuses a policy that fails cross-validation before ever reading --run"

echo "== task devflow:policy -- detect reports v2 for a v2 policy =="
if ! task devflow:policy -- detect --policy ai/schemas/fixtures/exit/single-round-clean-converge/policy.toml \
    >"${scratch}/dfp-detect-v2-$$.out" 2>"${scratch}/dfp-detect-v2-$$.err"; then
    cat "${scratch}/dfp-detect-v2-$$.out" "${scratch}/dfp-detect-v2-$$.err" >&2
    rm -f "${scratch}/dfp-detect-v2-$$.out" "${scratch}/dfp-detect-v2-$$.err"
    fail "task devflow:policy -- detect on a v2 policy unexpectedly failed (exit 0 means v2)"
fi
grep -q "shape: v2" "${scratch}/dfp-detect-v2-$$.out" || {
    cat "${scratch}/dfp-detect-v2-$$.out" >&2
    rm -f "${scratch}/dfp-detect-v2-$$.out" "${scratch}/dfp-detect-v2-$$.err"
    fail "detect did not report shape: v2"
}
rm -f "${scratch}/dfp-detect-v2-$$.out" "${scratch}/dfp-detect-v2-$$.err"
echo "OK: task devflow:policy -- detect reports v2 through the Taskfile wrapper"

echo "== task devflow:policy -- detect reports v2 for this repo's own .devflow.toml =="
if ! task devflow:policy -- detect --policy .devflow.toml \
    >"${scratch}/dfp-detect-v2-$$.out" 2>"${scratch}/dfp-detect-v2-$$.err"; then
    cat "${scratch}/dfp-detect-v2-$$.out" "${scratch}/dfp-detect-v2-$$.err" >&2
    rm -f "${scratch}/dfp-detect-v2-$$.out" "${scratch}/dfp-detect-v2-$$.err"
    fail "task devflow:policy -- detect on this repo's own .devflow.toml unexpectedly failed (exit 0 means v2)"
fi
grep -q "shape: v2" "${scratch}/dfp-detect-v2-$$.out" || {
    cat "${scratch}/dfp-detect-v2-$$.out" >&2
    rm -f "${scratch}/dfp-detect-v2-$$.out" "${scratch}/dfp-detect-v2-$$.err"
    fail "detect did not report shape: v2 for this repo's own .devflow.toml"
}
rm -f "${scratch}/dfp-detect-v2-$$.out" "${scratch}/dfp-detect-v2-$$.err"
echo "OK: task devflow:policy -- detect reports v2 for this repo's own .devflow.toml"

echo "== task devflow:policy -- detect reports legacy for a legacy policy =="
if task devflow:policy -- detect --policy ai/schemas/fixtures/exit/shape-refusal-legacy/policy.toml \
    >"${scratch}/dfp-detect-legacy-$$.out" 2>"${scratch}/dfp-detect-legacy-$$.err"; then
    cat "${scratch}/dfp-detect-legacy-$$.out" "${scratch}/dfp-detect-legacy-$$.err" >&2
    rm -f "${scratch}/dfp-detect-legacy-$$.out" "${scratch}/dfp-detect-legacy-$$.err"
    fail "task devflow:policy -- detect on a legacy policy unexpectedly reported v2 (exit 0)"
fi
grep -q "shape: legacy" "${scratch}/dfp-detect-legacy-$$.out" || {
    cat "${scratch}/dfp-detect-legacy-$$.out" >&2
    rm -f "${scratch}/dfp-detect-legacy-$$.out" "${scratch}/dfp-detect-legacy-$$.err"
    fail "detect did not report shape: legacy for legacy policy"
}
rm -f "${scratch}/dfp-detect-legacy-$$.out" "${scratch}/dfp-detect-legacy-$$.err"
echo "OK: task devflow:policy -- detect reports legacy through the Taskfile wrapper"

echo "== task devflow:policy -- resolve works through the Taskfile wrapper, not just the bare script =="
if ! task devflow:policy -- resolve --policy ai/schemas/fixtures/exit/single-round-clean-converge/policy.toml \
    --registry ai/schemas/fixtures/exit/single-round-clean-converge/registry.json \
    --task-targets ai/schemas/fixtures/exit/single-round-clean-converge/task-targets.json --json \
    >"${scratch}/dfp-task-resolve-$$.out" 2>"${scratch}/dfp-task-resolve-$$.err"; then
    cat "${scratch}/dfp-task-resolve-$$.out" "${scratch}/dfp-task-resolve-$$.err" >&2
    rm -f "${scratch}/dfp-task-resolve-$$.out" "${scratch}/dfp-task-resolve-$$.err"
    fail "task devflow:policy -- resolve unexpectedly failed"
fi
grep -v -e '^::group::' -e '^::endgroup::' "${scratch}/dfp-task-resolve-$$.out" |
    node -e 'JSON.parse(require("node:fs").readFileSync(0, "utf8"))' ||
    {
        cat "${scratch}/dfp-task-resolve-$$.out" >&2
        rm -f "${scratch}/dfp-task-resolve-$$.out" "${scratch}/dfp-task-resolve-$$.err"
        fail "task devflow:policy -- resolve --json (its Taskfile ::group::/::endgroup:: wrapper stripped) did not produce valid JSON"
    }
rm -f "${scratch}/dfp-task-resolve-$$.out" "${scratch}/dfp-task-resolve-$$.err"
echo "OK: task devflow:policy -- resolve produces valid JSON through the Taskfile wrapper"
echo "   (Taskfile.yml's global output: group wraps every task's stdout in"
echo "   ::group::<task>/::endgroup:: markers — a caller parsing --json through"
echo "   'task ... --' must strip those two lines first, or call the bare script)"

echo "== task devflow:exit works through the Taskfile wrapper, not just the bare script =="
# ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs uses nonzero
# codes for terminal verdicts — this fixture converges, so a non-zero exit here is
# expected. Task itself does not propagate that exact code (observed 201
# regardless of the underlying script's real 20) — a caller wanting the
# precise verdict code, not just its JSON, should call the bare script/
# ai/skills/universal/dev-flow-support/assets/dev-flow-exit.sh directly, so this checks the JSON content instead of any
# particular shell exit status.
task devflow:exit -- --run ai/schemas/fixtures/exit/single-round-clean-converge/run --stage review \
    --policy ai/schemas/fixtures/exit/single-round-clean-converge/policy.toml \
    --current-head 0101010101010101010101010101010101010101 --json \
    >"${scratch}/dfe-task-$$.out" 2>"${scratch}/dfe-task-$$.err" || true
outcome="$(grep -v -e '^::group::' -e '^::endgroup::' "${scratch}/dfe-task-$$.out" | node -e '
  const body = require("node:fs").readFileSync(0, "utf8");
  // Task annotates the expected exit 20 after the verdict in GitHub Actions.
  const json = process.env.GITHUB_ACTIONS === "true"
    ? body.replace(/\n::error title=Task \x27devflow:exit\x27 failed::exit status 20\n?$/, "\n") : body;
  console.log(JSON.parse(json).outcome);
')" || {
    cat "${scratch}/dfe-task-$$.out" "${scratch}/dfe-task-$$.err" >&2
    rm -f "${scratch}/dfe-task-$$.out" "${scratch}/dfe-task-$$.err"
    fail "task devflow:exit --json (its Taskfile ::group::/::endgroup:: wrapper stripped) did not produce valid JSON"
}
[ "${outcome}" = "converged" ] || {
    cat "${scratch}/dfe-task-$$.out" >&2
    rm -f "${scratch}/dfe-task-$$.out" "${scratch}/dfe-task-$$.err"
    fail "task devflow:exit: expected outcome \"converged\" for this fixture, got \"${outcome}\""
}
rm -f "${scratch}/dfe-task-$$.out" "${scratch}/dfe-task-$$.err"
echo "OK: task devflow:exit produces the correct verdict JSON through the Taskfile wrapper"

echo "== the shell wrapper and trusted closure preserve capped statuses =="
exit_assets="${repo}/ai/skills/universal/dev-flow-support/assets"
exit_fixtures="ai/schemas/fixtures/exit"
# Reuse the empty disabled-stage run, with integration disabled in its policy.
integration_disabled_policy="${scratch}/integration-disabled.toml"
sed 's/^integration = 2$/integration = 0/' "${exit_fixtures}/disabled-stage-cap-zero/policy.toml" \
    >"${integration_disabled_policy}"
for case_spec in \
    'capped-clean:review:clean:25:advance' \
    'capped-findings-remain:review:findings_remain:22:escalate' \
    'disabled-stage-cap-zero:integration:disabled:25:advance' \
    'integration-cap-reached-with-p1-capped:integration:cap_reached_with_gating_findings:22:escalate'; do
    IFS=: read -r fixture_name stage expected_reason expected_status expected_action <<<"${case_spec}"
    fixture="${exit_fixtures}/${fixture_name}"
    policy="${fixture}/policy.toml"
    stage_args=()
    if [ "${stage}" = review ]; then
        stage_args=(--current-head 0202020202020202020202020202020202020202 --heads "${fixture}/heads.json")
    elif [ "${expected_reason}" = disabled ]; then
        policy="${integration_disabled_policy}"
    fi
    for mode in direct closure; do
        exit_args=()
        if [ "${mode}" = closure ]; then
            exit_args=(--closure "${exit_assets}")
        fi
        capped_status=0
        capped_out="$("${exit_assets}/dev-flow-exit.sh" "${exit_args[@]}" \
            --run "${fixture}/run" --stage "${stage}" --policy "${policy}" \
            "${stage_args[@]}" --json)" || capped_status=$?
        [ "${capped_status}" -eq "${expected_status}" ] ||
            fail "${mode} ${fixture_name} returned ${capped_status}: ${capped_out}"
        jq -e --arg reason "${expected_reason}" --arg action "${expected_action}" \
            '.outcome == "capped" and .reason == $reason and .action == $action' \
            <<<"${capped_out}" >/dev/null || fail "${mode} ${fixture_name} returned the wrong verdict"
    done
done

echo "== harmon-devkit#1001: --verification-only --json carries the additive rounds[] trajectory =="
# The local-record harvester (ai/skills/universal/retro/assets/dev-flow-stats.mjs) consumes this field
# instead of calling loadRunDir/validateReceipts/assembleLogicalRounds/
# applyVerification directly — this proves the field's shape end to end
# against a real run directory, not just that predicates/verdicts are
# unaffected (the 132 pre-existing conformance cases above already prove
# that, since none of them reference `rounds` and all still pass unmodified).
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run ai/schemas/fixtures/exit/single-round-clean-converge/run --stage review \
    --policy ai/schemas/fixtures/exit/single-round-clean-converge/policy.toml \
    --current-head 0101010101010101010101010101010101010101 --verification-only --json \
    >"${scratch}/dfe-rounds-$$.out" 2>"${scratch}/dfe-rounds-$$.err" || true
node -e '
  const body = require("node:fs").readFileSync(process.argv[1], "utf8");
  const verification = JSON.parse(body);
  const assert = require("node:assert/strict");
  assert.equal(verification.outcome, "converged");
  assert.equal(Array.isArray(verification.rounds), true, "rounds must be an array");
  assert.equal(verification.rounds.length, 1);
  const round = verification.rounds[0];
  assert.equal(round.round, 1);
  assert.equal(round.status, "complete");
  assert.equal(round.reviewed_head, "0101010101010101010101010101010101010101");
  assert.equal(round.has_adjudication, true);
  assert.equal(round.adjudication.stage, "review");
  assert.equal(round.adjudication.round, 1);
  assert.equal(Array.isArray(round.passes), true);
  assert.equal(round.passes.length, 1);
  assert.equal(round.passes[0].name, "review-r1-codex-cli");
  assert.equal(round.passes[0].envelope.payload.finder, "codex-cli");
  assert.deepEqual(round.blocked_passes, []);
  assert.deepEqual(round.findings, []);
  console.log("rounds[] trajectory shape OK");
' "${scratch}/dfe-rounds-$$.out" || {
    cat "${scratch}/dfe-rounds-$$.out" "${scratch}/dfe-rounds-$$.err" >&2
    rm -f "${scratch}/dfe-rounds-$$.out" "${scratch}/dfe-rounds-$$.err"
    fail "--verification-only --json did not carry the expected rounds[] trajectory shape"
}
rm -f "${scratch}/dfe-rounds-$$.out" "${scratch}/dfe-rounds-$$.err"

echo "== #825: a pass cannot hide an illegal edge from any exit reader =="
node --input-type=module - "${scratch}" <<'NODE'
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, readFileSync, writeFileSync } from "node:fs";

const dir = process.argv[2] + "/interleaved";
cpSync("ai/schemas/fixtures/exit/single-round-clean-converge", dir, { recursive: true });
const file = dir + "/run/run.json";
const run = JSON.parse(readFileSync(file, "utf8"));
run.receipts.push({ kind: "transition", stage: "verify" });
writeFileSync(file, JSON.stringify(run));
for (const stage of ["challenge", "review", "integration"]) {
  const result = spawnSync(process.execPath, [
    "ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs",
    "--run", dir + "/run", "--stage", stage, "--policy", dir + "/policy.toml", "--json",
  ], { encoding: "utf8" });
  assert.equal(result.status, 2, stage + ": " + result.stderr);
  const verdict = JSON.parse(result.stdout);
  assert.equal(verdict.outcome, "indeterminate");
  assert.match(verdict.reason, /illegal transition "review" -> "verify" \(seq 0, 2\)/);
}
NODE

record_challenge_reentry() {
    node -e '
      const fs = require("node:fs");
      const file = process.argv[1];
      const run = JSON.parse(fs.readFileSync(file, "utf8"));
      for (const stage of ["implement", "verify", "challenge"]) {
        run.receipts.push({ kind: "transition", stage });
      }
      fs.writeFileSync(file, JSON.stringify(run, null, 2) + "\n");
    ' "$1"
}

echo "== harmon-devkit#1001 review round 1: indeterminate results carry an additive machine-readable code =="
# --stage review requested while the trusted receipt sequence's active stage
# is still "challenge" (a nonzero-cap stage, not disabled) is the one call
# site that currently sets a value: "stage-not-active" — a caller (the
# local-record harvester) needs to recognize this EXPECTED condition without
# string-matching the free-text reason.
code_dir="$(mktemp -d)"
cp -r "ai/schemas/fixtures/exit/single-round-clean-converge/." "${code_dir}/"
record_challenge_reentry "${code_dir}/run/run.json"
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${code_dir}/run" --stage review \
    --policy "${code_dir}/policy.toml" --current-head 0101010101010101010101010101010101010101 --json \
    >"${scratch}/dfe-code-$$.out" 2>/dev/null || true
node -e '
  const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  const assert = require("node:assert/strict");
  assert.equal(body.outcome, "indeterminate");
  assert.equal(body.code, "stage-not-active");
  assert.match(body.reason, /active stage is still "challenge"/);
  console.log("indeterminate code field OK");
' "${scratch}/dfe-code-$$.out" || {
    cat "${scratch}/dfe-code-$$.out" >&2
    rm -rf "${code_dir}" "${scratch}/dfe-code-$$.out"
    fail "review-requested-while-challenge-active did not carry code:\"stage-not-active\""
}
rm -rf "${code_dir}" "${scratch}/dfe-code-$$.out"
echo "OK: --stage review while challenge is still active carries code:\"stage-not-active\""

echo "== harmon-devkit#1001 integration cycle 2: --verification-only reads review's retained round after a legitimate challenge re-entry =="
# Identical trajectory to the stage-not-active fixture just above (review r1
# already ran and was adjudicated clean, then challenge was re-entered — a
# remediation loop) but queried with --verification-only: this is a
# RETROSPECTIVE read of review's own already-retained round, never a request
# to authorize new review work, so it must return the real trajectory instead
# of the stage-not-active guard the final-verdict query above still gets for
# the identical receipts.
reentry_dir="$(mktemp -d)"
cp -r "ai/schemas/fixtures/exit/single-round-clean-converge/." "${reentry_dir}/"
record_challenge_reentry "${reentry_dir}/run/run.json"
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${reentry_dir}/run" --stage review \
    --policy "${reentry_dir}/policy.toml" --current-head 0101010101010101010101010101010101010101 \
    --verification-only --json \
    >"${scratch}/dfe-reentry-$$.out" 2>"${scratch}/dfe-reentry-$$.err" || true
node -e '
  const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  const assert = require("node:assert/strict");
  assert.notEqual(body.outcome, "indeterminate");
  assert.equal(body.outcome, "converged");
  assert.equal(Array.isArray(body.rounds), true, "rounds must be an array");
  assert.equal(body.rounds.length, 1);
  assert.equal(body.rounds[0].round, 1);
  assert.equal(body.rounds[0].passes[0].name, "review-r1-codex-cli");
  console.log("verification-only review re-entry OK");
' "${scratch}/dfe-reentry-$$.out" || {
    cat "${scratch}/dfe-reentry-$$.out" "${scratch}/dfe-reentry-$$.err" >&2
    rm -rf "${reentry_dir}" "${scratch}/dfe-reentry-$$.out" "${scratch}/dfe-reentry-$$.err"
    fail "--verification-only did not return review's retained round 1 after a challenge re-entry"
}
rm -rf "${reentry_dir}" "${scratch}/dfe-reentry-$$.out" "${scratch}/dfe-reentry-$$.err"
echo "OK: --verification-only --stage review returns the real trajectory after a challenge re-entry"

echo "== harmon-devkit#1001 integration cycle 2: rounds[] belongs only to the verification-only projection, never the final verdict =="
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run ai/schemas/fixtures/exit/single-round-clean-converge/run --stage review \
    --policy ai/schemas/fixtures/exit/single-round-clean-converge/policy.toml \
    --current-head 0101010101010101010101010101010101010101 --json \
    >"${scratch}/dfe-final-norounds-$$.out" 2>"${scratch}/dfe-final-norounds-$$.err" || true
node -e '
  const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  const assert = require("node:assert/strict");
  assert.equal(body.outcome, "converged");
  assert.equal("rounds" in body, false, "the final verdict must not carry the raw-envelope rounds[] trajectory");
  console.log("final verdict carries no rounds[] OK");
' "${scratch}/dfe-final-norounds-$$.out" || {
    cat "${scratch}/dfe-final-norounds-$$.out" "${scratch}/dfe-final-norounds-$$.err" >&2
    rm -f "${scratch}/dfe-final-norounds-$$.out" "${scratch}/dfe-final-norounds-$$.err"
    fail "final verdict unexpectedly carried a rounds[] key"
}
rm -f "${scratch}/dfe-final-norounds-$$.out" "${scratch}/dfe-final-norounds-$$.err"
echo "OK: the final (non-verification-only) verdict carries no rounds[] key — only --verification-only does"

echo "== harmon-devkit#1001 integration cycle 3: a rejected adjudication's diagnostic carries subject:\"adjudication\" =="
# A schema-valid-by-itself adjudication whose reviewed_head disagrees with its
# own (valid) pass's payload.reviewed_head is rejected by
# validateAdjudicationSchema — the engine still returns a successful
# verification-only projection around it (pre_adjudication, awaiting a fresh
# adjudication), but its diagnostics[] must let a caller tell this apart from
# an ordinary rejected PASS, so a caller that must fail closed on corrupt
# retained evidence can do so without pattern-matching free-text `reason`.
adj_dir="$(mktemp -d)"
cp -r "ai/schemas/fixtures/exit/single-round-clean-converge/." "${adj_dir}/"
node -e '
  const fs = require("node:fs");
  const file = process.argv[1];
  const doc = JSON.parse(fs.readFileSync(file, "utf8"));
  doc.reviewed_head = "9".repeat(40);
  fs.writeFileSync(file, JSON.stringify(doc, null, 2) + "\n");
' "${adj_dir}/run/adjudications/review-r1.json"
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${adj_dir}/run" --stage review \
    --policy "${adj_dir}/policy.toml" --current-head 0101010101010101010101010101010101010101 \
    --verification-only --json \
    >"${scratch}/dfe-adj-reject-$$.out" 2>"${scratch}/dfe-adj-reject-$$.err" || true
node -e '
  const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  const assert = require("node:assert/strict");
  assert.notEqual(body.outcome, "indeterminate");
  const rejected = (body.diagnostics || []).filter((d) => d.level === "reject" && d.pass === "review-r1");
  assert.equal(rejected.length, 1, `expected exactly one rejection diagnostic for review-r1, got: ${JSON.stringify(body.diagnostics)}`);
  assert.equal(rejected[0].subject, "adjudication");
  assert.match(rejected[0].reason, /adjudication schema validation failed/);
  console.log("rejected-adjudication subject discriminator OK");
' "${scratch}/dfe-adj-reject-$$.out" || {
    cat "${scratch}/dfe-adj-reject-$$.out" "${scratch}/dfe-adj-reject-$$.err" >&2
    rm -rf "${adj_dir}" "${scratch}/dfe-adj-reject-$$.out" "${scratch}/dfe-adj-reject-$$.err"
    fail "a rejected adjudication's diagnostic did not carry subject:\"adjudication\""
}
rm -rf "${adj_dir}" "${scratch}/dfe-adj-reject-$$.out" "${scratch}/dfe-adj-reject-$$.err"
echo "OK: a rejected adjudication's diagnostic carries subject:\"adjudication\""

echo "== harmon-devkit#1001 integration cycle 4 (P1): a retrospective review read never authorizes adjudication =="
# The cycle-2 re-entry fixture (review r1 ran, challenge was re-entered) with
# the review adjudication REMOVED: the retained review round is complete and
# unadjudicated, so the ordinary verification-only projection would return
# action:"adjudicate" — the sole authorization /review needs to write one.
# A query issued only because challenge happens to be active must never grant
# that, whatever the rounds contain.
retro_dir="$(mktemp -d)"
cp -r "ai/schemas/fixtures/exit/single-round-clean-converge/." "${retro_dir}/"
rm -f "${retro_dir}/run/adjudications/review-r1.json"
record_challenge_reentry "${retro_dir}/run/run.json"
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${retro_dir}/run" --stage review \
    --policy "${retro_dir}/policy.toml" --current-head 0101010101010101010101010101010101010101 \
    --verification-only --json \
    >"${scratch}/dfe-retro-review-$$.out" 2>"${scratch}/dfe-retro-review-$$.err" || true
node -e '
  const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  const assert = require("node:assert/strict");
  assert.notEqual(body.action, "adjudicate");
  assert.equal(body.action, "report-only");
  assert.equal(body.retrospective, true);
  assert.equal(Array.isArray(body.rounds), true);
  assert.equal(body.rounds.length, 1);
  assert.equal(body.rounds[0].has_adjudication, false);
  console.log("retrospective review report-only OK");
' "${scratch}/dfe-retro-review-$$.out" || {
    cat "${scratch}/dfe-retro-review-$$.out" "${scratch}/dfe-retro-review-$$.err" >&2
    rm -rf "${retro_dir}" "${scratch}/dfe-retro-review-$$.out" "${scratch}/dfe-retro-review-$$.err"
    fail "a retrospective review read returned an authorizing action instead of report-only"
}
# Same run, queried for challenge: unchanged — the retrospective carve-out is
# scoped to --stage review only, so challenge's own verification-only read
# keeps its ordinary action (0 challenge rounds here: dispatch).
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${retro_dir}/run" --stage challenge \
    --policy "${retro_dir}/policy.toml" --current-head 0101010101010101010101010101010101010101 \
    --verification-only --json \
    >"${scratch}/dfe-retro-challenge-$$.out" 2>"${scratch}/dfe-retro-challenge-$$.err" || true
node -e '
  const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  const assert = require("node:assert/strict");
  assert.equal(body.retrospective, undefined);
  assert.equal(body.action, "dispatch");
  console.log("challenge query unchanged OK");
' "${scratch}/dfe-retro-challenge-$$.out" || {
    cat "${scratch}/dfe-retro-challenge-$$.out" "${scratch}/dfe-retro-challenge-$$.err" >&2
    rm -rf "${retro_dir}" "${scratch}/dfe-retro-review-$$.out" "${scratch}/dfe-retro-review-$$.err" "${scratch}/dfe-retro-challenge-$$.out" "${scratch}/dfe-retro-challenge-$$.err"
    fail "the same run's challenge query was unexpectedly affected by the review retrospective carve-out"
}
rm -rf "${retro_dir}" "${scratch}/dfe-retro-review-$$.out" "${scratch}/dfe-retro-review-$$.err" "${scratch}/dfe-retro-challenge-$$.out" "${scratch}/dfe-retro-challenge-$$.err"
echo "OK: a retrospective review read is report-only; the same run's challenge query is unaffected"

echo "== harmon-devkit#1001 integration cycle 5: --verification-only --json carries the additive resolved_rounds policy =="
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run ai/schemas/fixtures/exit/single-round-clean-converge/run --stage review \
    --policy ai/schemas/fixtures/exit/single-round-clean-converge/policy.toml \
    --current-head 0101010101010101010101010101010101010101 --verification-only --json \
    >"${scratch}/dfe-resolved-rounds-$$.out" 2>"${scratch}/dfe-resolved-rounds-$$.err" || true
node -e '
  const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  const assert = require("node:assert/strict");
  assert.deepEqual(body.resolved_rounds, { challenge: 3, review: 3, integration: 2, remediation: 2, min_rounds: 1 });
  console.log("resolved_rounds OK");
' "${scratch}/dfe-resolved-rounds-$$.out" || {
    cat "${scratch}/dfe-resolved-rounds-$$.out" "${scratch}/dfe-resolved-rounds-$$.err" >&2
    rm -f "${scratch}/dfe-resolved-rounds-$$.out" "${scratch}/dfe-resolved-rounds-$$.err"
    fail "--verification-only --json did not carry the expected resolved_rounds policy"
}
rm -f "${scratch}/dfe-resolved-rounds-$$.out" "${scratch}/dfe-resolved-rounds-$$.err"
echo "OK: --verification-only --json carries the additive resolved_rounds policy"

# `|| true` on every ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs invocation below: its exit code IS
# its verdict (0 continue, 2 indeterminate, 20 converged, 21 diverging,
# 22 capped escalation, 25 capped advance), so under this file's `set -e` a converged control run would
# abort the suite. Each assertion reads the JSON body instead, exactly as
# the corpus runner and the Taskfile-wrapper cases above do.
#
# harmon-devkit#685 — the two run-span chronology bounds and the second
# stage-skip edge, which the fixture corpus does not reach: a fixture
# exercises exactly one pass timestamp and one --stage, while these are
# variations on the SAME run directory. The stage-entry bound and the
# verify -> review edge are fixtures
# (pass-produced-before-stage-entry-rejected,
# stage-skip-to-review-under-nonzero-challenge-cap-rejected); these are
# their siblings.
echo "== #685: produced_at outside the run's own span rejects the pass; inside it does not =="
span_fixture="ai/schemas/fixtures/exit/pass-produced-within-run-span-accepted"
span_dir="$(mktemp -d)"
cp -r "${span_fixture}/." "${span_dir}/"
span_head=0101010101010101010101010101010101010101

# The unmodified copy is the control: it must still converge, so a failure
# below is the timestamp under test and never the copy itself.
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${span_dir}/run" --stage review \
    --policy "${span_dir}/policy.toml" --current-head "${span_head}" --json \
    >"${scratch}/dfe-span-control-$$.out" 2>/dev/null || true
[ "$(node -e 'console.log(JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")).outcome)' "${scratch}/dfe-span-control-$$.out")" = converged ] || {
    cat "${scratch}/dfe-span-control-$$.out" >&2
    rm -rf "${span_dir}" "${scratch}/dfe-span-control-$$.out"
    fail "the unmodified run-span fixture no longer converges — the control for the two bounds below is broken"
}
rm -f "${scratch}/dfe-span-control-$$.out"

# $1 = produced_at to plant, $2 = the phrase the diagnostic must carry.
assert_span_rejection() {
    node -e '
      const fs = require("node:fs");
      const file = process.argv[1];
      const pass = JSON.parse(fs.readFileSync(file, "utf8"));
      pass.produced_at = process.argv[2];
      fs.writeFileSync(file, JSON.stringify(pass, null, 2) + "\n");
    ' "${span_dir}/run/passes/review-r1-codex-cli.json" "$1"
    node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${span_dir}/run" --stage review \
        --policy "${span_dir}/policy.toml" --current-head "${span_head}" --json \
        >"${scratch}/dfe-span-$$.out" 2>/dev/null || true
    node -e '
      const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
      const phrase = process.argv[2];
      const hit = (body.diagnostics || []).some((d) => d.reason && d.reason.includes(phrase));
      if (!hit) {
        console.error(`no diagnostic contains "${phrase}": ${JSON.stringify(body.diagnostics)}`);
        process.exit(1);
      }
      if (body.outcome === "converged") {
        console.error("the pass was rejected but the stage still converged on it");
        process.exit(1);
      }
    ' "${scratch}/dfe-span-$$.out" "$2" || {
        cat "${scratch}/dfe-span-$$.out" >&2
        rm -rf "${span_dir}" "${scratch}/dfe-span-$$.out"
        fail "#685: produced_at $1 was not rejected as $2"
    }
    rm -f "${scratch}/dfe-span-$$.out"
}

assert_span_rejection "2026-08-29T08:00:00Z" "is before the run's own started_at"
assert_span_rejection "2026-08-29T19:00:00Z" "is after the run's promotion.promoted_at"
rm -rf "${span_dir}"
echo "OK: a pass produced before the run started, or after it was promoted, contributes nothing"

echo "== #685: a bound that is PRESENT but malformed refuses the trajectory, never silently disabling itself =="
# Challenge round 1, confirmed: the first version of this check treated any
# non-string as absent, so `started_at: 12345` in a run directory that is not
# schema-validated on this path quietly turned the bound off. Absent stays
# absent (the fixture above proves that); present-and-wrong is terminal.
bound_dir="$(mktemp -d)"
# $1 = a jq program mutating run.json, $2 = the phrase the refusal must carry.
assert_bound_refusal() {
    rm -rf "${bound_dir:?}/"*
    cp -r "${span_fixture}/." "${bound_dir}/"
    jq "$1" "${bound_dir}/run/run.json" >"${bound_dir}/run/run.json.tmp"
    mv "${bound_dir}/run/run.json.tmp" "${bound_dir}/run/run.json"
    node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${bound_dir}/run" --stage review \
        --policy "${bound_dir}/policy.toml" --current-head "${span_head}" --json \
        >"${scratch}/dfe-bound-$$.out" 2>/dev/null || true
    node -e '
      const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
      if (body.outcome !== "indeterminate") { console.error(`expected indeterminate, got ${body.outcome}`); process.exit(1); }
      if (!body.reason.includes(process.argv[2])) { console.error(`reason did not name the malformed bound: ${body.reason}`); process.exit(1); }
    ' "${scratch}/dfe-bound-$$.out" "$2" || {
        cat "${scratch}/dfe-bound-$$.out" >&2
        rm -rf "${bound_dir}" "${scratch}/dfe-bound-$$.out"
        fail "#685: a malformed bound ($1) did not refuse the trajectory"
    }
    rm -f "${scratch}/dfe-bound-$$.out"
}

assert_bound_refusal '.started_at = 12345' "started_at is present but not a string"
assert_bound_refusal '.promotion = "nope"' "promotion is present but not an object"
assert_bound_refusal '.promotion = {}' "promotion has no promoted_at"
assert_bound_refusal '.receipts[0].entered_at = 7' "entered_at is present but not a string"
# A null promotion is the schema's own "not promoted yet", not malformed.
rm -rf "${bound_dir:?}/"*
cp -r "${span_fixture}/." "${bound_dir}/"
jq '.promotion = null' "${bound_dir}/run/run.json" >"${bound_dir}/run/run.json.tmp"
mv "${bound_dir}/run/run.json.tmp" "${bound_dir}/run/run.json"
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${bound_dir}/run" --stage review \
    --policy "${bound_dir}/policy.toml" --current-head "${span_head}" --json \
    >"${scratch}/dfe-bound-null-$$.out" 2>/dev/null || true
[ "$(node -e 'console.log(JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")).outcome)' "${scratch}/dfe-bound-null-$$.out")" = converged ] || {
    cat "${scratch}/dfe-bound-null-$$.out" >&2
    rm -rf "${bound_dir}" "${scratch}/dfe-bound-null-$$.out"
    fail "#685: a null promotion is the not-promoted-yet case and must not refuse the trajectory"
}
rm -rf "${bound_dir}" "${scratch}/dfe-bound-null-$$.out"
echo "OK: a present-but-malformed bound is terminal; a null promotion is not"

echo "== #685: a present-but-non-array receipts/slot_failures is a structured indeterminate, never a stack trace =="
# Review round 1 (P2), confirmed and reproduced: `receipts` is read before
# validateReceipts applies its own Array.isArray guard, so a non-array value
# threw a raw TypeError — exit 1, EMPTY stdout under --json — exactly where
# the machine contract promises a structured body on every exit.
array_dir="$(mktemp -d)"
# $1 = jq program poisoning run.json, $2 = the phrase the refusal must carry.
assert_array_refusal() {
    rm -rf "${array_dir:?}/"*
    cp -r "${span_fixture}/." "${array_dir}/"
    jq "$1" "${array_dir}/run/run.json" >"${array_dir}/run/run.json.tmp"
    mv "${array_dir}/run/run.json.tmp" "${array_dir}/run/run.json"
    node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${array_dir}/run" --stage review \
        --policy "${array_dir}/policy.toml" --current-head "${span_head}" --json \
        >"${scratch}/dfe-array-$$.out" 2>/dev/null || true
    node -e '
      const fs = require("node:fs");
      const raw = fs.readFileSync(process.argv[1], "utf8");
      if (raw.trim() === "") { console.error("--json produced NO stdout body at all"); process.exit(1); }
      const body = JSON.parse(raw);
      if (body.outcome !== "indeterminate") { console.error(`expected indeterminate, got ${body.outcome}`); process.exit(1); }
      if (!body.reason.includes(process.argv[2])) { console.error(`reason did not name the malformed field: ${body.reason}`); process.exit(1); }
    ' "${scratch}/dfe-array-$$.out" "$2" || {
        cat "${scratch}/dfe-array-$$.out" >&2
        rm -rf "${array_dir}" "${scratch}/dfe-array-$$.out"
        fail "#685: a non-array collection ($1) did not produce a structured indeterminate"
    }
    rm -f "${scratch}/dfe-array-$$.out"
}

assert_array_refusal '.receipts = {"kind":"transition"}' "receipts is present but not an array"
assert_array_refusal '.slot_failures = "none"' "slot_failures is present but not an array"
rm -rf "${array_dir}"
echo "OK: a malformed receipts/slot_failures collection exits with a verdict body, not a stack trace"

echo "== #685: a pass file holding JSON null is a structured indeterminate, not a stack trace =="
# Integrate cycle 3 on PR #800 (P2), confirmed: the cross-stage cap-0 scan
# dereferences every pass's envelope before receipt validation runs, so a
# pass file containing valid JSON `null` threw a raw TypeError — exit 1,
# EMPTY stdout under --json — where the machine contract promises a body.
null_pass_dir="$(mktemp -d)"
cp -r "${span_fixture}/." "${null_pass_dir}/"
printf 'null\n' >"${null_pass_dir}/run/passes/review-r1-codex-cli.json"
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${null_pass_dir}/run" --stage review \
    --policy "${null_pass_dir}/policy.toml" --current-head "${span_head}" --json \
    >"${scratch}/dfe-nullpass-$$.out" 2>/dev/null || true
node -e '
  const fs = require("node:fs");
  const raw = fs.readFileSync(process.argv[1], "utf8");
  if (raw.trim() === "") { console.error("--json produced NO stdout body at all"); process.exit(1); }
  const body = JSON.parse(raw);
  if (body.outcome !== "indeterminate") { console.error(`expected indeterminate, got ${body.outcome}`); process.exit(1); }
  if (!body.reason.includes("does not contain a JSON object")) { console.error(`reason did not name the malformed pass: ${body.reason}`); process.exit(1); }
' "${scratch}/dfe-nullpass-$$.out" || {
    cat "${scratch}/dfe-nullpass-$$.out" >&2
    rm -rf "${null_pass_dir}" "${scratch}/dfe-nullpass-$$.out"
    fail "#685: a JSON-null pass file did not produce a structured indeterminate"
}
rm -rf "${null_pass_dir}" "${scratch}/dfe-nullpass-$$.out"
echo "OK: a malformed pass envelope exits with a verdict body, not a stack trace"

echo "== #685: a recorded verify -> security edge needs a cap-0 review policy, exactly like verify -> review =="
skip_fixture="ai/schemas/fixtures/exit/stage-skip-to-review-under-nonzero-challenge-cap-rejected"
skip_dir="$(mktemp -d)"
cp -r "${skip_fixture}/." "${skip_dir}/"
# Disable challenge in this copy so the assertion isolates the REVIEW half:
# a verify -> security edge bypasses both confidence stages (integrate cycle 4
# on PR #800), and with challenge still capped the refusal would name
# challenge first — correct, but not what this case is about.
node -e '
  const fs = require("node:fs");
  const file = process.argv[1];
  fs.writeFileSync(file, fs.readFileSync(file, "utf8")
    .replace(/^challenge = 3$/m, "challenge = 0")
    .replace(/\[stage\.challenge\]\nfinders = \["codex-cli"\]\nfinder_fallbacks = \["gemini-cli"\]/,
             "[stage.challenge]\nfinders = []\nfinder_fallbacks = []"));
' "${skip_dir}/policy.toml"
node -e '
  const fs = require("node:fs");
  const file = process.argv[1];
  const run = JSON.parse(fs.readFileSync(file, "utf8"));
  // Record verify -> security instead of verify -> review, and drop the
  // review pass with it: the point is the recorded EDGE, not the round.
  run.receipts = [
    { kind: "transition", stage: "verify" },
    { kind: "transition", stage: "security" },
  ];
  delete run.slot_failures;
  fs.writeFileSync(file, JSON.stringify(run, null, 2) + "\n");
' "${skip_dir}/run/run.json"
rm -f "${skip_dir}"/run/passes/*.json "${skip_dir}"/run/adjudications/*.json
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${skip_dir}/run" --stage review \
    --policy "${skip_dir}/policy.toml" --current-head 0101010101010101010101010101010101010101 --json \
    >"${scratch}/dfe-skip-sec-$$.out" 2>/dev/null || true
node -e '
  const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  if (body.outcome !== "indeterminate") { console.error(`expected indeterminate, got ${body.outcome}`); process.exit(1); }
  if (!body.reason.includes(process.argv[2])) {
    console.error(`reason did not name the skipped review stage and its cap: ${body.reason}`);
    process.exit(1);
  }
' "${scratch}/dfe-skip-sec-$$.out" 'with no earlier transition into "review", but the resolved review cap is 3' || {
    cat "${scratch}/dfe-skip-sec-$$.out" >&2
    rm -rf "${skip_dir}" "${scratch}/dfe-skip-sec-$$.out"
    fail "#685: a recorded verify -> security edge under a nonzero review cap was not refused"
}
rm -rf "${skip_dir}" "${scratch}/dfe-skip-sec-$$.out"
echo "OK: verify -> security is refused under a nonzero review cap"

echo "== #810: persisted finder_selection + conflicting --add-finder flag is a blocker =="
disagree_fixture="ai/schemas/fixtures/exit/finder-selection-persisted-readback"
disagree_dir="$(mktemp -d)"
cp -r "${disagree_fixture}/." "${disagree_dir}/"
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${disagree_dir}/run" --stage review \
    --policy "${disagree_dir}/policy.toml" --current-head 0101010101010101010101010101010101010101 \
    --heads "${disagree_dir}/heads.json" --registry "${disagree_dir}/registry.json" --add-finder review:copilot-cli --json \
    >"${scratch}/dfe-disagree-$$.out" 2>"${scratch}/dfe-disagree-$$.err" &&
    {
        rm -rf "${disagree_dir}"
        fail "#810: persisted finder_selection + conflicting --add-finder should exit non-zero"
    }
grep -q "disagrees with the flags" "${scratch}/dfe-disagree-$$.err" || {
    cat "${scratch}/dfe-disagree-$$.err" >&2
    rm -rf "${disagree_dir}"
    fail "#810: disagreement error message not found on stderr"
}
rm -rf "${disagree_dir}"
echo "OK: persisted finder_selection + conflicting --add-finder is blocked"

echo "== harmon-devkit#1240: the issue's verify command counts both clean rounds across a fix-moved head =="
# The corpus runner checks every outcome's documented exit code, and the
# --verification-only projection always exits 0, so the issue's own verify
# command is asserted here against the corpus fixture rather than there. No
# --heads and no --repo-root: the run directory's heads.json is the evidence.
moved_fixture="ai/schemas/fixtures/exit/fix-moved-head-p2-then-clean-converges"
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${moved_fixture}/run" --stage challenge \
    --policy "${moved_fixture}/policy.toml" --current-head 0202020202020202020202020202020202020202 \
    --verification-only --json >"${scratch}/dfe-moved.out" 2>"${scratch}/dfe-moved.err" ||
    {
        cat "${scratch}/dfe-moved.out" "${scratch}/dfe-moved.err" >&2
        fail "#1240: --verification-only on the fix-moved-head fixture exited non-zero"
    }
node -e '
  const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  const assert = require("node:assert/strict");
  assert.equal(body.outcome, "converged");
  assert.equal(body.rounds_counted, 2);
  assert.equal(body.retained_rounds, undefined, "no round may be dropped from retention");
' "${scratch}/dfe-moved.out" || {
    cat "${scratch}/dfe-moved.out" >&2
    fail "#1240: --verification-only did not report converged with rounds_counted 2"
}
echo "OK: --verification-only without ancestry flags reads <run>/heads.json and counts both rounds"

echo "== harmon-devkit#1240: a head-map walk that runs off the map falls through to --repo-root =="
# A fixture cannot carry real commits, so the --repo-root half of the sparse
# map case is built here: a two-commit repository (plumbing only — no hook
# runs, none is bypassed) whose SHAs replace the fixture's synthetic heads.
# The map records round 2's head with a parent it holds no entry for, so the
# walk proves nothing and git must decide. Without --repo-root the same run
# stays `continue` (sparse-head-map-without-repo-root-not-retained).
sparse_dir="$(mktemp -d)"
cp -r "ai/schemas/fixtures/exit/sparse-head-map-without-repo-root-not-retained/." "${sparse_dir}/"
# sha1 pinned: a global init.defaultObjectFormat=sha256 would otherwise yield
# 64-char ids the engine rejects as --current-head.
git init -q --object-format=sha1 "${sparse_dir}/repo"
sparse_tree="$(git -C "${sparse_dir}/repo" mktree </dev/null)"
sparse_c1="$(git -C "${sparse_dir}/repo" -c user.email=t@example.invalid -c user.name=t commit-tree -m r1 "${sparse_tree}")"
sparse_c2="$(git -C "${sparse_dir}/repo" -c user.email=t@example.invalid -c user.name=t commit-tree -m r2 -p "${sparse_c1}" "${sparse_tree}")"
# `sed -i.bak` then remove the backup: the one in-place form GNU and BSD sed
# both accept (bare `-i` takes BSD's next argument as the backup suffix).
find "${sparse_dir}/run" -name '*.json' | while IFS= read -r sparse_file; do
    sed -i.bak \
        -e "s/0101010101010101010101010101010101010101/${sparse_c1}/g" \
        -e "s/0202020202020202020202020202020202020202/${sparse_c2}/g" "${sparse_file}" &&
        rm -f "${sparse_file}.bak"
done
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "${sparse_dir}/run" --stage challenge \
    --policy "${sparse_dir}/policy.toml" --current-head "${sparse_c2}" --repo-root "${sparse_dir}/repo" --json \
    >"${scratch}/dfe-sparse.out" 2>"${scratch}/dfe-sparse.err" && sparse_status=0 || sparse_status=$?
node -e '
  const body = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  const assert = require("node:assert/strict");
  assert.equal(body.outcome, "converged");
  assert.equal(body.reason, "predicates_satisfied");
  assert.equal(body.rounds_counted, 2);
' "${scratch}/dfe-sparse.out" && [ "${sparse_status}" -eq 20 ] || {
    cat "${scratch}/dfe-sparse.out" "${scratch}/dfe-sparse.err" >&2
    rm -rf "${sparse_dir}"
    fail "#1240: an off-map head-map walk did not fall through to --repo-root (exit ${sparse_status})"
}
rm -rf "${sparse_dir}"
echo "OK: an off-map head-map walk is decided by --repo-root"

echo "== harmon-devkit#1272: the tell guard ties a push remedy to the entry's disposition =="
# The validator already refuses `fix` with remedy `delete`, so a corpus run
# never reaches the engine's own guard; drive computeIntegrationExit directly
# with the rounds it is handed after validation (#1272 challenge round 1).
node --input-type=module -e '
import { computeIntegrationExit, ExitIndeterminate } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
import assert from "node:assert/strict";
const head = (n) => String(n).repeat(40);
const round = (n, h, cycle, entries) => ({
  round: n,
  pass: { envelope: { head: head(h), payload: { settled_at: `2026-10-08T00:${String(n * 10).padStart(2, "0")}:00Z`, findings: entries.map((e) => ({ id: e.finding_id })), codex_cycle: { head: head(h), cycle, exit_code: entries.length ? 10 : 0 } } } },
  adjudication: { doc: { adjudications: entries } },
});
const entry = (n, priority, disposition, checkpoint) => ({ finding_id: `integration-r${n}-codex-cloud-1`, adjudicated_priority: priority, disposition, ...(checkpoint ? { checkpoint } : {}) });
const trajectory = (disposition) => [
  round(1, 1, 1, [entry(1, "P1", "fix")]),
  round(2, 2, 2, [entry(2, "P2", disposition, { attacks_remediation: true, remedy: "delete" })]),
  round(3, 3, 3, []),
];
// The pushes are the explicit run-record entries (harmon-devkit#1386).
const at = (m) => Date.parse(`2026-10-08T00:${m}:00Z`);
const pushes = { pushes: [{ index: 2, head: head(2), findings: [entry(1).finding_id], at: at(15) }, { index: 4, head: head(3), findings: [entry(2).finding_id], at: at(25) }], unrecorded: 0 };
await assert.rejects(() => computeIntegrationExit(trajectory("fix"), 4, pushes), (err) => err instanceof ExitIndeterminate && err.code === "tell-remediation-unrecorded");
assert.equal((await computeIntegrationExit(trajectory("delete"), 4, pushes)).outcome, "converged");
// The same head move with no push recorded is a catch-up, never judged as a fix push.
assert.equal((await computeIntegrationExit(trajectory("fix"), 4, { pushes: pushes.pushes.slice(0, 1), unrecorded: 0 })).outcome, "converged");
console.log("tell-guard disposition check OK");
'

echo "== harmon-devkit#1406: a CI-failed exempt cycle neither hides a push nor spends the cap =="
# A cycle whose head CI failed spends integration_exempt, so the charged count
# can stand still across cycles (1, 1, 2 or 1, 1, 1). The push that follows it
# is still the run record's remediation entry (#1401), never inferred from
# the charged count, and `capped` reads only charged spend.
node --input-type=module -e '
import { computeIntegrationExit, ExitIndeterminate } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
import assert from "node:assert/strict";
const head = (n) => String(n).repeat(40);
const round = (n, h, cycle, charged, entries) => ({
  round: n,
  pass: { envelope: { head: head(h), payload: { settled_at: `2026-10-08T00:${String(n * 10).padStart(2, "0")}:00Z`, findings: entries.map((e) => ({ id: e.finding_id })), codex_cycle: { head: head(h), cycle, charged, exempt: cycle - charged, exit_code: entries.length ? 10 : 0 } } } },
  adjudication: { doc: { adjudications: entries } },
});
const entry = (n, priority, disposition, checkpoint) => ({ finding_id: `integration-r${n}-codex-cloud-1`, adjudicated_priority: priority, disposition, ...(checkpoint ? { checkpoint } : {}) });
const at = (m) => Date.parse(`2026-10-08T00:${m}:00Z`);
const pushes = { pushes: [{ index: 2, head: head(2), findings: [entry(1).finding_id], at: at(15) }, { index: 4, head: head(3), findings: [entry(2).finding_id], at: at(25) }], unrecorded: 0 };
// Cycle 2 is the CI-failed exempt tell cycle; the hardening push after it is refused
// whether cycle 3 charges (1, 1, 2) or is exempt too (1, 1, 1).
for (const lastCharged of [2, 1]) {
  const trajectory = (disposition) => [
    round(1, 1, 1, 1, [entry(1, "P1", "fix")]),
    round(2, 2, 2, 1, [entry(2, "P2", disposition, { attacks_remediation: true, remedy: "delete" })]),
    round(3, 3, 3, lastCharged, []),
  ];
  await assert.rejects(() => computeIntegrationExit(trajectory("fix"), 4, pushes), (err) => err instanceof ExitIndeterminate && err.code === "tell-remediation-unrecorded");
  assert.equal((await computeIntegrationExit(trajectory("delete"), 4, pushes)).outcome, "converged");
}
// Gating findings on an exempt cycle: one charged cycle of a cap of 2 is not capped,
// although two cycles ran; charging the same cycle reaches the cap.
const gating = (charged) => [round(1, 1, 1, 1, [entry(1, "P1", "fix")]), round(2, 2, 2, charged, [entry(2, "P1", "fix", { attacks_remediation: false, remedy: "fix" })])];
const onePush = { pushes: pushes.pushes.slice(0, 1), unrecorded: 0 };
assert.equal((await computeIntegrationExit(gating(1), 2, onePush)).outcome, "continue");
assert.equal((await computeIntegrationExit(gating(2), 2, onePush)).outcome, "capped");
// harmon-devkit#1446: a later integration pass repeating the same cycle ordinal
// updates the cycle charged/exempt counts — rising to the cap escalates, while
// an unchanged count keeps the continue outcome.
const repeated = (recharged) => [...gating(1), round(3, 2, 2, recharged, [])];
const unchanged = await computeIntegrationExit(repeated(1), 2, onePush);
assert.equal(unchanged.outcome, "continue");
assert.equal(unchanged.reason, "gating_findings");
assert.equal(unchanged.action, "fix");
const escalated = await computeIntegrationExit(repeated(2), 2, onePush);
assert.equal(escalated.outcome, "capped");
assert.equal(escalated.reason, "cap_reached_with_gating_findings");
assert.equal(escalated.action, "escalate");
assert.deepEqual(escalated.cycles.map((c) => ({ cycle: c.cycle, rounds: c.rounds })), [
  { cycle: 1, rounds: [1] },
  { cycle: 2, rounds: [2, 3] },
]);
console.log("CI-failed exempt cycle check OK");
'

echo "== #1861: authenticated pre-cycle remediation preserves a P1 without poisoning clean cycle 1 =="
node --input-type=module <<'JS'
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { computeIntegrationExit, ExitIndeterminate } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
const oldHead = "a".repeat(40);
const fixedHead = "b".repeat(40);
const digest = (text) => `sha256:${createHash("sha256").update(text).digest("hex")}`;
const canonical = (value) => value === null || typeof value !== "object" ? JSON.stringify(value) : Array.isArray(value)
  ? `[${value.map(canonical).join(",")}]`
  : `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${canonical(value[key])}`).join(",")}}`;
const preCycle = () => {
  const entry = {
    seq: 0, finding_id: "pre-cycle-coderabbit-4483086823", original_priority: "P1", adjudicated_priority: "P1",
    source: { comment_id: 4483086823, author_actor_id: 99, created_at: "2026-01-01T00:01:00Z", updated_at: "2026-01-01T00:01:00Z", head: oldHead, body_digest: digest("P1 finding") },
    verification: { head: fixedHead, reply_id: 4483740368, author_actor_id: 7, created_at: "2026-01-01T00:02:00Z", updated_at: "2026-01-01T00:02:00Z", body_digest: digest("fixed at b") },
    prev_digest: "genesis",
  };
  entry.digest = createHash("sha256").update(canonical({
    adjudicated_priority: entry.adjudicated_priority, finding_id: entry.finding_id, original_priority: entry.original_priority,
    source: entry.source, verification: entry.verification, prev_digest: entry.prev_digest,
  })).digest("hex");
  return entry;
};
const rechain = (entry) => {
  entry.digest = createHash("sha256").update(canonical({
    adjudicated_priority: entry.adjudicated_priority, finding_id: entry.finding_id, original_priority: entry.original_priority,
    source: entry.source, verification: entry.verification, prev_digest: entry.prev_digest,
  })).digest("hex");
};
const cleanCycle = { round: 1, pass: { envelope: { head: fixedHead, payload: {
  settled_at: "2026-01-01T00:04:00Z", findings: [], codex_cycle: { head: fixedHead, cycle: 1, exit_code: 0 },
} } }, adjudication: { doc: { adjudications: [] } } };
const defaultEntryAt = Date.parse("2026-01-01T00:00:30Z");
const reserved = (evidence) => ({ index: 7, head: fixedHead, at: Date.parse("2026-01-01T00:03:00Z"), evidence, firstReservation: Date.parse("2026-01-01T00:02:45Z"), integrationEnteredAt: defaultEntryAt });
const evidence = { preCycles: [{ index: 7, head: fixedHead, at: Date.parse("2026-01-01T00:03:00Z"), evidence: preCycle(), firstReservation: Date.parse("2026-01-01T00:02:45Z"), integrationEnteredAt: defaultEntryAt }] };
// Before cycle 1 is complete, validated recovery evidence remains non-ready
// but must reach the ordinary dispatch outcome rather than becoming
// indeterminate. A later first cycle still binds the remediation head.
const pendingCycle = await computeIntegrationExit([], 4, evidence);
assert.equal(pendingCycle.outcome, "continue");
assert.equal(pendingCycle.reason, "no_completed_cycle");
assert.equal(pendingCycle.action, "dispatch");
const exit = await computeIntegrationExit([cleanCycle], 4, evidence);
assert.equal(exit.outcome, "continue");
assert.equal(exit.reason, "last_cycle_clean");
assert.equal(exit.action, "settle", "the exit action used by readiness is a clean-cycle settlement, not a P1 fix");
await assert.rejects(
  () => computeIntegrationExit([cleanCycle], 4, { preCycles: [{ index: 7, head: fixedHead, at: Date.parse("2026-01-01T00:03:00Z"), evidence: preCycle(), integrationEnteredAt: defaultEntryAt }] }),
  (error) => error instanceof ExitIndeterminate && error.code === "pre-cycle-reservation-missing",
);
// A disabled integration stage admits the same authenticated recovery without
// inventing a Codex reservation or completed cycle. The retained evidence
// remains bound to the exact remediation head.
const capZero = await computeIntegrationExit([], 0, evidence);
assert.equal(capZero.outcome, "capped");
assert.equal(capZero.reason, "disabled");
assert.equal(capZero.action, "advance");
// A positive cap does not make an explicitly disabled Codex finder required.
// It has no cycle to reserve or bind, yet the recovery remains non-ready.
const optionalCodex = await computeIntegrationExit([], 4, { ...evidence, requiresCodex: false });
assert.equal(optionalCodex.outcome, "continue");
assert.equal(optionalCodex.reason, "no_completed_cycle");
assert.equal(optionalCodex.action, "dispatch");
const capZeroTampered = preCycle();
capZeroTampered.digest = "0".repeat(64);
await assert.rejects(
  () => computeIntegrationExit([], 0, { preCycles: [{ index: 7, head: fixedHead, at: Date.parse("2026-01-01T00:03:00Z"), evidence: capZeroTampered, integrationEnteredAt: defaultEntryAt }] }),
  (error) => error instanceof ExitIndeterminate && error.code === "pre-cycle-tampered",
);
// A source edited before its trusted reply remains admissible; the current
// revision, rather than source creation, is what chronology authenticates.
const editedBeforeVerification = preCycle();
editedBeforeVerification.source.updated_at = "2026-01-01T00:01:30Z";
rechain(editedBeforeVerification);
assert.equal((await computeIntegrationExit([cleanCycle], 4, {
  preCycles: [reserved(editedBeforeVerification)],
})).reason, "last_cycle_clean");
const editedAfterVerification = preCycle();
editedAfterVerification.source.updated_at = "2026-01-01T00:03:00Z";
rechain(editedAfterVerification);
await assert.rejects(
  () => computeIntegrationExit([cleanCycle], 4, { preCycles: [reserved(editedAfterVerification)] }),
  (error) => error instanceof ExitIndeterminate && error.code === "pre-cycle-chronology",
);
// One remediation push can carry two independently authenticated findings.
// They are both bound to cycle 1; recording the second must not invent a
// second review or make the genuine first clean cycle look dirty.
const firstBatchEvidence = preCycle();
const secondBatchEvidence = preCycle();
secondBatchEvidence.seq = 1;
secondBatchEvidence.finding_id = "pre-cycle-coderabbit-4483086824";
secondBatchEvidence.source = { ...secondBatchEvidence.source, comment_id: 4483086824, created_at: "2026-01-01T00:01:30Z", updated_at: "2026-01-01T00:01:30Z", body_digest: digest("second P1 finding") };
secondBatchEvidence.verification = { ...secondBatchEvidence.verification, reply_id: 4483740369, created_at: "2026-01-01T00:02:30Z", updated_at: "2026-01-01T00:02:30Z", body_digest: digest("second fixed at b") };
secondBatchEvidence.prev_digest = firstBatchEvidence.digest;
secondBatchEvidence.digest = createHash("sha256").update(canonical({
  adjudicated_priority: secondBatchEvidence.adjudicated_priority, finding_id: secondBatchEvidence.finding_id,
  original_priority: secondBatchEvidence.original_priority, source: secondBatchEvidence.source,
  verification: secondBatchEvidence.verification, prev_digest: secondBatchEvidence.prev_digest,
})).digest("hex");
const batchedExit = await computeIntegrationExit([cleanCycle], 4, { preCycles: [
  reserved(firstBatchEvidence),
  reserved(secondBatchEvidence),
] });
assert.equal(batchedExit.reason, "last_cycle_clean");
assert.deepEqual(batchedExit.cycles.map(({ cycle, rounds, clean }) => ({ cycle, rounds, clean })), [{ cycle: 1, rounds: [1], clean: true }]);
// A conventional fixed P1 in the actual cycle remains gating: this is not a
// disposition-wide exemption.
const ordinaryP1 = structuredClone(cleanCycle);
ordinaryP1.pass.envelope.payload.findings = [{ id: "integration-r1-codex-cloud-1" }];
ordinaryP1.pass.envelope.payload.codex_cycle.exit_code = 10;
ordinaryP1.adjudication.doc.adjudications = [{ finding_id: "integration-r1-codex-cloud-1", adjudicated_priority: "P1", disposition: "fix" }];
const blocked = await computeIntegrationExit([ordinaryP1], 4);
assert.equal(blocked.reason, "gating_findings");
assert.equal(blocked.action, "fix");
for (const mutate of [
  (entry) => { entry.verification.head = oldHead; },
  (entry) => { entry.source.created_at = "2026-01-01T00:03:00Z"; },
  (entry) => { entry.source.updated_at = "2026-01-01T00:03:00Z"; },
  (entry) => { entry.digest = "0".repeat(64); },
]) {
  const bad = preCycle(); mutate(bad);
  await assert.rejects(
    () => computeIntegrationExit([cleanCycle], 4, { preCycles: [reserved(bad)] }),
    (error) => error instanceof ExitIndeterminate && error.code.startsWith("pre-cycle-"),
  );
}
for (const { label, integrationEnteredAt, mutate, expectedCode } of [
  { label: "equal to source.created_at", integrationEnteredAt: Date.parse("2026-01-01T00:01:00Z"), mutate: () => {}, expectedCode: null },
  { label: "before source.created_at", integrationEnteredAt: Date.parse("2026-01-01T00:00:30Z"), mutate: () => {}, expectedCode: null },
  { label: "source 1s before integration entry", integrationEnteredAt: Date.parse("2026-01-01T00:01:01Z"), mutate: () => {}, expectedCode: "pre-cycle-chronology" },
  {
    label: "verification 1s before integration entry",
    integrationEnteredAt: Date.parse("2026-01-01T00:02:00Z"),
    mutate: (entry) => {
      entry.source.created_at = "2026-01-01T00:02:00Z";
      entry.source.updated_at = "2026-01-01T00:02:00Z";
      entry.verification.created_at = "2026-01-01T00:01:59Z";
      entry.verification.updated_at = "2026-01-01T00:02:10Z";
      rechain(entry);
    },
    expectedCode: "pre-cycle-chronology",
  },
  { label: "missing integrationEnteredAt fails closed", integrationEnteredAt: undefined, mutate: () => {}, expectedCode: "remediation-malformed" },
]) {
  const item = preCycle();
  mutate(item);
  const entry = { ...reserved(item), integrationEnteredAt };
  if (expectedCode === null) {
    const ok = await computeIntegrationExit([cleanCycle], 4, { preCycles: [entry] });
    assert.equal(ok.action, "settle", label);
  } else {
    await assert.rejects(
      () => computeIntegrationExit([cleanCycle], 4, { preCycles: [entry] }),
      (error) => error instanceof ExitIndeterminate && error.code === expectedCode,
      label,
    );
  }
}
console.log("pre-cycle remediation chronology check OK");
JS

echo "== harmon-devkit#1239: the shared over-cap authorization predicate =="
# The corpus covers the engine end to end (capped-clean-at-authorized-round,
# over-cap-*-rejected, cross-stage-authorized-*);
# these pin the predicate's own edges, which both engines inherit.
node --input-type=module -e '
import { authorizedCeiling, isAuthorizedOverCap } from "./ai/skills/universal/dev-flow-support/assets/lib/cap-authorizations.mjs";
import assert from "node:assert/strict";
const auth = (stage, round, extra = {}) => ({ stage, round, actor: "maintainer", instruction: "do 1 more round", at: "2026-10-12T00:00:00Z", ...extra });
const run = (...entries) => ({ cap_authorizations: entries });
// No record, no array, or nothing authorized: the ceiling is the resolved cap.
assert.equal(authorizedCeiling(null, "challenge", 3), 3);
assert.equal(authorizedCeiling({}, "challenge", 3), 3);
// Contiguous authorizations lift it one round at a time.
assert.equal(authorizedCeiling(run(auth("challenge", 4), auth("challenge", 5)), "challenge", 3), 5);
// A gap stops it: round 6 alone admits nothing above 3, and 4 + 6 admits 4.
assert.equal(authorizedCeiling(run(auth("challenge", 6)), "challenge", 3), 3);
assert.equal(authorizedCeiling(run(auth("challenge", 4), auth("challenge", 6)), "challenge", 3), 4);
// Stage-scoped: a challenge authorization admits no review round.
assert.equal(authorizedCeiling(run(auth("challenge", 4)), "review", 3), 3);
// A disabled stage (cap 0) is never lifted.
assert.equal(authorizedCeiling(run(auth("review", 1)), "review", 0), 0);
// A malformed entry authorizes nothing (fail closed: only ever a LOWER ceiling).
// A malformed `at` is checked against run.schema.json'"'"'s instant pattern, not just for presence.
for (const bad of [{ actor: "" }, { actor: "  " }, { instruction: "" }, { at: "" }, { at: "yesterday" }, { at: "2026-10-12" }, { at: "2026-10-12 00:00:00Z" }, { round: 0 }, { round: "4" }, { stage: "remediation" }, { stage: "integration" }]) {
  assert.equal(authorizedCeiling(run(auth("challenge", 4, bad)), "challenge", 3), 3, JSON.stringify(bad));
}
for (const field of ["stage", "round", "actor", "instruction", "at"]) {
  const entry = auth("challenge", 4);
  delete entry[field];
  assert.equal(authorizedCeiling(run(entry), "challenge", 3), 3, `missing ${field}`);
}
assert.equal(authorizedCeiling({ cap_authorizations: "not an array" }, "challenge", 3), 3);
// isAuthorizedOverCap: only rounds above the cap are "authorized".
const r = run(auth("review", 5));
assert.equal(isAuthorizedOverCap(r, "review", 5, 4), true);
assert.equal(isAuthorizedOverCap(r, "review", 4, 4), false);
assert.equal(isAuthorizedOverCap(r, "review", 6, 4), false);
// Integration authorizations use charged cycles.
assert.equal(authorizedCeiling(run(auth("integration", 5)), "integration", 4), 5);
console.log("cap-authorization predicate OK");
'

echo "== integration authorization uses charged cycles, including retries and exemptions =="
node --input-type=module <<'JS'
import assert from "node:assert/strict";
import { computeIntegrationExit } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";
import { integrationCycleAccounting } from "./ai/skills/universal/dev-flow-support/assets/lib/cap-authorizations.mjs";
const auth = (round) => ({stage: "integration", round, actor: "maintainer", instruction: "one more cycle", at: "2026-10-16T00:00:00Z"});
const run = { cap_authorizations: [auth(2)] };
const round = (n, cycle, charged, exit_code = 0) => ({round:n, pass:{envelope:{payload:{findings:[], settled_at:"2026-10-16T00:00:00Z", codex_cycle:{head:String(cycle).repeat(40),cycle,charged,exempt:cycle-charged,exit_code}}}}});
// Second pass is an incomplete first attempt of the authorized charged cycle;
// its completed retry is still charged cycle 2, and cycle 3 is exempt.
const rounds = [round(1,1,1),round(2,2,2,11),round(3,2,2),round(4,3,2)];
const result = await computeIntegrationExit(rounds,1,{run});
assert.equal(result.outcome,"converged");
assert.equal(result.authorized_ceiling,2);
assert.equal(result.cycles.length,3);
for (const refused of [{}, {cap_authorizations:[auth(3)]}, {cap_authorizations:[{...auth(2),actor:""}]}]) {
  await assert.rejects(computeIntegrationExit(rounds,1,{run:refused}), (err) => err.code === "cycle-over-cap");
}
await assert.rejects(computeIntegrationExit([...rounds,round(5,4,3)],1,{run}), (err) => err.code === "cycle-over-cap");
await assert.rejects(computeIntegrationExit(rounds,0,{run}), (err) => err.code === "cycle-under-cap-zero");
const snapshot = {cycle:3,charged:2,exempt:1,carried:{}};
assert.equal(integrationCycleAccounting(snapshot,{run,cap:1}).charged,2);
assert.equal(integrationCycleAccounting(snapshot,{run,cap:1,next:"exempt"}).charged,2);
assert.equal(integrationCycleAccounting(snapshot,{run,cap:1,next:"charged"}).admitted,false);
assert.throws(() => integrationCycleAccounting({cycle:3,charged:2}), /counts/);
console.log("integration authorization accounting OK");
JS

echo "== settled ordinals retain cost across exit and pushes =="
SETTLEMENT_TMP="$scratch" node --input-type=module <<'JS'
import assert from 'node:assert/strict';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createHash } from 'node:crypto';
import { computeIntegrationExit } from './ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs';
import { hasSettledCycleGap, settledCycleHistory } from './ai/skills/universal/dev-flow-support/assets/lib/checker-cycle-history.mjs';
const head = (n) => String(n).repeat(40);
const at = (m) => `2026-10-08T00:${String(m).padStart(2, '0')}:00Z`;
let serial = 0;
function fixture(cycle = 1, finder = 'codex-cloud') {
  const runId = `spent-${++serial}`;
  const recordDir = join(process.env.SETTLEMENT_TMP, runId, 'dev-flow-v2', 'runs', runId);
  mkdirSync(join(recordDir, 'rulings'), {recursive:true});
  const run = {run_id:runId, pr_bindings:[{number:7,url:'https://github.com/example/repo/pull/7'}], interventions:[]};
  let previous = null;
  const retain = (authority) => {
    authority.previous_authority_digest = previous;
    const bytes = Buffer.from(JSON.stringify(authority));
    const digest = createHash('sha256').update(bytes).digest('hex');
    writeFileSync(join(recordDir, 'rulings', digest), bytes);
    run.interventions.push({kind:'other',note:`integration-review-authority v1 ${authority.kind} sha256=${digest} [ruling dev-flow-v2/runs/${runId}/rulings/${digest} sha256=${digest}]`});
    previous = digest;
    return digest;
  };
  const add = (ordinal, h = head(ordinal)) => {
    const state = {repo:'example/repo',pr:7,run_id:runId,head:h,reservation_id:'a'.repeat(32),reserved_at:at(16),
      attempt:1,charged_cycles:ordinal,exempt_cycles:0,phase:'reserved',trigger_comment_id:null,timeout_min:15,
      finder:{slug:finder,trigger_mechanism:'review-comment',trigger_body:'@codex review'}};
    const parent = retain({schema:1,kind:'reserve',captured_at:at(16),snapshot:state});
    retain({schema:1,kind:'settle',captured_at:at(20),parent_authority_digest:parent,
      snapshot:{...state,phase:'spent',post_intent:true,settlement_head:head(9),
        spent_reservations:[{head:h,attempt:1,reserved_at:at(16),settled_at:at(19),reason:'uncertain POST'}]}});
  };
  add(cycle);
  return {run,recordDir,add};
}
const entry = {finding_id:'integration-r1-codex-cloud-1',adjudicated_priority:'P1',disposition:'fix'};
const round = (cycle, minute = 40, entries = []) => ({round:cycle,
  pass:{envelope:{head:head(cycle),produced_at:at(45),payload:{settled_at:at(minute),
    findings:entries.map((e)=>({id:e.finding_id})),codex_cycle:{head:head(cycle),cycle,charged:cycle,exempt:0,exit_code:entries.length?10:0}}}},
  adjudication:{doc:{adjudications:entries}}});
// S1/S2: spend at the cap escalates even though no completed cycle bears it.
for (const [cap, rounds] of [[2,[round(1,10,[entry])]], [1,[]]]) {
  const result = await computeIntegrationExit(rounds,cap,fixture(cap));
  assert.equal(result.action,'escalate');
  assert.equal(result.outcome,'capped');
  assert.equal(result.rounds_counted,rounds.length);
  assert.equal(result.clean_streak,0);
}
assert.equal((await computeIntegrationExit([],4,fixture())).next_round,2);
assert.equal((await computeIntegrationExit([round(1,10,[entry])],4,fixture(2))).next_round,3);
assert.equal((await computeIntegrationExit([round(1,10)],4,fixture(2))).next_round,3);
await assert.rejects(()=>computeIntegrationExit([round(1,10),round(2,40,[{...entry,finding_id:'integration-r2-codex-cloud-1'}])],4),
  (e)=>e.code==='checkpoint-missing','a completed predecessor still requires the checkpoint');
await assert.rejects(()=>computeIntegrationExit([],1,fixture(2)), (e)=>e.code==='cycle-over-cap');
// A different finder's settlement cannot spend or bridge the primary budget.
assert.equal((await computeIntegrationExit([],1,fixture(1,'other-reviewer'))).action,'dispatch');
const gap = fixture();
const replacement = await computeIntegrationExit([round(2)],4,gap);
assert.equal(replacement.rounds_counted,1);
assert.equal(replacement.clean_streak,1);
assert.equal(replacement.cycles[0].cycle,2);
await assert.rejects(()=>computeIntegrationExit([round(4)],5,gap),(e)=>e.code==='cycle-sequence');
await assert.rejects(()=>computeIntegrationExit([round(2,18)],4,gap),(e)=>e.code==='cycle-sequence');
assert.equal(hasSettledCycleGap(settledCycleHistory(gap.run,gap.recordDir),'other-reviewer',0,2,at(40)),false);
const duplicate = fixture();
duplicate.add(1,head(8));
assert.throws(()=>settledCycleHistory(duplicate.run,duplicate.recordDir),/ambiguous settled cycle history/);
// S3: a matching settled head between recorded pushes accounts for the gap,
// but neither a foreign head nor a settlement outside that interval does.
const pushes = [{index:2,head:head(2),findings:[entry.finding_id],at:Date.parse(at(15))},
  {index:4,head:head(3),findings:[],at:Date.parse(at(25))}];
const pushed = await computeIntegrationExit([round(1,10,[entry]),round(3)],5,{...fixture(2),pushes});
assert.equal(pushed.action,'settle');
assert.equal(pushed.rounds_counted,2);
assert.equal(pushed.clean_streak,1);
for (const changed of [{head:head(8)}, {at:Date.parse(at(21))}]) {
  await assert.rejects(()=>computeIntegrationExit([round(1,10,[entry]),round(3)],5,
    {...fixture(2),pushes:[{...pushes[0],...changed},pushes[1]]}),(e)=>e.code==='remediation-head-unreviewed');
}
await assert.rejects(()=>computeIntegrationExit([round(1,10,[entry]),round(3)],5,
  {...fixture(2),pushes:[pushes[0],{...pushes[1],at:Date.parse(at(19))}]}),(e)=>e.code==='remediation-head-unreviewed');
// Retained clean terminal Codex review settlement (harmon-devkit#1928): counts
// as spent history only — never counts toward clean_streak or breaks cap enforcement.
function retainedTerminalFixture(cycle = 1) {
  const runId = `rtr-${++serial}`;
  const recordDir = join(process.env.SETTLEMENT_TMP, runId, 'dev-flow-v2', 'runs', runId);
  mkdirSync(join(recordDir, 'rulings'), { recursive: true });
  const run = { run_id: runId, pr: { number: 7, url: 'https://github.com/example/repo/pull/7' },
    pr_bindings: [{ number: 7, url: 'https://github.com/example/repo/pull/7' }], receipts: [], interventions: [] };
  let previous = null;
  const retain = (authority) => {
    authority.previous_authority_digest = previous;
    const bytes = Buffer.from(JSON.stringify(authority));
    const digest = createHash('sha256').update(bytes).digest('hex');
    writeFileSync(join(recordDir, 'rulings', digest), bytes);
    run.interventions.push({ kind: 'other', at: authority.captured_at,
      note: `integration-review-authority v1 ${authority.kind} sha256=${digest} [ruling dev-flow-v2/runs/${runId}/rulings/${digest} sha256=${digest}]` });
    previous = digest;
    return digest;
  };
  const h = head(cycle);
  const resState = { repo: 'example/repo', pr: 7, run_id: runId, head: h, reservation_id: 'b'.repeat(32), reserved_at: at(16),
    attempt: 1, charged_cycles: cycle, exempt_cycles: 0, phase: 'reserved', trigger_comment_id: null, timeout_min: 15,
    finder: { slug: 'codex-cloud', trigger_mechanism: 'review-comment', trigger_body: '@codex review' } };
  retain({ schema: 1, kind: 'reserve', captured_at: at(16), snapshot: resState });
  const attState = { ...resState, phase: 'attached', trigger_comment_id: '200', first_trigger_comment_id: '200',
    requested_at: at(17), last_reviewed_head: h, last_reviewed_verdict: 'clean', last_reviewed_base_sha: head(8) };
  const attDigest = retain({ schema: 1, kind: 'attach', captured_at: at(18), snapshot: attState });
  retain({ schema: 1, kind: 'settle', captured_at: at(20), parent_authority_digest: attDigest,
    snapshot: { ...attState, phase: 'spent', settlement_kind: 'retained-terminal-review', settlement_head: head(9),
      spent_reservations: [{ head: h, attempt: 1, reserved_at: at(16), trigger_comment_id: '200',
        reservation_id: 'b'.repeat(32), run_id: runId, settled_at: at(19), reason: 'head moved via signed merge before receipt' }] } });
  return { run, recordDir };
}
const rtrCapped1 = await computeIntegrationExit([], 1, retainedTerminalFixture(1));
assert.equal(rtrCapped1.outcome, 'capped');
assert.equal(rtrCapped1.action, 'escalate');
assert.equal(rtrCapped1.rounds_counted, 0);
assert.equal(rtrCapped1.clean_streak, 0);
const rtrAfter1 = await computeIntegrationExit([round(2)], 4, retainedTerminalFixture(1));
assert.equal(rtrAfter1.rounds_counted, 1);
assert.equal(rtrAfter1.clean_streak, 1);
assert.equal(rtrAfter1.cycles[0].cycle, 2);
assert.equal(rtrAfter1.action, 'settle');
const rtrMiddleBreak = await computeIntegrationExit([round(1, 10), round(3, 40)], 5, retainedTerminalFixture(2));
assert.equal(rtrMiddleBreak.rounds_counted, 2);
assert.equal(rtrMiddleBreak.clean_streak, 1);
assert.equal(rtrMiddleBreak.outcome, 'continue');
assert.equal(rtrMiddleBreak.action, 'settle');
// Cycle 3 first times out, then completes on the same ordinal. The spent
// second cycle still separates the two clean reviews.
const rtrTimeout = { ...round(3, 30), round: 2 };
rtrTimeout.pass.envelope.payload.codex_cycle.exit_code = 13;
const rtrAfterTimeout = await computeIntegrationExit(
  [round(1, 10), rtrTimeout, round(3, 40)], 5, retainedTerminalFixture(2));
assert.equal(rtrAfterTimeout.rounds_counted, 2);
assert.equal(rtrAfterTimeout.clean_streak, 1);
assert.equal(rtrAfterTimeout.outcome, 'continue');
assert.equal(rtrAfterTimeout.reason, 'last_cycle_clean');
assert.equal(rtrAfterTimeout.action, 'settle');
const rtrTrailingCap = await computeIntegrationExit([round(1, 10)], 2, retainedTerminalFixture(2));
assert.equal(rtrTrailingCap.outcome, 'capped');
assert.equal(rtrTrailingCap.action, 'escalate');
assert.equal(rtrTrailingCap.clean_streak, 0);
const rtrTrailingContinue = await computeIntegrationExit([round(1, 10)], 4, retainedTerminalFixture(2));
assert.equal(rtrTrailingContinue.outcome, 'continue');
assert.equal(rtrTrailingContinue.reason, 'no_completed_cycle');
assert.equal(rtrTrailingContinue.action, 'dispatch');
assert.equal(rtrTrailingContinue.clean_streak, 0);
assert.equal(rtrTrailingContinue.next_round, 3);
console.log('settlement gap, cap and remediation fixtures OK');
JS

echo "== a recovered remediation is revalidated on every exit read =="
recovered="$exit_fixtures/integration-recovered-reentry-accepted"
cp -R "$recovered/run" "$scratch/recovered"
for change in \
    '.interventions = []' \
    '.interventions += .interventions' \
    '.interventions[0].note |= sub("020202"; "030303")' \
    '.interventions[0].note |= sub("integration-r1"; "integration-r2")' \
    '.receipts[-1].file = "integration-r1-integrator"' \
    '.stage_transitions[-1].remediation = {head:("02" * 20), findings:[]}'; do
    jq "$change" "$recovered/run/run.json" >"$scratch/recovered/run.json"
    rc=0
    node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --stage integration --json \
        --run "$scratch/recovered" --policy "$recovered/policy.toml" >"$scratch/recovery.json" || rc=$?
    [ "$rc" -eq 2 ] && grep -Eq 'without a remediation record|invalid remediation recovery' "$scratch/recovery.json" ||
        fail "exit reader did not reject recovery mutation $change (exit $rc)"
done

echo "== shifted-line provenance verification across trusted local Git history =="
SHIFT_TMP="${scratch}" node --input-type=module <<'JS'
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, writeFileSync, rmSync, symlinkSync, unlinkSync } from "node:fs";
import path from "node:path";
import { applyVerification } from "./ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs";

const baseTmp = path.join(process.env.SHIFT_TMP, "shifted-provenance");
mkdirSync(baseTmp, { recursive: true });
const gitEnv = {
  ...process.env,
  GIT_CONFIG_GLOBAL: path.join(baseTmp, "gitconfig"),
  GIT_CONFIG_NOSYSTEM: "1",
  GIT_NO_REPLACE_OBJECTS: "1",
};
for (const key of Object.keys(gitEnv)) {
  if (/^GIT_(DIR|WORK_TREE|INDEX_FILE|COMMON_DIR|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX|GRAFT_FILE)$/.test(key)) {
    delete gitEnv[key];
  }
}

// An origin that intact history leaves open takes the latest round whose fix
// could have introduced the finding, with its reason (harmon-devkit#2534).
function assertDecided(finding, value, message) {
  assert.equal(finding.verifiedProvenance, value, message);
  assert.equal(finding.provenanceStatus, finding.provenance === value ? "verified" : "corrected", message);
  assert.match(finding.provenanceReason, /could have introduced/, message);
  assert.doesNotMatch(finding.provenanceReason, /(was|is|been) introduced|introduced by/, message);
}

function createRepo(name) {
  const dir = path.join(baseTmp, name);
  mkdirSync(dir, { recursive: true });
  const git = (...args) =>
    execFileSync("git", args, { cwd: dir, env: gitEnv, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
  git("init", "-q", "--object-format=sha1", "-b", "main");
  git("config", "user.name", "Test");
  git("config", "user.email", "test@example.invalid");
  git("config", "commit.gpgsign", "false");
  const commit = (files, msg) => {
    for (const [rel, content] of Object.entries(files)) {
      const full = path.join(dir, rel);
      if (content === null) {
        rmSync(full, { force: true });
      } else {
        mkdirSync(path.dirname(full), { recursive: true });
        writeFileSync(full, content);
      }
    }
    git("add", "-A");
    git("commit", "-qm", msg);
    return git("rev-parse", "HEAD");
  };
  const ledgerBetween = (round, from, to) => {
    const diffArgs = ["-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-color", "--no-textconv", "-M"];
    const raw = execFileSync("git", [...diffArgs, "--name-status", "-z", from, to], {
      cwd: dir,
      env: gitEnv,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
    });
    const fields = raw.split("\0").filter((f) => f !== "");
    const entries = [];
    for (let i = 0; i < fields.length; ) {
      const status = fields[i];
      const renamed = /^[RC]/.test(status);
      const source = fields[i + 1];
      const dest = renamed ? fields[i + 2] : source;
      i += renamed ? 3 : 2;
      if (status === "D") continue;
      const entry = { round, path: dest, added_lines: [], deleted_lines: [], renamed_from: status.startsWith("R") ? source : null };
      const pathspec = (p) => `:(literal)${p}`;
      const hunks = execFileSync(
        "git",
        [...diffArgs, "--unified=0", "--src-prefix=a/", "--dst-prefix=b/", from, to, "--", ...(renamed ? [pathspec(source)] : []), pathspec(dest)],
        { cwd: dir, env: gitEnv, encoding: "utf8" },
      );
      for (const line of hunks.split("\n").filter((t) => t.startsWith("@@ "))) {
        const m = /^@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@/.exec(line);
        const [oldStart, oldCount, newStart, newCount] = [m[1], m[2] ?? "1", m[3], m[4] ?? "1"].map(Number);
        for (let k = 0; k < oldCount; k++) entry.deleted_lines.push(oldStart + k);
        for (let k = 0; k < newCount; k++) entry.added_lines.push(newStart + k);
      }
      entries.push(entry);
    }
    return entries;
  };
  return { dir, git, commit, ledgerBetween };
}

// 1. Original lines shifted downward by insertions, upward by deletions, and
//    unchanged line numbers after offsetting edits above them; plus a round-1
//    fix line shifted in round 2 and incorrect producer claims corrected.
{
  const { dir, commit, ledgerBetween } = createRepo("shifts-and-fixes");
  const baseLines = Array.from({ length: 12 }, (_, i) => `orig_${i + 1}();`);
  const h1 = commit(
    {
      "src/insert.js": `${baseLines.join("\n")}\n`,
      "src/delete.js": `${baseLines.join("\n")}\n`,
      "src/offset.js": `${baseLines.join("\n")}\n`,
      "src/rename.js": `${baseLines.join("\n")}\n`,
    },
    "feat: initial implementation",
  );

  // Round 1 fix:
  // - insert.js: insert 3 lines at top (orig_10 shifts 10 -> 13; fix line at 2)
  // - delete.js: delete lines 2..3 (orig_10 shifts 10 -> 8)
  // - offset.js: insert 2 lines after line 1 and delete orig_5..orig_6 (orig_10 stays at line 10!)
  // - rename.js -> renamed.js: rename + insert 2 lines at top (orig_10 shifts 10 -> 12)
  const h2 = commit(
    {
      "src/insert.js": ["r1_a();", "r1_fix_bug();", "r1_c();", ...baseLines].join("\n") + "\n",
      "src/delete.js": [baseLines[0], ...baseLines.slice(3)].join("\n") + "\n",
      "src/offset.js": [baseLines[0], "r1_ins_1();", "r1_ins_2();", baseLines[1], baseLines[2], baseLines[3], ...baseLines.slice(6)].join("\n") + "\n",
      "src/rename.js": null,
      "src/renamed.js": ["r1_hdr_1();", "r1_hdr_2();", ...baseLines].join("\n") + "\n",
    },
    "fix: round 1 edits",
  );

  // Round 2 fix: insert 4 lines at top of insert.js (r1_fix_bug shifts 2 -> 6; orig_10 shifts 13 -> 17)
  const h3 = commit(
    {
      "src/insert.js": ["r2_1();", "r2_2();", "r2_3();", "r2_4();", "r1_a();", "r1_fix_bug();", "r1_c();", ...baseLines].join("\n") + "\n",
    },
    "fix: round 2 edits above r1 fix",
  );

  const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];

  const fInsertOrig = { id: "c-r2-f-1", round: 2, reviewedHead: h2, path: "src/insert.js", line: 13, provenance: "original", fingerprint: "new" };
  const fDeleteOrig = { id: "c-r2-f-2", round: 2, reviewedHead: h2, path: "src/delete.js", line: 8, provenance: "original", fingerprint: "new" };
  const fOffsetOrig = { id: "c-r2-f-3", round: 2, reviewedHead: h2, path: "src/offset.js", line: 10, provenance: "original", fingerprint: "new" };
  const fRenameOrig = { id: "c-r2-f-4", round: 2, reviewedHead: h2, path: "src/renamed.js", line: 12, provenance: "original", fingerprint: "new" };
  const fWrongRoundClaim = { id: "c-r2-f-5", round: 2, reviewedHead: h2, path: "src/offset.js", line: 10, provenance: "round:1", fingerprint: "new" };

  const fR3FixVerified = { id: "c-r3-f-1", round: 3, reviewedHead: h3, path: "src/insert.js", line: 6, provenance: "round:1", fingerprint: "new" };
  const fR3FixCorrected = { id: "c-r3-f-2", round: 3, reviewedHead: h3, path: "src/insert.js", line: 6, provenance: "original", fingerprint: "new" };
  const fR3OrigMultiShift = { id: "c-r3-f-3", round: 3, reviewedHead: h3, path: "src/insert.js", line: 17, provenance: "original", fingerprint: "new" };

  const rounds = [
    { round: 1, status: "complete", reviewedHead: h1, findings: [] },
    { round: 2, status: "complete", reviewedHead: h2, findings: [fInsertOrig, fDeleteOrig, fOffsetOrig, fRenameOrig, fWrongRoundClaim] },
    { round: 3, status: "complete", reviewedHead: h3, findings: [fR3FixVerified, fR3FixCorrected, fR3OrigMultiShift] },
  ];

  const corrections = applyVerification(rounds, ledger, { repoRoot: dir });

  assert.equal(fInsertOrig.provenanceStatus, "verified", "original line shifted by insertions must verify");
  assert.equal(fInsertOrig.verifiedProvenance, "original");
  assert.equal(fDeleteOrig.provenanceStatus, "verified", "original line shifted by deletions must verify");
  assert.equal(fDeleteOrig.verifiedProvenance, "original");
  assert.equal(fOffsetOrig.provenanceStatus, "verified", "original line at unchanged line number after offsetting edits must verify");
  assert.equal(fOffsetOrig.verifiedProvenance, "original");
  assert.equal(fRenameOrig.provenanceStatus, "verified", "original line shifted across rename must verify");
  assert.equal(fRenameOrig.verifiedProvenance, "original");

  assert.equal(fWrongRoundClaim.provenanceStatus, "corrected", "incorrect round:1 claim on unchanged offsetting-edited original line must be corrected");
  assert.equal(fWrongRoundClaim.verifiedProvenance, "original");

  assert.equal(fR3FixVerified.provenanceStatus, "verified", "round-1 fix line shifted by round-2 edit must verify as round:1");
  assert.equal(fR3FixVerified.verifiedProvenance, "round:1");
  assert.equal(fR3FixCorrected.provenanceStatus, "corrected", "incorrect original claim on shifted round-1 fix line must be corrected to round:1");
  assert.equal(fR3FixCorrected.verifiedProvenance, "round:1");
  assert.equal(fR3OrigMultiShift.provenanceStatus, "verified", "original line shifted across two rounds must verify");
  assert.equal(fR3OrigMultiShift.verifiedProvenance, "original");
  assert.equal(corrections.length, 2);

  // Control: without --repo-root (ledger-only), shifted lines stay fail-closed unverified.
  const fNoRepo = { id: "c-r2-norepo", round: 2, reviewedHead: h2, path: "src/insert.js", line: 13, provenance: "original", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: h1, findings: [] },
      { round: 2, status: "complete", reviewedHead: h2, findings: [fNoRepo] },
    ],
    ledger,
  );
  assert.equal(fNoRepo.provenanceStatus, "unverified", "without repoRoot, ledger-only shift stays unverified");

  // Control: unavailable ledger (null) stays fail-closed even with repoRoot.
  const fNoLedger = { id: "c-r2-noledger", round: 2, reviewedHead: h2, path: "src/insert.js", line: 13, provenance: "original", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: h1, findings: [] },
      { round: 2, status: "complete", reviewedHead: h2, findings: [fNoLedger] },
    ],
    null,
    { repoRoot: dir },
  );
  assert.equal(fNoLedger.provenanceStatus, "unverified", "unavailable ledger must stay unverified even with repoRoot");

  // Control: conflicting ledger (empty [] when Git actually edited the file) stays fail-closed.
  const fConflict = { id: "c-r2-conflict", round: 2, reviewedHead: h2, path: "src/insert.js", line: 13, provenance: "original", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: h1, findings: [] },
      { round: 2, status: "complete", reviewedHead: h2, findings: [fConflict] },
    ],
    [],
    { repoRoot: dir },
  );
  assert.equal(fConflict.provenanceStatus, "unverified", "conflicting ledger vs Git history must fail closed as unverified");

  // A line outside the file is a wrong citation: the latest fix counts.
  const fOob = { id: "c-r2-oob", round: 2, reviewedHead: h2, path: "src/insert.js", line: 999, provenance: "original", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: h1, findings: [] },
      { round: 2, status: "complete", reviewedHead: h2, findings: [fOob] },
    ],
    ledger,
    { repoRoot: dir },
  );
  assertDecided(fOob, "round:1", "out-of-bounds line anchor");

  // Control: grafted history stays fail-closed.
  const graftFile = path.join(dir, ".git", "info", "grafts");
  writeFileSync(graftFile, "");
  try {
    const fGraft = { id: "c-r2-graft", round: 2, reviewedHead: h2, path: "src/insert.js", line: 13, provenance: "original", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [fGraft] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assert.equal(fGraft.provenanceStatus, "unverified", "grafted repository must fail closed as unverified");
  } finally {
    unlinkSync(graftFile);
  }
}

// 2. Genuinely ambiguous duplicate-line edits take the round of the edit,
//    while unambiguous lines outside the slide/duplicate zone still verify.
{
  const { dir, commit, ledgerBetween } = createRepo("ambiguous-mappings");
  const h1 = commit(
    {
      "src/slide.js": ["if (a) {", "  doA();", "}", "done();"].join("\n") + "\n",
      "src/dup-del.js": ["head();", "dup();", "dup();", "tail();"].join("\n") + "\n",
      "src/dup-replace.js": ["a();", "old1();", "}", "old2();", "}", "b();"].join("\n") + "\n",
    },
    "feat: initial ambiguous controls",
  );
  const h2 = commit(
    {
      "src/slide.js": ["if (a) {", "  doA();", "}", "if (b) {", "  doB();", "}", "done();"].join("\n") + "\n",
      "src/dup-del.js": ["head();", "dup();", "tail();"].join("\n") + "\n",
      "src/dup-replace.js": ["a();", "new1();", "}", "new2();", "b();"].join("\n") + "\n",
    },
    "fix: edits with ambiguous duplicate boundaries",
  );
  const ledger = ledgerBetween(1, h1, h2);

  const fSlideBrace1 = { id: "c-r2-a-1", round: 2, reviewedHead: h2, path: "src/slide.js", line: 3, provenance: "original", fingerprint: "new" };
  const fSlideBrace2 = { id: "c-r2-a-2", round: 2, reviewedHead: h2, path: "src/slide.js", line: 6, provenance: "round:1", fingerprint: "new" };
  const fSlideCore = { id: "c-r2-a-3", round: 2, reviewedHead: h2, path: "src/slide.js", line: 5, provenance: "round:1", fingerprint: "new" };
  const fSlideBelow = { id: "c-r2-a-4", round: 2, reviewedHead: h2, path: "src/slide.js", line: 7, provenance: "original", fingerprint: "new" };
  const fDupDel = { id: "c-r2-a-5", round: 2, reviewedHead: h2, path: "src/dup-del.js", line: 2, provenance: "original", fingerprint: "new" };
  const fDupDelBelow = { id: "c-r2-a-6", round: 2, reviewedHead: h2, path: "src/dup-del.js", line: 3, provenance: "original", fingerprint: "new" };
  const fDupReplace = { id: "c-r2-a-7", round: 2, reviewedHead: h2, path: "src/dup-replace.js", line: 3, provenance: "original", fingerprint: "new" };
  const fDupReplaceBelow = { id: "c-r2-a-8", round: 2, reviewedHead: h2, path: "src/dup-replace.js", line: 5, provenance: "original", fingerprint: "new" };

  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: h1, findings: [] },
      {
        round: 2,
        status: "complete",
        reviewedHead: h2,
        findings: [fSlideBrace1, fSlideBrace2, fSlideCore, fSlideBelow, fDupDel, fDupDelBelow, fDupReplace, fDupReplaceBelow],
      },
    ],
    ledger,
    { repoRoot: dir },
  );

  assertDecided(fSlideBrace1, "round:1", "slidable boundary brace");
  assertDecided(fSlideBrace2, "round:1", "slidable boundary brace in hunk");
  assert.equal(fSlideCore.provenanceStatus, "verified", "invariant interior line of inserted block verifies as round:1");
  assert.equal(fSlideCore.verifiedProvenance, "round:1");
  assert.equal(fSlideBelow.provenanceStatus, "verified", "unchanged line below slidable block verifies as original");
  assertDecided(fDupDel, "round:1", "surviving duplicate line after deleting one identical copy");
  assert.equal(fDupDelBelow.provenanceStatus, "verified", "distinct line below duplicate deletion verifies as original");
  assertDecided(fDupReplace, "round:1", "line adjacent to replacement deleting an identical line");
  assert.equal(fDupReplaceBelow.provenanceStatus, "verified", "distinct line below ambiguous replacement verifies as original");
}

// 3. Archived replay with --repo-root pointing to a repo that lacks the archived
//    commits (e.g. dev-flow-stats --verification-only): direct unshifted ledger
//    attribution still verifies, while shifted lines, missing ledgers, partial
//    commit presence, and real-repo ledger conflicts stay fail-closed.
{
  const { dir, commit } = createRepo("archived-replay-fallback");
  const realH1 = commit({ "src/file.js": Array.from({ length: 12 }, (_, i) => `line_${i + 1}();`).join("\n") + "\n" }, "feat: initial");
  const realH2 = commit({ "src/other.js": "other();\n" }, "fix: unrelated file");
  const archivedH1 = "1".repeat(40);
  const archivedH2 = "2".repeat(40);

  const directLedger = [{ round: 1, path: "src/file.js", added_lines: [10], deleted_lines: [10], renamed_from: null }];
  const fArchivedDirect = { id: "c-r2-arch-1", round: 2, reviewedHead: archivedH2, path: "src/file.js", line: 10, provenance: "round:1", fingerprint: "new" };
  const fArchivedUntouched = { id: "c-r2-arch-2", round: 2, reviewedHead: archivedH2, path: "src/other.js", line: 5, provenance: "original", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: archivedH1, findings: [] },
      { round: 2, status: "complete", reviewedHead: archivedH2, findings: [fArchivedDirect, fArchivedUntouched] },
    ],
    directLedger,
    { repoRoot: dir },
  );
  assert.equal(fArchivedDirect.provenanceStatus, "verified", "archived replay without commits preserves direct ledger-backed round:1 attribution");
  assert.equal(fArchivedDirect.verifiedProvenance, "round:1");
  assert.equal(fArchivedUntouched.provenanceStatus, "verified", "archived replay without commits preserves direct untouched-file original attribution");
  assert.equal(fArchivedUntouched.verifiedProvenance, "original");

  // Stage isolation: absent ledger (null) stays unverified even with --repo-root.
  const fArchivedNoLedger = { id: "c-r2-arch-3", round: 2, reviewedHead: archivedH2, path: "src/file.js", line: 10, provenance: "round:1", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: archivedH1, findings: [] },
      { round: 2, status: "complete", reviewedHead: archivedH2, findings: [fArchivedNoLedger] },
    ],
    null,
    { repoRoot: dir },
  );
  assert.equal(fArchivedNoLedger.provenanceStatus, "unverified", "stage without its own ledger must stay unverified");

  // Shifted line in archived replay without commits cannot be proven -> stays unverified.
  const shiftedLedger = [{ round: 1, path: "src/file.js", added_lines: [1, 2], deleted_lines: [], renamed_from: null }];
  const fArchivedShifted = { id: "c-r2-arch-4", round: 2, reviewedHead: archivedH2, path: "src/file.js", line: 10, provenance: "original", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: archivedH1, findings: [] },
      { round: 2, status: "complete", reviewedHead: archivedH2, findings: [fArchivedShifted] },
    ],
    shiftedLedger,
    { repoRoot: dir },
  );
  assert.equal(fArchivedShifted.provenanceStatus, "unverified", "shifted line in archived replay without commits must stay unverified");

  // Partial commit presence (h1 exists in repoRoot, h2 absent) fails closed even on direct line match.
  const fPartialCommits = { id: "c-r2-arch-5", round: 2, reviewedHead: archivedH2, path: "src/file.js", line: 10, provenance: "round:1", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: realH1, findings: [] },
      { round: 2, status: "complete", reviewedHead: archivedH2, findings: [fPartialCommits] },
    ],
    directLedger,
    { repoRoot: dir },
  );
  assert.equal(fPartialCommits.provenanceStatus, "unverified", "partial commit presence must fail closed instead of falling back to ledger");

  // Real commits present in repoRoot, but ledger conflicts (claims src/file.js line 10 changed when Git only touched src/other.js).
  const fDirectConflict = { id: "c-r2-arch-6", round: 2, reviewedHead: realH2, path: "src/file.js", line: 10, provenance: "round:1", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: realH1, findings: [] },
      { round: 2, status: "complete", reviewedHead: realH2, findings: [fDirectConflict] },
    ],
    directLedger,
    { repoRoot: dir },
  );
  assert.equal(fDirectConflict.provenanceStatus, "unverified", "real commits contradicting direct ledger entry must fail closed");

  // Missing round 1 row (leaving only round 2) must fail closed, never fall back to ledger.
  const fMissingRow = { id: "c-r2-arch-7", round: 2, reviewedHead: archivedH2, path: "src/file.js", line: 10, provenance: "round:1", fingerprint: "new" };
  applyVerification(
    [{ round: 2, status: "complete", reviewedHead: archivedH2, findings: [fMissingRow] }],
    directLedger,
    { repoRoot: dir },
  );
  assert.equal(fMissingRow.provenanceStatus, "unverified", "missing round 1 row must fail closed instead of falling back to ledger");

  // Non-commit object SHAs (real blob or tree in repoRoot) must fail closed, never read as absent.
  const realBlob = execFileSync("git", ["rev-parse", `${realH1}:src/file.js`], { cwd: dir, env: gitEnv, encoding: "utf8" }).trim();
  const realTree = execFileSync("git", ["rev-parse", `${realH1}^{tree}`], { cwd: dir, env: gitEnv, encoding: "utf8" }).trim();
  for (const [label, nonCommitSha] of [["blob", realBlob], ["tree", realTree]]) {
    const fNonCommit = { id: `c-r2-noncommit-${label}`, round: 2, reviewedHead: archivedH2, path: "src/file.js", line: 10, provenance: "round:1", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: nonCommitSha, findings: [] },
        { round: 2, status: "complete", reviewedHead: archivedH2, findings: [fNonCommit] },
      ],
      directLedger,
      { repoRoot: dir },
    );
    assert.equal(fNonCommit.provenanceStatus, "unverified", `real ${label} SHA must fail closed instead of falling back to ledger`);
  }

  // Lookup error (non-git / unreadable --repo-root) must fail closed, never read as absent.
  const nonGitDir = path.join(baseTmp, "not-a-git-repo");
  mkdirSync(nonGitDir, { recursive: true });
  const fLookupErr = { id: "c-r2-arch-8", round: 2, reviewedHead: archivedH2, path: "src/file.js", line: 10, provenance: "round:1", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: archivedH1, findings: [] },
      { round: 2, status: "complete", reviewedHead: archivedH2, findings: [fLookupErr] },
    ],
    directLedger,
    { repoRoot: nonGitDir },
  );
  assert.equal(fLookupErr.provenanceStatus, "unverified", "git lookup failure on unreadable --repo-root must fail closed");
}

// 4. Ambiguous alternative optimal alignments (challenge-r1-codex-adversarial-1):
//    both copies of an ambiguously aligned line — whether inside or outside a
//    diff hunk, across insertion, deletion, replacement, and swaps — must take
//    the round of that edit, while distinct controls, anchored duplicates, prior fix
//    attributions, and bounded-budget large files continue to verify.
{
  const { dir, commit, ledgerBetween } = createRepo("alternative-alignment-ambiguity");

  // 4a. Confirmed finding exact three-commit fixture:
  //     H/dup/T -> H/before/dup/between/dup/after/T -> prefix/H/before/dup/between/dup/after/T
  const h1 = commit(
    {
      "src/confirmed.js": ["H", "dup", "T"].join("\n") + "\n",
      "src/asym-ins.js": ["H", "dup", "T"].join("\n") + "\n",
      "src/lead-dup.js": ["dup", "T"].join("\n") + "\n",
      "src/trail-dup.js": ["H", "dup"].join("\n") + "\n",
      "src/del-dup.js": ["H", "dup", "mid_del", "dup", "T"].join("\n") + "\n",
      "src/rep-add.js": ["H", "old1", "dup", "old2", "T"].join("\n") + "\n",
      "src/rep-del.js": ["H", "old1", "dup", "old2", "dup", "old3", "T"].join("\n") + "\n",
      "src/swap.js": ["H", "A", "B", "T"].join("\n") + "\n",
      "src/anchored-dup.js": ["H", "dup", "anchor", "T"].join("\n") + "\n",
      "src/multi-fix.js": ["H", "T"].join("\n") + "\n",
    },
    "feat: initial alignment ambiguity fixtures",
  );
  const h2 = commit(
    {
      "src/confirmed.js": ["H", "before", "dup", "between", "dup", "after", "T"].join("\n") + "\n",
      "src/asym-ins.js": ["H", "dup", "between", "dup", "after", "T"].join("\n") + "\n",
      "src/lead-dup.js": ["dup", "between", "dup", "T"].join("\n") + "\n",
      "src/trail-dup.js": ["H", "dup", "between", "dup"].join("\n") + "\n",
      "src/del-dup.js": ["H", "dup", "T"].join("\n") + "\n",
      "src/rep-add.js": ["H", "new1", "dup", "new2", "dup", "new3", "T"].join("\n") + "\n",
      "src/rep-del.js": ["H", "new1", "dup", "new2", "T"].join("\n") + "\n",
      "src/swap.js": ["H", "B", "A", "T"].join("\n") + "\n",
      "src/anchored-dup.js": ["H", "dup", "anchor", "dup", "T"].join("\n") + "\n",
      "src/multi-fix.js": ["H", "fix_dup", "anchor", "T"].join("\n") + "\n",
    },
    "fix: round 1 edits across insertion, deletion, replacement, and swap",
  );
  const h3 = commit(
    {
      "src/confirmed.js": ["prefix", "H", "before", "dup", "between", "dup", "after", "T"].join("\n") + "\n",
      "src/multi-fix.js": ["prefix", "H", "before", "fix_dup", "between", "fix_dup", "after", "anchor", "T"].join("\n") + "\n",
    },
    "fix: round 2 unique prefix and duplicated prior fix",
  );
  const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];

  // Round 3 confirmed fixture: both dup copies (lines 4 and 6) take round 1 under either claim.
  const fConfR3Dup1Orig = { id: "c-r3-cf-1", round: 3, reviewedHead: h3, path: "src/confirmed.js", line: 4, provenance: "original", fingerprint: "new" };
  const fConfR3Dup1R1 = { id: "c-r3-cf-2", round: 3, reviewedHead: h3, path: "src/confirmed.js", line: 4, provenance: "round:1", fingerprint: "new" };
  const fConfR3Dup2Orig = { id: "c-r3-cf-3", round: 3, reviewedHead: h3, path: "src/confirmed.js", line: 6, provenance: "original", fingerprint: "new" };
  const fConfR3Dup2R1 = { id: "c-r3-cf-4", round: 3, reviewedHead: h3, path: "src/confirmed.js", line: 6, provenance: "round:1", fingerprint: "new" };
  const fConfR3Between = { id: "c-r3-cf-5", round: 3, reviewedHead: h3, path: "src/confirmed.js", line: 5, provenance: "original", fingerprint: "new" };
  const fConfR3Tail = { id: "c-r3-cf-6", round: 3, reviewedHead: h3, path: "src/confirmed.js", line: 8, provenance: "round:1", fingerprint: "new" };

  // Round 2 checks across all ambiguity shapes and controls.
  const fConfR2Dup1 = { id: "c-r2-cf-1", round: 2, reviewedHead: h2, path: "src/confirmed.js", line: 3, provenance: "original", fingerprint: "new" };
  const fConfR2Dup2 = { id: "c-r2-cf-2", round: 2, reviewedHead: h2, path: "src/confirmed.js", line: 5, provenance: "round:1", fingerprint: "new" };
  const fAsymDup1 = { id: "c-r2-as-1", round: 2, reviewedHead: h2, path: "src/asym-ins.js", line: 2, provenance: "original", fingerprint: "new" };
  const fAsymDup2 = { id: "c-r2-as-2", round: 2, reviewedHead: h2, path: "src/asym-ins.js", line: 4, provenance: "round:1", fingerprint: "new" };
  const fAsymBetween = { id: "c-r2-as-3", round: 2, reviewedHead: h2, path: "src/asym-ins.js", line: 3, provenance: "round:1", fingerprint: "new" };
  const fAsymTail = { id: "c-r2-as-4", round: 2, reviewedHead: h2, path: "src/asym-ins.js", line: 6, provenance: "original", fingerprint: "new" };
  const fLeadDup1 = { id: "c-r2-ld-1", round: 2, reviewedHead: h2, path: "src/lead-dup.js", line: 1, provenance: "original", fingerprint: "new" };
  const fLeadDup2 = { id: "c-r2-ld-2", round: 2, reviewedHead: h2, path: "src/lead-dup.js", line: 3, provenance: "round:1", fingerprint: "new" };
  const fLeadTail = { id: "c-r2-ld-3", round: 2, reviewedHead: h2, path: "src/lead-dup.js", line: 4, provenance: "original", fingerprint: "new" };
  const fTrailDup1 = { id: "c-r2-tr-1", round: 2, reviewedHead: h2, path: "src/trail-dup.js", line: 2, provenance: "original", fingerprint: "new" };
  const fTrailDup2 = { id: "c-r2-tr-2", round: 2, reviewedHead: h2, path: "src/trail-dup.js", line: 4, provenance: "round:1", fingerprint: "new" };
  const fTrailHead = { id: "c-r2-tr-3", round: 2, reviewedHead: h2, path: "src/trail-dup.js", line: 1, provenance: "original", fingerprint: "new" };
  const fDelDup = { id: "c-r2-dd-1", round: 2, reviewedHead: h2, path: "src/del-dup.js", line: 2, provenance: "original", fingerprint: "new" };
  const fDelTail = { id: "c-r2-dd-2", round: 2, reviewedHead: h2, path: "src/del-dup.js", line: 3, provenance: "original", fingerprint: "new" };
  const fRepAddDup1 = { id: "c-r2-ra-1", round: 2, reviewedHead: h2, path: "src/rep-add.js", line: 3, provenance: "original", fingerprint: "new" };
  const fRepAddDup2 = { id: "c-r2-ra-2", round: 2, reviewedHead: h2, path: "src/rep-add.js", line: 5, provenance: "round:1", fingerprint: "new" };
  const fRepAddNew2 = { id: "c-r2-ra-3", round: 2, reviewedHead: h2, path: "src/rep-add.js", line: 4, provenance: "round:1", fingerprint: "new" };
  const fRepAddTail = { id: "c-r2-ra-4", round: 2, reviewedHead: h2, path: "src/rep-add.js", line: 7, provenance: "original", fingerprint: "new" };
  const fRepDelDup = { id: "c-r2-rd-1", round: 2, reviewedHead: h2, path: "src/rep-del.js", line: 3, provenance: "original", fingerprint: "new" };
  const fRepDelNew2 = { id: "c-r2-rd-2", round: 2, reviewedHead: h2, path: "src/rep-del.js", line: 4, provenance: "round:1", fingerprint: "new" };
  const fRepDelTail = { id: "c-r2-rd-3", round: 2, reviewedHead: h2, path: "src/rep-del.js", line: 5, provenance: "original", fingerprint: "new" };
  const fSwapB = { id: "c-r2-sw-1", round: 2, reviewedHead: h2, path: "src/swap.js", line: 2, provenance: "original", fingerprint: "new" };
  const fSwapA = { id: "c-r2-sw-2", round: 2, reviewedHead: h2, path: "src/swap.js", line: 3, provenance: "round:1", fingerprint: "new" };
  const fSwapTail = { id: "c-r2-sw-3", round: 2, reviewedHead: h2, path: "src/swap.js", line: 4, provenance: "original", fingerprint: "new" };
  const fAncOrigDup = { id: "c-r2-an-1", round: 2, reviewedHead: h2, path: "src/anchored-dup.js", line: 2, provenance: "original", fingerprint: "new" };
  const fAncNewDup = { id: "c-r2-an-2", round: 2, reviewedHead: h2, path: "src/anchored-dup.js", line: 4, provenance: "round:1", fingerprint: "new" };

  // Multi-round: prior fix duplicated ambiguously in round 2 alongside preserved round-1 fix.
  const fMultiDup1 = { id: "c-r3-mf-1", round: 3, reviewedHead: h3, path: "src/multi-fix.js", line: 4, provenance: "round:1", fingerprint: "new" };
  const fMultiDup2 = { id: "c-r3-mf-2", round: 3, reviewedHead: h3, path: "src/multi-fix.js", line: 6, provenance: "round:2", fingerprint: "new" };
  const fMultiBetween = { id: "c-r3-mf-3", round: 3, reviewedHead: h3, path: "src/multi-fix.js", line: 5, provenance: "round:2", fingerprint: "new" };
  const fMultiAnchor = { id: "c-r3-mf-4", round: 3, reviewedHead: h3, path: "src/multi-fix.js", line: 8, provenance: "round:1", fingerprint: "new" };
  const fMultiTail = { id: "c-r3-mf-5", round: 3, reviewedHead: h3, path: "src/multi-fix.js", line: 9, provenance: "original", fingerprint: "new" };

  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: h1, findings: [] },
      {
        round: 2,
        status: "complete",
        reviewedHead: h2,
        findings: [
          fConfR2Dup1, fConfR2Dup2,
          fAsymDup1, fAsymDup2, fAsymBetween, fAsymTail,
          fLeadDup1, fLeadDup2, fLeadTail,
          fTrailDup1, fTrailDup2, fTrailHead,
          fDelDup, fDelTail,
          fRepAddDup1, fRepAddDup2, fRepAddNew2, fRepAddTail,
          fRepDelDup, fRepDelNew2, fRepDelTail,
          fSwapB, fSwapA, fSwapTail,
          fAncOrigDup, fAncNewDup,
        ],
      },
      {
        round: 3,
        status: "complete",
        reviewedHead: h3,
        findings: [
          fConfR3Dup1Orig, fConfR3Dup1R1, fConfR3Dup2Orig, fConfR3Dup2R1, fConfR3Between, fConfR3Tail,
          fMultiDup1, fMultiDup2, fMultiBetween, fMultiAnchor, fMultiTail,
        ],
      },
    ],
    ledger,
    { repoRoot: dir },
  );

  // Confirmed example: both copies take the round of the edit; distinct controls verify/correct.
  assertDecided(fConfR3Dup1Orig, "round:1", "confirmed fixture line 4 (original claim)");
  assertDecided(fConfR3Dup1R1, "round:1", "confirmed fixture line 4 (round:1 claim)");
  assertDecided(fConfR3Dup2Orig, "round:1", "confirmed fixture line 6 (original claim)");
  assertDecided(fConfR3Dup2R1, "round:1", "confirmed fixture line 6 (round:1 claim)");
  assert.equal(fConfR3Between.provenanceStatus, "corrected", "confirmed fixture distinct new line 5 must correct to round:1");
  assert.equal(fConfR3Between.verifiedProvenance, "round:1");
  assert.equal(fConfR3Tail.provenanceStatus, "corrected", "confirmed fixture distinct original line 8 must correct to original");
  assert.equal(fConfR3Tail.verifiedProvenance, "original");
  assertDecided(fConfR2Dup1, "round:1", "confirmed fixture round 2 line 3");
  assertDecided(fConfR2Dup2, "round:1", "confirmed fixture round 2 line 5");

  // Asymmetric insertion, leading/trailing duplicates.
  assertDecided(fAsymDup1, "round:1", "asymmetric insertion outside-hunk copy");
  assertDecided(fAsymDup2, "round:1", "asymmetric insertion inside-hunk copy");
  assert.equal(fAsymBetween.provenanceStatus, "verified");
  assert.equal(fAsymBetween.verifiedProvenance, "round:1");
  assert.equal(fAsymTail.provenanceStatus, "verified");
  assert.equal(fAsymTail.verifiedProvenance, "original");
  assertDecided(fLeadDup1, "round:1", "leading duplicate copy 1 must not be stripped as unique prefix");
  assertDecided(fLeadDup2, "round:1", "leading duplicate copy 2");
  assert.equal(fLeadTail.provenanceStatus, "verified");
  assertDecided(fTrailDup1, "round:1", "trailing duplicate copy 1");
  assertDecided(fTrailDup2, "round:1", "trailing duplicate copy 2 must not be stripped as unique suffix");
  assert.equal(fTrailHead.provenanceStatus, "verified");

  // Deletion and replacement ambiguity inside and outside hunks.
  assertDecided(fDelDup, "round:1", "surviving copy after deleting duplicate separated by mid_del");
  assert.equal(fDelTail.provenanceStatus, "verified");
  assertDecided(fRepAddDup1, "round:1", "replacement copy 1");
  assertDecided(fRepAddDup2, "round:1", "replacement copy 2 inside hunk");
  assert.equal(fRepAddNew2.provenanceStatus, "verified");
  assert.equal(fRepAddTail.provenanceStatus, "verified");
  assertDecided(fRepDelDup, "round:1", "replacement surviving one of two prior duplicates");
  assert.equal(fRepDelNew2.provenanceStatus, "verified");
  assert.equal(fRepDelTail.provenanceStatus, "verified");

  // Swap ambiguity.
  assertDecided(fSwapB, "round:1", "swapped line B has equal-cost alternative origin");
  assertDecided(fSwapA, "round:1", "swapped line A has equal-cost alternative origin");
  assert.equal(fSwapTail.provenanceStatus, "verified");

  // Unambiguous duplicate separated by unchanged anchor.
  assert.equal(fAncOrigDup.provenanceStatus, "verified", "anchored original duplicate must still verify");
  assert.equal(fAncOrigDup.verifiedProvenance, "original");
  assert.equal(fAncNewDup.provenanceStatus, "verified", "anchored newly added duplicate must still verify");
  assert.equal(fAncNewDup.verifiedProvenance, "round:1");

  // Multi-round prior fix preserved while duplicated prior fix takes the later round.
  assertDecided(fMultiDup1, "round:2", "ambiguous duplicate 1 of round-1 fix");
  assertDecided(fMultiDup2, "round:2", "ambiguous duplicate 2 of round-1 fix");
  assert.equal(fMultiBetween.provenanceStatus, "verified");
  assert.equal(fMultiBetween.verifiedProvenance, "round:2");
  assert.equal(fMultiAnchor.provenanceStatus, "verified", "unambiguous shifted round-1 fix must preserve round:1 attribution");
  assert.equal(fMultiAnchor.verifiedProvenance, "round:1");
  assert.equal(fMultiTail.provenanceStatus, "verified");
  assert.equal(fMultiTail.verifiedProvenance, "original");

  // 4b. Bounded runtime/memory: large file with small localized edit verifies;
  //     wide chaotic diff exceeding alignment DP cell budget fails closed cleanly.
  const largeBase = Array.from({ length: 4000 }, (_, i) => `row_${i + 1}();`);
  const wideA = Array.from({ length: 2200 }, (_, i) => (i % 2 === 0 ? "dup" : `old_${i}();`));
  const wideB = Array.from({ length: 2200 }, (_, i) => (i % 2 === 0 ? "dup" : `new_${i}();`));
  const hLarge1 = commit(
    {
      "src/large-local.js": `${largeBase.join("\n")}\n`,
      "src/wide-budget.js": `${wideA.join("\n")}\n`,
    },
    "feat: large bounded-budget fixtures",
  );
  const hLarge2 = commit(
    {
      "src/large-local.js": ["hdr_1();", "hdr_2();", ...largeBase].join("\n") + "\n",
      "src/wide-budget.js": `${wideB.join("\n")}\n`,
    },
    "fix: localized shift and wide chaotic rewrite",
  );
  const largeLedger = ledgerBetween(1, hLarge1, hLarge2);
  const fLargeShift = { id: "c-r2-lg-1", round: 2, reviewedHead: hLarge2, path: "src/large-local.js", line: 3502, provenance: "original", fingerprint: "new" };
  const fWideBudget = { id: "c-r2-lg-2", round: 2, reviewedHead: hLarge2, path: "src/wide-budget.js", line: 1100, provenance: "round:1", fingerprint: "new" };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: hLarge1, findings: [] },
      { round: 2, status: "complete", reviewedHead: hLarge2, findings: [fLargeShift, fWideBudget] },
    ],
    largeLedger,
    { repoRoot: dir },
  );
  assert.equal(fLargeShift.provenanceStatus, "verified", "large file with small localized shift must verify within budget");
  assert.equal(fLargeShift.verifiedProvenance, "original");
  assertDecided(fWideBudget, "round:1", "wide diff exceeding alignment DP budget");
  assert.match(fWideBudget.provenanceReason, /changed too much of the file to trace line 1100/);
}

// 5. Ambiguous rename sources (P1 at line 1732): competing deleted or renamed
//    sources make Git -M's choice non-unique and must take the round of the rename
//    in both orientations, while unambiguous renames alongside unrelated
//    deletions or unrelated renames continue to verify.
{
  const sharedBody = Array.from({ length: 12 }, (_, i) => `shared_${i + 1}();`);

  // 5a. Identical a.js and b.js consolidated into c.js with unique prefix
  //     insertion: both orientations (a original / b r1 vs b original / a r1)
  //     must take round 2 regardless of the asserted provenance.
  for (const [label, origPath, r1Path] of [
    ["a-orig-b-r1", "src/a.js", "src/b.js"],
    ["b-orig-a-r1", "src/b.js", "src/a.js"],
  ]) {
    const { dir, commit, ledgerBetween } = createRepo(`rename-consolidate-${label}`);
    const h1 = commit({ [origPath]: `${sharedBody.join("\n")}\n` }, "feat: original file");
    const h2 = commit({ [r1Path]: `${sharedBody.join("\n")}\n` }, "fix: round 1 adds identical twin");
    const h3 = commit(
      {
        "src/a.js": null,
        "src/b.js": null,
        "src/c.js": ["r2_unique_prefix();", ...sharedBody].join("\n") + "\n",
      },
      "fix: round 2 consolidates twins into c.js",
    );
    const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];
    const fOrig = { id: `c-r3-rc-${label}-1`, round: 3, reviewedHead: h3, path: "src/c.js", line: 11, provenance: "original", fingerprint: "new" };
    const fR1 = { id: `c-r3-rc-${label}-2`, round: 3, reviewedHead: h3, path: "src/c.js", line: 11, provenance: "round:1", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [] },
        { round: 3, status: "complete", reviewedHead: h3, findings: [fOrig, fR1] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assertDecided(fOrig, "round:2", `${label}: consolidated rename claiming original`);
    assertDecided(fR1, "round:2", `${label}: consolidated rename claiming round:1`);
  }

  // 5b. Competing RENAMED identical sources (a.js -> c.js, b.js -> d.js):
  //     neither source is D, yet both destinations have indistinguishable sources.
  {
    const { dir, commit, ledgerBetween } = createRepo("rename-competing-renamed");
    const h1 = commit({ "src/a.js": `${sharedBody.join("\n")}\n` }, "feat: original a.js");
    const h2 = commit({ "src/b.js": `${sharedBody.join("\n")}\n` }, "fix: round 1 adds identical b.js");
    const h3 = commit(
      {
        "src/a.js": null,
        "src/b.js": null,
        "src/c.js": ["r2_prefix_c();", ...sharedBody].join("\n") + "\n",
        "src/d.js": ["r2_prefix_d();", ...sharedBody].join("\n") + "\n",
      },
      "fix: round 2 renames both twins with distinct prefixes",
    );
    const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];
    const fC = { id: "c-r3-rr-1", round: 3, reviewedHead: h3, path: "src/c.js", line: 11, provenance: "original", fingerprint: "new" };
    const fD = { id: "c-r3-rr-2", round: 3, reviewedHead: h3, path: "src/d.js", line: 11, provenance: "round:1", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [] },
        { round: 3, status: "complete", reviewedHead: h3, findings: [fC, fD] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assertDecided(fC, "round:2", "rename with competing renamed twin c.js");
    assertDecided(fD, "round:2", "rename with competing renamed twin d.js");
  }

  // 5c. Competing near-identical deleted source (different OID, high similarity).
  {
    const { dir, commit, ledgerBetween } = createRepo("rename-near-identical");
    const h1 = commit({ "src/a.js": [...sharedBody.slice(0, 11), "tag_a();"].join("\n") + "\n" }, "feat: original a.js");
    const h2 = commit({ "src/b.js": [...sharedBody.slice(0, 11), "tag_b();"].join("\n") + "\n" }, "fix: round 1 adds near-twin b.js");
    const h3 = commit(
      {
        "src/a.js": null,
        "src/b.js": null,
        "src/c.js": ["r2_prefix();", ...sharedBody.slice(0, 11), "tag_c();"].join("\n") + "\n",
      },
      "fix: round 2 consolidates near-twins into c.js",
    );
    const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];
    const fNear = { id: "c-r3-rn-1", round: 3, reviewedHead: h3, path: "src/c.js", line: 11, provenance: "original", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [] },
        { round: 3, status: "complete", reviewedHead: h3, findings: [fNear] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assertDecided(fNear, "round:2", "rename with near-identical competing deleted source");
  }

  // 5d. Positive controls: unambiguous rename alongside an unrelated deletion,
  //     and two unrelated renames in the same commit, continue to verify.
  {
    const { dir, commit, ledgerBetween } = createRepo("rename-positive-controls");
    const keepLines = Array.from({ length: 12 }, (_, i) => `keep_module_${i + 1}();`);
    const unrelatedLines = Array.from({ length: 12 }, (_, i) => `unrelated_dead_${i + 1}();`);
    const otherLines = Array.from({ length: 12 }, (_, i) => `other_module_${i + 1}();`);
    const h1 = commit(
      {
        "src/keep.js": `${keepLines.join("\n")}\n`,
        "src/unrelated.js": `${unrelatedLines.join("\n")}\n`,
        "src/other.js": `${otherLines.join("\n")}\n`,
      },
      "feat: distinct modules",
    );
    const h2 = commit(
      {
        "src/keep.js": null,
        "src/kept.js": ["r1_keep_hdr_1();", "r1_keep_hdr_2();", ...keepLines].join("\n") + "\n",
        "src/unrelated.js": null,
        "src/other.js": null,
        "src/other-v2.js": ["r1_other_hdr();", ...otherLines].join("\n") + "\n",
      },
      "fix: unambiguous renames plus unrelated deletion",
    );
    const ledger = ledgerBetween(1, h1, h2);
    const fKeptOrig = { id: "c-r2-rp-1", round: 2, reviewedHead: h2, path: "src/kept.js", line: 12, provenance: "original", fingerprint: "new" };
    const fKeptWrong = { id: "c-r2-rp-2", round: 2, reviewedHead: h2, path: "src/kept.js", line: 12, provenance: "round:1", fingerprint: "new" };
    const fOtherOrig = { id: "c-r2-rp-3", round: 2, reviewedHead: h2, path: "src/other-v2.js", line: 11, provenance: "original", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [fKeptOrig, fKeptWrong, fOtherOrig] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assert.equal(fKeptOrig.provenanceStatus, "verified", "unambiguous rename alongside unrelated deletion must verify");
    assert.equal(fKeptOrig.verifiedProvenance, "original");
    assert.equal(fKeptWrong.provenanceStatus, "corrected", "wrong round:1 claim on unambiguous rename alongside unrelated deletion must correct");
    assert.equal(fKeptWrong.verifiedProvenance, "original");
    assert.equal(fOtherOrig.provenanceStatus, "verified", "unrelated concurrent rename must verify");
    assert.equal(fOtherOrig.verifiedProvenance, "original");
  }

  // 5e. Excess competing candidate count (> MAX_RENAME_CANDIDATES) fails closed.
  {
    const { dir, commit, ledgerBetween } = createRepo("rename-excess-candidates");
    const keepLines = Array.from({ length: 12 }, (_, i) => `keep_excess_${i + 1}();`);
    const initFiles = { "src/keep.js": `${keepLines.join("\n")}\n` };
    const nextFiles = {
      "src/keep.js": null,
      "src/kept.js": ["r1_hdr();", ...keepLines].join("\n") + "\n",
    };
    for (let i = 1; i <= 65; i++) {
      const p = `src/dead-${String(i).padStart(2, "0")}.js`;
      initFiles[p] = `dead_file_${i}();\n`;
      nextFiles[p] = null;
    }
    const h1 = commit(initFiles, "feat: keep file plus 65 unrelated files");
    const h2 = commit(nextFiles, "fix: rename keep and delete 65 files");
    const ledger = ledgerBetween(1, h1, h2);
    const fExcess = { id: "c-r2-rx-1", round: 2, reviewedHead: h2, path: "src/kept.js", line: 11, provenance: "original", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [fExcess] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assertDecided(fExcess, "round:1", "rename with excess candidate count");
    assert.match(fExcess.provenanceReason, /too many competing rename sources to compare/);
  }
}

// 6. Line budget enforcement before line-view allocation (P2 at line 1005):
//    MAX_ALIGN_LINES (100,000) includes any unterminated final line; files at
//    exact budget verify, while files over budget (current or prior, including
//    by a single unterminated final line) take the round that changed them.
{
  const { dir, commit, ledgerBetween } = createRepo("line-budget-boundary");
  const exactBase = Array.from({ length: 99_997 }, (_, i) => `e${i + 1}`);
  const overBase = Array.from({ length: 99_998 }, (_, i) => `o${i + 1}`);
  const priorOverBase = Array.from({ length: 100_000 }, (_, i) => `p${i + 1}`);

  const h1 = commit(
    {
      "src/exact-budget.js": `${exactBase.join("\n")}\ntail_exact`,
      "src/over-unterm.js": `${overBase.join("\n")}\ntail_over`,
      "src/over-prior.js": `${priorOverBase.join("\n")}\ntail_prior`,
      "src/over-huge.js": "\n".repeat(300_000),
    },
    "feat: line-budget boundary fixtures",
  );
  const h2 = commit(
    {
      // 2 inserted + 99,997 terminated + 1 unterminated = 100,000 lines (at budget).
      "src/exact-budget.js": `hdr_1\nhdr_2\n${exactBase.join("\n")}\ntail_exact`,
      // 2 inserted + 99,998 terminated + 1 unterminated = 100,001 lines (over via unterminated final line).
      "src/over-unterm.js": `hdr_1\nhdr_2\n${overBase.join("\n")}\ntail_over`,
      // Shrunk from 100,001 to 99,999 lines (prior commit is over budget).
      "src/over-prior.js": `${priorOverBase.slice(2).join("\n")}\ntail_prior`,
      // 300,001 lines (far over budget).
      "src/over-huge.js": `hdr_1\n${"\n".repeat(300_000)}`,
    },
    "fix: shift across line-budget boundary",
  );
  const ledger = ledgerBetween(1, h1, h2);

  const fExactTail = { id: "c-r2-lb-1", round: 2, reviewedHead: h2, path: "src/exact-budget.js", line: 100_000, provenance: "original", fingerprint: "new" };
  const fOverUntermTail = { id: "c-r2-lb-2", round: 2, reviewedHead: h2, path: "src/over-unterm.js", line: 100_001, provenance: "original", fingerprint: "new" };
  const fOverUntermHdr = { id: "c-r2-lb-3", round: 2, reviewedHead: h2, path: "src/over-unterm.js", line: 1, provenance: "round:1", fingerprint: "new" };
  const fOverPrior = { id: "c-r2-lb-4", round: 2, reviewedHead: h2, path: "src/over-prior.js", line: 99_999, provenance: "original", fingerprint: "new" };
  const fOverHuge = { id: "c-r2-lb-5", round: 2, reviewedHead: h2, path: "src/over-huge.js", line: 1, provenance: "round:1", fingerprint: "new" };

  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: h1, findings: [] },
      { round: 2, status: "complete", reviewedHead: h2, findings: [fExactTail, fOverUntermTail, fOverUntermHdr, fOverPrior, fOverHuge] },
    ],
    ledger,
    { repoRoot: dir },
  );

  assert.equal(fExactTail.provenanceStatus, "verified", "file at exact MAX_ALIGN_LINES with unterminated final line must verify");
  assert.equal(fExactTail.verifiedProvenance, "original");
  assertDecided(fOverUntermTail, "round:1", "file exceeding MAX_ALIGN_LINES via unterminated final line");
  assertDecided(fOverUntermHdr, "round:1", "over-budget file on a direct round-1 added line");
  assertDecided(fOverPrior, "round:1", "prior blob exceeding MAX_ALIGN_LINES via unterminated final line");
  assertDecided(fOverHuge, "round:1", "huge over-budget file");
  assert.match(fOverHuge.provenanceReason, /has more than 100000 lines/);
  assert.match(fOverPrior.provenanceReason, /before that fix "src\/over-prior\.js" has more than 100000 lines/);

  // A ledger with other line numbers for the prior file still decides nothing.
  const fPriorConflict = { ...fOverPrior, id: "c-r2-lb-6", provenanceReason: undefined };
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: h1, findings: [] },
      { round: 2, status: "complete", reviewedHead: h2, findings: [fPriorConflict] },
    ],
    ledger.map((e) => (e.path === "src/over-prior.js" ? { ...e, deleted_lines: [1, 3] } : e)),
    { repoRoot: dir },
  );
  assert.equal(fPriorConflict.provenanceStatus, "unverified", "over-budget prior file with a conflicting ledger");
}

// 7. Incomplete rename analysis (P2 at dev-flow-exit.mjs:1268):
//    When diff.renameLimit causes `git diff -M` to skip exhaustive/inexact
//    rename detection, Git exits 0 with D/A records and warns on stderr.
//    Mechanical attribution must fail closed as unverified instead of treating
//    a surviving original line (even after a later prefix edit) as round:1.
//    Positive control: the identical four edited renames and later prefix edit
//    verify/correct accurately when rename detection completes within a
//    bounded renameLimit.
{
  const buildFourEditedRenames = (name, renameLimit) => {
    const { dir, git, commit, ledgerBetween } = createRepo(name);
    git("config", "diff.renameLimit", String(renameLimit));
    const initFiles = {};
    const renamedFiles = {};
    for (let i = 1; i <= 4; i++) {
      const body = Array.from({ length: 12 }, (_, k) => `mod${i}_orig_${k + 1}();`);
      initFiles[`src/old-${i}.js`] = `${body.join("\n")}\n`;
      renamedFiles[`src/old-${i}.js`] = null;
      renamedFiles[`src/new-${i}.js`] = [`mod${i}_r1_edit();`, ...body].join("\n") + "\n";
    }
    const h1 = commit(initFiles, "feat: four distinct original modules");
    const h2 = commit(renamedFiles, "fix: round 1 renames and edits all four modules");
    // Round 2: prefix edit on src/new-1.js shifts surviving mod1_orig_10()
    // from line 11 (in h2) to line 12 (in h3), and mod1_r1_edit() from 1 -> 2.
    const mod1Body = Array.from({ length: 12 }, (_, k) => `mod1_orig_${k + 1}();`);
    const h3 = commit(
      { "src/new-1.js": ["mod1_r2_prefix();", "mod1_r1_edit();", ...mod1Body].join("\n") + "\n" },
      "fix: round 2 prefix edit on first renamed module",
    );
    const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];
    return { dir, h1, h2, h3, ledger };
  };

  // 7a. Regression: diff.renameLimit=1 with four edited renames triggers Git's
  //     skipped-rename warning while exiting 0 with D/A; surviving original
  //     lines must stay unverified rather than being attributed to round:1.
  {
    const { dir, h1, h2, h3, ledger } = buildFourEditedRenames("rename-limit-incomplete", 1);
    const probe = spawnSync(
      "git",
      ["-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-color", "--no-textconv", "-M", "--name-status", "-z", h1, h2],
      { cwd: dir, env: { ...gitEnv, LC_ALL: "C" }, encoding: "utf8" },
    );
    assert.equal(probe.status, 0, "fixture precondition: git diff must exit 0 even when rename detection is skipped");
    assert.match(probe.stderr, /rename detection was skipped/i, "fixture precondition: git diff must warn that rename detection was skipped");
    assert.ok(
      !probe.stdout.split("\0").some((tok, idx) => idx % 2 === 0 && /^R/.test(tok)),
      "fixture precondition: git diff must report D/A rather than R",
    );

    const fR3OrigClaimR1 = { id: "c-r3-rl-1", round: 3, reviewedHead: h3, path: "src/new-1.js", line: 12, provenance: "round:1", fingerprint: "new" };
    const fR3OrigClaimOrig = { id: "c-r3-rl-2", round: 3, reviewedHead: h3, path: "src/new-1.js", line: 12, provenance: "original", fingerprint: "new" };
    const fR2OrigClaimR1 = { id: "c-r2-rl-1", round: 2, reviewedHead: h2, path: "src/new-1.js", line: 11, provenance: "round:1", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [fR2OrigClaimR1] },
        { round: 3, status: "complete", reviewedHead: h3, findings: [fR3OrigClaimR1, fR3OrigClaimOrig] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assert.equal(fR3OrigClaimR1.provenanceStatus, "unverified", "surviving original line after incomplete rename + prefix edit must not verify as round:1");
    assert.equal(fR3OrigClaimOrig.provenanceStatus, "unverified", "surviving original line after incomplete rename + prefix edit must not be corrected to round:1");
    assert.equal(fR2OrigClaimR1.provenanceStatus, "unverified", "round-2 finding across incomplete rename step must fail closed as unverified");
  }

  // 7b. Positive control: same four edited renames and later prefix edit with
  //     bounded diff.renameLimit=4 completes rename detection cleanly and
  //     attributes both surviving original lines and genuine round-1 edits.
  {
    const { dir, h1, h2, h3, ledger } = buildFourEditedRenames("rename-limit-complete", 4);
    const probe = spawnSync(
      "git",
      ["-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-color", "--no-textconv", "-M", "--name-status", "-z", h1, h2],
      { cwd: dir, env: { ...gitEnv, LC_ALL: "C" }, encoding: "utf8" },
    );
    assert.equal(probe.status, 0);
    assert.equal(probe.stderr, "", "bounded diff.renameLimit=4 must complete rename detection without warnings");

    const fR3OrigVerified = { id: "c-r3-rlp-1", round: 3, reviewedHead: h3, path: "src/new-1.js", line: 12, provenance: "original", fingerprint: "new" };
    const fR3OrigCorrected = { id: "c-r3-rlp-2", round: 3, reviewedHead: h3, path: "src/new-1.js", line: 12, provenance: "round:1", fingerprint: "new" };
    const fR3R1EditVerified = { id: "c-r3-rlp-3", round: 3, reviewedHead: h3, path: "src/new-1.js", line: 2, provenance: "round:1", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [] },
        { round: 3, status: "complete", reviewedHead: h3, findings: [fR3OrigVerified, fR3OrigCorrected, fR3R1EditVerified] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assert.equal(fR3OrigVerified.provenanceStatus, "verified", "positive control: surviving original line must verify as original");
    assert.equal(fR3OrigVerified.verifiedProvenance, "original");
    assert.equal(fR3OrigCorrected.provenanceStatus, "corrected", "positive control: wrong round:1 claim on surviving original line must correct to original");
    assert.equal(fR3OrigCorrected.verifiedProvenance, "original");
    assert.equal(fR3R1EditVerified.provenanceStatus, "verified", "positive control: shifted round-1 edit line must verify as round:1");
    assert.equal(fR3R1EditVerified.verifiedProvenance, "round:1");
  }
}

// 8. Split / duplicated rename destinations and addition provenance (P1 at
//    dev-flow-exit.mjs:1828): when a deleted source becomes two (or more)
//    exact or edited destinations, `git diff -M` silently pairs one as Rxxx
//    and leaves the other as A. Both sides must take the round of the split
//    regardless of filename or ordering, while unrelated additions coexisting
//    with unique renames continue to verify.
{
  const parseProbeStatus = (stdout) => {
    const toks = stdout.split("\0").filter((t) => t !== "");
    const recs = [];
    for (let i = 0; i < toks.length; ) {
      const status = toks[i];
      const hasPair = /^[RC]/.test(status);
      const source = toks[i + 1];
      const dest = hasPair ? toks[i + 2] : source;
      i += hasPair ? 3 : 2;
      recs.push({ status, source, dest });
    }
    return recs;
  };

  const baseBody = Array.from({ length: 24 }, (_, i) => `orig_body_${i + 1}();`);

  // 8a. Confirmed P1 exact shape: deleted a.js becomes two identical prefixed
  //     copies (R096 + A), later both prefixed again. Check both filename
  //     orderings so neither the R side nor the A side depends on sort order.
  for (const [label, pathOne, pathTwo] of [
    ["b-and-c", "src/b.js", "src/c.js"],
    ["z-and-0", "src/z.js", "src/0.js"],
  ]) {
    const { dir, commit, ledgerBetween } = createRepo(`split-identical-prefixed-${label}`);
    const h1 = commit({ "src/a.js": `${baseBody.join("\n")}\n` }, "feat: original a.js");
    const r1Copy = ["r1_shared_prefix();", ...baseBody].join("\n") + "\n";
    const h2 = commit(
      { "src/a.js": null, [pathOne]: r1Copy, [pathTwo]: r1Copy },
      "fix: round 1 splits a.js into two identical prefixed copies",
    );
    const probe = spawnSync(
      "git",
      ["-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-color", "--no-textconv", "-M", "--name-status", "-z", h1, h2],
      { cwd: dir, env: { ...gitEnv, LC_ALL: "C" }, encoding: "utf8" },
    );
    assert.equal(probe.status, 0);
    assert.equal(probe.stderr, "");
    const recs = parseProbeStatus(probe.stdout);
    const rRec = recs.find((r) => r.status.startsWith("R"));
    const aRec = recs.find((r) => r.status === "A");
    assert.ok(rRec && aRec, `${label}: fixture precondition expects one R and one A from git diff -M`);
    assert.deepEqual(new Set([rRec.dest, aRec.dest]), new Set([pathOne, pathTwo]));

    const r2Copy = `r2_prefix();\n${r1Copy}`;
    const h3 = commit(
      { [pathOne]: r2Copy, [pathTwo]: r2Copy },
      "fix: round 2 prefixes both split copies again",
    );
    const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];

    const fR2RenameOrig = { id: `c-r2-sp-${label}-1`, round: 2, reviewedHead: h2, path: rRec.dest, line: 12, provenance: "original", fingerprint: "new" };
    const fR2RenameR1 = { id: `c-r2-sp-${label}-2`, round: 2, reviewedHead: h2, path: rRec.dest, line: 12, provenance: "round:1", fingerprint: "new" };
    const fR2AddOrig = { id: `c-r2-sp-${label}-3`, round: 2, reviewedHead: h2, path: aRec.dest, line: 12, provenance: "original", fingerprint: "new" };
    const fR2AddR1 = { id: `c-r2-sp-${label}-4`, round: 2, reviewedHead: h2, path: aRec.dest, line: 12, provenance: "round:1", fingerprint: "new" };
    const fR3RenameOrig = { id: `c-r3-sp-${label}-1`, round: 3, reviewedHead: h3, path: rRec.dest, line: 13, provenance: "original", fingerprint: "new" };
    const fR3RenameR1 = { id: `c-r3-sp-${label}-2`, round: 3, reviewedHead: h3, path: rRec.dest, line: 13, provenance: "round:1", fingerprint: "new" };
    const fR3AddOrig = { id: `c-r3-sp-${label}-3`, round: 3, reviewedHead: h3, path: aRec.dest, line: 13, provenance: "original", fingerprint: "new" };
    const fR3AddR1 = { id: `c-r3-sp-${label}-4`, round: 3, reviewedHead: h3, path: aRec.dest, line: 13, provenance: "round:1", fingerprint: "new" };
    const fR3RenameR2New = { id: `c-r3-sp-${label}-5`, round: 3, reviewedHead: h3, path: rRec.dest, line: 1, provenance: "round:2", fingerprint: "new" };
    const fR3AddR2New = { id: `c-r3-sp-${label}-6`, round: 3, reviewedHead: h3, path: aRec.dest, line: 1, provenance: "round:2", fingerprint: "new" };

    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [fR2RenameOrig, fR2RenameR1, fR2AddOrig, fR2AddR1] },
        { round: 3, status: "complete", reviewedHead: h3, findings: [fR3RenameOrig, fR3RenameR1, fR3AddOrig, fR3AddR1, fR3RenameR2New, fR3AddR2New] },
      ],
      ledger,
      { repoRoot: dir },
    );
    for (const [tag, f] of [
      ["R-side round 2 original", fR2RenameOrig],
      ["R-side round 2 round:1", fR2RenameR1],
      ["A-side round 2 original", fR2AddOrig],
      ["A-side round 2 round:1", fR2AddR1],
      ["R-side round 3 original", fR3RenameOrig],
      ["R-side round 3 round:1", fR3RenameR1],
      ["A-side round 3 original", fR3AddOrig],
      ["A-side round 3 round:1", fR3AddR1],
    ]) {
      assertDecided(f, "round:1", `${label}: ${tag}`);
    }
    assert.equal(fR3RenameR2New.provenanceStatus, "verified", `${label}: unambiguous round-2 prefix on R side still verifies as round:2`);
    assert.equal(fR3RenameR2New.verifiedProvenance, "round:2");
    assert.equal(fR3AddR2New.provenanceStatus, "verified", `${label}: unambiguous round-2 prefix on A side still verifies as round:2`);
    assert.equal(fR3AddR2New.verifiedProvenance, "round:2");
  }

  // 8b. Exact copies (R100 + A, equal OIDs): both sides take round 1.
  {
    const { dir, commit, ledgerBetween } = createRepo("split-exact-copies");
    const exactContent = `${baseBody.join("\n")}\n`;
    const h1 = commit({ "src/a.js": exactContent }, "feat: original a.js");
    const h2 = commit(
      { "src/a.js": null, "src/b.js": exactContent, "src/c.js": exactContent },
      "fix: round 1 duplicates deleted a.js into exact copies b.js and c.js",
    );
    const probe = spawnSync(
      "git",
      ["-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-color", "--no-textconv", "-M", "--name-status", "-z", h1, h2],
      { cwd: dir, env: { ...gitEnv, LC_ALL: "C" }, encoding: "utf8" },
    );
    assert.equal(probe.status, 0);
    const recs = parseProbeStatus(probe.stdout);
    const rRec = recs.find((r) => r.status === "R100");
    const aRec = recs.find((r) => r.status === "A");
    assert.ok(rRec && aRec, "exact split fixture precondition expects R100 and A");

    const h3 = commit(
      { "src/b.js": `r2_b();\n${exactContent}`, "src/c.js": `r2_c();\n${exactContent}` },
      "fix: round 2 prefixes both exact copies",
    );
    const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];
    const fR2R = { id: "c-r2-ex-1", round: 2, reviewedHead: h2, path: rRec.dest, line: 10, provenance: "original", fingerprint: "new" };
    const fR2A = { id: "c-r2-ex-2", round: 2, reviewedHead: h2, path: aRec.dest, line: 10, provenance: "round:1", fingerprint: "new" };
    const fR3R = { id: "c-r3-ex-1", round: 3, reviewedHead: h3, path: rRec.dest, line: 11, provenance: "original", fingerprint: "new" };
    const fR3A = { id: "c-r3-ex-2", round: 3, reviewedHead: h3, path: aRec.dest, line: 11, provenance: "round:1", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [fR2R, fR2A] },
        { round: 3, status: "complete", reviewedHead: h3, findings: [fR3R, fR3A] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assertDecided(fR2R, "round:1", "exact copy R100 side at round 2");
    assertDecided(fR2A, "round:1", "exact copy A side at round 2");
    assertDecided(fR3R, "round:1", "exact copy R100 side at round 3");
    assertDecided(fR3A, "round:1", "exact copy A side at round 3");
  }

  // 8c. Edited copies with distinct OIDs (neither equal to source nor to each
  //     other): test both similarity orientations so Git assigns R to b.js in
  //     one and to c.js in the other; both R and A sides take round 1.
  for (const [label, bPrefix, cPrefix, expectedR, expectedA] of [
    ["b-closer-than-c", ["r1_b_1();"], ["r1_c_1();", "r1_c_2();"], "src/b.js", "src/c.js"],
    ["c-closer-than-b", ["r1_b_1();", "r1_b_2();"], ["r1_c_1();"], "src/c.js", "src/b.js"],
  ]) {
    const { dir, git, commit, ledgerBetween } = createRepo(`split-edited-distinct-${label}`);
    const h1 = commit({ "src/a.js": `${baseBody.join("\n")}\n` }, "feat: original a.js");
    const bR1 = [...bPrefix, ...baseBody].join("\n") + "\n";
    const cR1 = [...cPrefix, ...baseBody].join("\n") + "\n";
    const h2 = commit(
      { "src/a.js": null, "src/b.js": bR1, "src/c.js": cR1 },
      "fix: round 1 splits a.js into two distinctly edited copies",
    );
    assert.notEqual(
      git("rev-parse", `${h2}:src/b.js`),
      git("rev-parse", `${h2}:src/c.js`),
      `${label}: fixture precondition requires distinct blob OIDs`,
    );
    const probe = spawnSync(
      "git",
      ["-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-color", "--no-textconv", "-M", "--name-status", "-z", h1, h2],
      { cwd: dir, env: { ...gitEnv, LC_ALL: "C" }, encoding: "utf8" },
    );
    assert.equal(probe.status, 0);
    const recs = parseProbeStatus(probe.stdout);
    const rRec = recs.find((r) => r.status.startsWith("R"));
    const aRec = recs.find((r) => r.status === "A");
    assert.equal(rRec?.dest, expectedR, `${label}: expected Git -M to assign R to ${expectedR}`);
    assert.equal(aRec?.dest, expectedA, `${label}: expected Git -M to assign A to ${expectedA}`);

    const h3 = commit(
      { "src/b.js": `r2_b();\n${bR1}`, "src/c.js": `r2_c();\n${cR1}` },
      "fix: round 2 prefixes both edited copies",
    );
    const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];
    const rShift = (expectedR === "src/b.js" ? bPrefix.length : cPrefix.length) + 1;
    const aShift = (expectedA === "src/b.js" ? bPrefix.length : cPrefix.length) + 1;
    const fR3ROrig = { id: `c-r3-ed-${label}-1`, round: 3, reviewedHead: h3, path: expectedR, line: 10 + rShift, provenance: "original", fingerprint: "new" };
    const fR3RR1 = { id: `c-r3-ed-${label}-2`, round: 3, reviewedHead: h3, path: expectedR, line: 10 + rShift, provenance: "round:1", fingerprint: "new" };
    const fR3AOrig = { id: `c-r3-ed-${label}-3`, round: 3, reviewedHead: h3, path: expectedA, line: 10 + aShift, provenance: "original", fingerprint: "new" };
    const fR3AR1 = { id: `c-r3-ed-${label}-4`, round: 3, reviewedHead: h3, path: expectedA, line: 10 + aShift, provenance: "round:1", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [] },
        { round: 3, status: "complete", reviewedHead: h3, findings: [fR3ROrig, fR3RR1, fR3AOrig, fR3AR1] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assertDecided(fR3ROrig, "round:1", `${label}: edited split R-side original claim`);
    assertDecided(fR3RR1, "round:1", `${label}: edited split R-side round:1 claim`);
    assertDecided(fR3AOrig, "round:1", `${label}: edited split A-side original claim`);
    assertDecided(fR3AR1, "round:1", `${label}: edited split A-side round:1 claim`);
  }

  // 8d. Positive controls: unrelated additions coexisting with unique renames
  //     (and unrelated deletions), followed by round-2 prefix edits, continue
  //     to verify and correct cleanly on both the renamed file and added file.
  {
    const { dir, commit, ledgerBetween } = createRepo("split-positive-unrelated-add-and-rename");
    const keepBody = Array.from({ length: 14 }, (_, i) => `unique_keep_logic_${i + 1}();`);
    const deadBody = Array.from({ length: 14 }, (_, i) => `removed_obsolete_${i + 1}();`);
    const newBody = Array.from({ length: 14 }, (_, i) => `brand_new_feature_${i + 1}();`);
    const h1 = commit(
      {
        "src/keep.js": `${keepBody.join("\n")}\n`,
        "src/dead.js": `${deadBody.join("\n")}\n`,
      },
      "feat: initial distinct files",
    );
    const keptR1 = ["r1_keep_hdr();", ...keepBody].join("\n") + "\n";
    const addR1 = `${newBody.join("\n")}\n`;
    const h2 = commit(
      {
        "src/keep.js": null,
        "src/kept.js": keptR1,
        "src/dead.js": null,
        "src/unrelated-add.js": addR1,
      },
      "fix: unique rename alongside unrelated addition and deletion",
    );
    const h3 = commit(
      {
        "src/kept.js": `r2_keep_hdr();\n${keptR1}`,
        "src/unrelated-add.js": `r2_add_hdr();\n${addR1}`,
      },
      "fix: round 2 prefix edits on both files",
    );
    const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];

    const fR2KeptOrig = { id: "c-r2-pos-1", round: 2, reviewedHead: h2, path: "src/kept.js", line: 11, provenance: "original", fingerprint: "new" };
    const fR2AddR1 = { id: "c-r2-pos-2", round: 2, reviewedHead: h2, path: "src/unrelated-add.js", line: 8, provenance: "round:1", fingerprint: "new" };
    const fR3KeptOrig = { id: "c-r3-pos-1", round: 3, reviewedHead: h3, path: "src/kept.js", line: 12, provenance: "original", fingerprint: "new" };
    const fR3KeptWrong = { id: "c-r3-pos-2", round: 3, reviewedHead: h3, path: "src/kept.js", line: 12, provenance: "round:1", fingerprint: "new" };
    const fR3KeptR1 = { id: "c-r3-pos-3", round: 3, reviewedHead: h3, path: "src/kept.js", line: 2, provenance: "round:1", fingerprint: "new" };
    const fR3AddR1 = { id: "c-r3-pos-4", round: 3, reviewedHead: h3, path: "src/unrelated-add.js", line: 9, provenance: "round:1", fingerprint: "new" };
    const fR3AddWrong = { id: "c-r3-pos-5", round: 3, reviewedHead: h3, path: "src/unrelated-add.js", line: 9, provenance: "original", fingerprint: "new" };
    const fR3AddR2 = { id: "c-r3-pos-6", round: 3, reviewedHead: h3, path: "src/unrelated-add.js", line: 1, provenance: "round:2", fingerprint: "new" };

    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [fR2KeptOrig, fR2AddR1] },
        { round: 3, status: "complete", reviewedHead: h3, findings: [fR3KeptOrig, fR3KeptWrong, fR3KeptR1, fR3AddR1, fR3AddWrong, fR3AddR2] },
      ],
      ledger,
      { repoRoot: dir },
    );

    assert.equal(fR2KeptOrig.provenanceStatus, "verified", "unique rename with unrelated addition verifies at round 2");
    assert.equal(fR2KeptOrig.verifiedProvenance, "original");
    assert.equal(fR2AddR1.provenanceStatus, "verified", "unrelated addition alongside unique rename verifies as round:1 at round 2");
    assert.equal(fR2AddR1.verifiedProvenance, "round:1");
    assert.equal(fR3KeptOrig.provenanceStatus, "verified", "shifted original line on unique rename verifies at round 3");
    assert.equal(fR3KeptOrig.verifiedProvenance, "original");
    assert.equal(fR3KeptWrong.provenanceStatus, "corrected", "wrong round:1 claim on unique rename corrects to original");
    assert.equal(fR3KeptWrong.verifiedProvenance, "original");
    assert.equal(fR3KeptR1.provenanceStatus, "verified", "shifted round-1 edit on unique rename verifies as round:1");
    assert.equal(fR3KeptR1.verifiedProvenance, "round:1");
    assert.equal(fR3AddR1.provenanceStatus, "verified", "shifted line on unrelated addition verifies as round:1");
    assert.equal(fR3AddR1.verifiedProvenance, "round:1");
    assert.equal(fR3AddWrong.provenanceStatus, "corrected", "wrong original claim on unrelated addition corrects to round:1");
    assert.equal(fR3AddWrong.verifiedProvenance, "round:1");
    assert.equal(fR3AddR2.provenanceStatus, "verified", "round-2 prefix on unrelated addition verifies as round:2");
    assert.equal(fR3AddR2.verifiedProvenance, "round:2");
  }

  // 8e. Budget checks: excess competing destinations on a rename (> 64) and
  //     excess potential sources on an addition (> 64) both fail closed.
  {
    const { dir, commit, ledgerBetween } = createRepo("split-excess-dest-and-source-budgets");
    const keepBody = Array.from({ length: 12 }, (_, i) => `budget_keep_${i + 1}();`);
    const initFiles = { "src/keep.js": `${keepBody.join("\n")}\n` };
    const nextFiles = {
      "src/keep.js": null,
      "src/kept.js": ["r1_hdr();", ...keepBody].join("\n") + "\n",
    };
    for (let i = 1; i <= 65; i++) {
      nextFiles[`src/new-${String(i).padStart(2, "0")}.js`] = `unrelated_new_${i}();\n`;
    }
    const h1 = commit(initFiles, "feat: keep file before 65 additions");
    const h2 = commit(nextFiles, "fix: rename keep and add 65 unrelated files");
    const ledger = ledgerBetween(1, h1, h2);
    const fExcessDests = { id: "c-r2-bd-1", round: 2, reviewedHead: h2, path: "src/kept.js", line: 10, provenance: "original", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [fExcessDests] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assertDecided(fExcessDests, "round:1", "rename with > MAX_RENAME_CANDIDATES competing destinations");
  }
  {
    const { dir, commit, ledgerBetween } = createRepo("addition-excess-source-budget");
    const initFiles = {};
    const nextFiles = { "src/brand-new.js": "brand_new_added();\n" };
    for (let i = 1; i <= 65; i++) {
      const p = `src/old-${String(i).padStart(2, "0")}.js`;
      initFiles[p] = `old_removed_${i}();\n`;
      nextFiles[p] = null;
    }
    const h1 = commit(initFiles, "feat: 65 files to delete");
    const h2 = commit(nextFiles, "fix: delete 65 files and add one unrelated file");
    const ledger = ledgerBetween(1, h1, h2);
    const fExcessSources = { id: "c-r2-bs-1", round: 2, reviewedHead: h2, path: "src/brand-new.js", line: 1, provenance: "round:1", fingerprint: "new" };
    applyVerification(
      [
        { round: 1, status: "complete", reviewedHead: h1, findings: [] },
        { round: 2, status: "complete", reviewedHead: h2, findings: [fExcessSources] },
      ],
      ledger,
      { repoRoot: dir },
    );
    assertDecided(fExcessSources, "round:1", "addition with > MAX_RENAME_CANDIDATES potential sources");
  }
}

// A rename can retain every original line but fall below Git's similarity
// threshold. A later insertion forces traversal across the apparent addition.
for (const split of [false, true]) {
  const { dir, commit, ledgerBetween } = createRepo(`rename-below-threshold-${split}`);
  const original = Array.from({ length: 24 }, (_, i) => `line_${i}();\n`).join("");
  const grown = original + Array.from({ length: 64 }, (_, i) => `appended_${i}();\n`).join("");
  const h1 = commit({ "a.js": original }, "feat: original lines");
  // With an exact competing destination, Git labels that one R100. Neither
  // destination uniquely owns the surviving lines, even after the next shift.
  const files = split ? { "b.js": grown, "c.js": original } : { "b.js": grown };
  const h2 = commit({ "a.js": null, ...files }, "fix: rename and expand module");
  const shifted = Object.fromEntries(Object.entries(files).map(([name, body]) => [name, `prepend();\n${body}`]));
  const h3 = commit(shifted, "fix: shift surviving lines");
  const probe = spawnSync("git", ["diff", "-M", "--name-status", "-z", h1, h2], {
    cwd: dir, env: gitEnv, encoding: "utf8",
  });
  assert.equal(probe.status, 0);
  assert.equal(probe.stderr, "");
  assert.ok(probe.stdout.includes("A\0b.js\0"), "Git must report the grown file as an addition");
  assert.ok(probe.stdout.includes(split ? "R100\0a.js\0c.js\0" : "D\0a.js\0"));

  const findings = Object.keys(files).flatMap((path, index) => ["original", "round:1"].map((provenance, i) => ({
    id: `c-r3-grown-${2 * index + i + 1}`, round: 3, reviewedHead: h3, path, line: 8,
    provenance, fingerprint: "new",
  })));
  applyVerification(
    [
      { round: 1, status: "complete", reviewedHead: h1, findings: [] },
      { round: 2, status: "complete", reviewedHead: h2, findings: [] },
      { round: 3, status: "complete", reviewedHead: h3, findings },
    ],
    [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)],
    { repoRoot: dir },
  );
  for (const finding of findings) {
    assertDecided(finding, "round:1", `${finding.provenance} for ${finding.path}`);
  }
}

// 9. Decided and undecided origins (harmon-devkit#2534): with intact and
//    readable history every finding gets an origin. One without a line takes
//    the latest round that touched its path, a wrong citation the latest round
//    that changed anything. Only history problems leave an origin unverified.
{
  const { dir, commit, ledgerBetween } = createRepo("decided-origins");
  const twin = Array.from({ length: 8 }, (_, i) => `twin_${i + 1}();`);
  mkdirSync(path.join(dir, "with-link/deep"), { recursive: true });
  for (const [link, target] of [
    ["link-to-changed.md", "first.md"], ["link-to-untouched.md", "untouched.md"], ["link-to-directory", "src"], ["with-link/deep/alias.md", "../../untouched.md"],
  ]) {
    symlinkSync(target, path.join(dir, link));
  }
  const swapped = ["p();", "b();", "a();", "q();"].join("\n") + "\n";
  const h1 = commit(
    {
      "swap.js": ["p();", "a();", "b();", "q();"].join("\n") + "\n",
      "untouched.md": "untouched\n",
      "both.md": "v1\n",
      "first.md": "v1\n",
      "docs/guide.md": "v1\n",
      "docs/extra.md": "extra\n",
      "src/a.js": "a();\n",
      "src/b.js": "b();\n",
      "deleted.md": "deleted\n",
      "old-name.md": "one\ntwo\nthree\nfour\n",
      "twin-a.js": `${twin.join("\n")}\n`,
      "twin-b.js": `${twin.join("\n")}\n`,
    },
    "feat: original files",
  );
  const h2 = commit(
    {
      "swap.js": swapped,
      "both.md": "v2\n",
      "first.md": "v2\n",
      "deleted.md": null,
      "src-notes.md": "notes\n",
      "old-name.md": null,
      "new-name.md": "one\ntwo\nthree\nfour\n",
      "twin-a.js": null,
      "twin-b.js": null,
      "twin.js": `prefix();\n${twin.join("\n")}\n`,
    },
    "fix: round 1",
  );
  const h3 = commit({ "both.md": "v3\n", "docs/guide.md": "v2\n", "new-name.md": "one\ntwo\nthree\nfour\nfive\n" }, "fix: round 2");
  const h4 = commit({ "docs/extra.md": null }, "fix: round 3 only deletes a file");
  const ledger = [...ledgerBetween(1, h1, h2), ...ledgerBetween(2, h2, h3)];
  assert.deepEqual(ledgerBetween(3, h3, h4), [], "fixture precondition: a deletion has no ledger row");
  const heads = [h1, h2, h3];
  const verifyOne = (finding, { useLedger = ledger, useHeads = heads, repoRoot = dir, extraRounds = [] } = {}) => {
    const round = finding.round ?? useHeads.length;
    const f = { id: `c-r${round}-do-1`, provenance: "original", fingerprint: "new", line: null, ...finding, round, reviewedHead: useHeads[round - 1] };
    const rounds = useHeads.map((reviewedHead, i) => ({ round: i + 1, status: "complete", reviewedHead, findings: i + 1 === round ? [f] : [] }));
    applyVerification([...rounds, ...extraRounds], useLedger, { repoRoot });
    return f;
  };
  // A proven origin carries no reason, so a reader can tell the two apart.
  const assertProven = (finding, value, message) => {
    assert.equal(finding.verifiedProvenance, value, message);
    assert.equal(finding.provenanceStatus, finding.provenance === value ? "verified" : "corrected", message);
    assert.equal(finding.provenanceReason, null, message);
  };
  const assertUndecided = (finding, message) => {
    assert.equal(finding.provenanceStatus, "unverified", message);
    assert.equal(finding.verifiedProvenance, finding.provenance, message);
    assert.equal(finding.provenanceReason, null, message);
  };

  // 9a. The path of a finding without a line.
  for (const provenance of ["original", "round:1", "round:2"]) {
    const says = (what) => `${what}, claiming ${provenance}`;
    assertProven(verifyOne({ path: "untouched.md", provenance }), "original", says("a path no fix touched"));
    // Round 1 touched src-notes.md, which only shares the directory's prefix.
    for (const untouched of ["src", "src/"]) {
      assertProven(verifyOne({ path: untouched, provenance }), "original", says(`the untouched directory ${untouched}`));
    }
    assertDecided(verifyOne({ path: "first.md", provenance }), "round:1", says("a path only round 1 touched"));
    assertDecided(verifyOne({ path: "both.md", provenance }), "round:2", says("a path both rounds touched"));
    assertDecided(verifyOne({ path: "docs", provenance }), "round:2", says("a directory"));
    assertDecided(verifyOne({ path: "docs/", provenance }), "round:2", says("a directory with a trailing slash"));
    assertDecided(verifyOne({ path: "docs", provenance }, { useHeads: [h1, h2, h3, h4] }), "round:3", says("a directory that lost a file"));
    assertDecided(verifyOne({ path: "new-name.md", provenance }, { useHeads: [h1, h2] }), "round:1", says("the new name of a renamed path"));
    // A path that is not in the reviewed tree takes the latest fix that changed
    // anything, and is never a proven original.
    for (const missing of [
      "src/a.js, src/b.js", "src/*.js", "src/a.js:1", "SRC/a.js", "src//a.js", "./src/a.js", "never-existed.md", "first", "src/a.js/x",
      "deleted.md", "old-name.md",
    ]) {
      const f = verifyOne({ path: missing, provenance });
      assertDecided(f, "round:2", says(missing));
      assert.match(f.provenanceReason, /is not in the reviewed tree/);
      assertDecided(verifyOne({ path: missing, provenance }, { useHeads: [h1, h2] }), "round:1", says(`${missing} in round 2`));
      assertDecided(verifyOne({ path: missing, provenance }, { useHeads: [h1, h2, h2], useLedger: ledgerBetween(1, h1, h2) }), "round:1", says(`${missing} after a round without a fix`));
      assertDecided(verifyOne({ path: missing, provenance }, { useHeads: [h1, h2, h3, h4] }), "round:3", says(`${missing} after a deletion`));
      const withLine = verifyOne({ path: missing, line: 1, provenance });
      assertDecided(withLine, "round:2", says(`line 1 of ${missing}`));
      assert.match(withLine.provenanceReason, /cites line 1 and .* is not in the reviewed tree/);
    }
    // A line cited where there is none: outside the file, in a directory.
    for (const [anchor, why] of [
      [{ path: "src/a.js", line: 2 }, /"src\/a\.js" has no such line/],
      [{ path: "src", line: 1 }, /"src" is not a regular file/],
      [{ path: "link-to-untouched.md", line: 1 }, /is or contains a symbolic link/],
    ]) {
      const f = verifyOne({ ...anchor, provenance });
      assertDecided(f, "round:2", says(`line ${anchor.line} of ${anchor.path}`));
      assert.match(f.provenanceReason, why);
    }
    assertProven(verifyOne({ path: "src/a.js", line: 1, provenance }), "original", says("the last line of an untouched file"));
    // A link is not followed: the file behind it may have changed.
    for (const link of ["link-to-changed.md", "link-to-untouched.md", "link-to-directory", "link-to-directory/", "with-link", "with-link/deep"]) {
      const f = verifyOne({ path: link, provenance });
      assertDecided(f, "round:2", says(link));
      assert.match(f.provenanceReason, /is or contains a symbolic link/);
      assertDecided(verifyOne({ path: link, provenance }, { useHeads: [h1, h2] }), "round:1", says(`${link} in round 2`));
    }
    assertProven(verifyOne({ path: "never-existed.md", provenance }, { useHeads: [h1, h1], useLedger: [] }), "original", says("no fix changed anything yet"));
  }
  assertProven(verifyOne({ path: "both.md", round: 1 }), "original", "round 1 has no earlier fix");
  // Each kind of proven line origin stays without a reason.
  assertProven(verifyOne({ path: "swap.js", line: 1 }), "original", "an unchanged line");
  assertProven(verifyOne({ path: "both.md", line: 1 }), "round:2", "a line the fix added");

  // 9b. Git's diff algorithms give one line different, well-formed origins:
  //     first the named algorithms, then the repository's own default.
  for (const algorithm of ["myers", "patience"]) {
    const repo = createRepo(`disagreeing-${algorithm}`);
    execFileSync("git", ["config", "diff.algorithm", algorithm], { cwd: repo.dir, env: gitEnv });
    const d1 = repo.commit({ "f.txt": [..."AACABB"].join("\n") + "\n" }, "feat: before");
    const d2 = repo.commit({ "f.txt": [..."CBBADE"].join("\n") + "\n" }, "fix: after");
    const f = verifyOne({ path: "f.txt", line: 2 }, { useHeads: [d1, d2], useLedger: repo.ledgerBetween(1, d1, d2), repoRoot: repo.dir });
    assertDecided(f, "round:1", `disagreeing algorithms with ${algorithm} as the default`);
    assert.match(f.provenanceReason, algorithm === "myers" ? /diff algorithms give/ : /optimal alignment give/);
  }

  // 9c. Without intact history nothing is decided, whatever kind of finding it
  //     is. Each kind is decided first, so every row proves that it matters.
  const assertHistoryRows = (context, what, anchor, { value = "round:1", row = anchor.path, archived = false } = {}) => {
    const verify = (options) => verifyOne(anchor, { ...context, ...options });
    const { useLedger: rows, useHeads: shas, repoRoot: root } = context;
    assertDecided(verify({}), value, `${what}: control`);
    const inRepo = (...args) => execFileSync("git", args, { cwd: root, env: gitEnv, encoding: "utf8" }).trim();
    const notACommit = inRepo("rev-parse", `${shas[0]}^{tree}`);
    const orphan = inRepo("commit-tree", "-m", "unrelated", `${shas[1]}^{tree}`);
    for (const [why, options] of [
      ["no ledger", { useLedger: null }],
      ["one commit missing", { useHeads: ["1".repeat(40), ...shas.slice(1)] }],
      ["a head that is not a commit", { useHeads: [notACommit, ...shas.slice(1)] }],
      ["a head outside the later heads' history", { useHeads: [shas[0], orphan, ...shas.slice(2)] }],
      ["conflicting heads for one round", { extraRounds: [{ round: 1, status: "complete", reviewedHead: shas[1], findings: [] }] }],
      ["a ledger without the change", { useLedger: rows.filter((e) => e.path !== row) }],
      ["a ledger with the change twice", { useLedger: [...rows, ...rows.filter((e) => e.path === row)] }],
      // Without any commit a cited line is replayed from the ledger alone, as
      // before, so these two rows hold only where that replay is open too.
      ...(archived ? [["no repository", { repoRoot: null }], ["every commit missing", { useHeads: shas.map((_, i) => String(i + 1).repeat(40)) }]] : []),
    ]) {
      assertUndecided(verify(options), `${what}: ${why}`);
    }
    const grafts = path.join(root, ".git", "info", "grafts");
    mkdirSync(path.dirname(grafts), { recursive: true });
    writeFileSync(grafts, `${shas.at(-1)}\n`);
    try {
      assertUndecided(verify({}), `${what}: grafted history`);
    } finally {
      unlinkSync(grafts);
    }
  };
  const lineAnchors = [
    ["swapped line", { path: "swap.js", line: 2 }],
    ["ambiguous rename", { path: "twin.js", line: 5 }],
  ];
  const anchors = [...lineAnchors, ["path without a line", { path: "first.md" }]];
  assert.match(verifyOne(lineAnchors[1][1]).provenanceReason, /is ambiguous with competing rename source/);
  for (const [what, anchor] of lineAnchors) {
    const moved = ledger.map((e) => (e.path === anchor.path ? { ...e, added_lines: e.added_lines.map((l) => l + 1) } : e));
    assertUndecided(verifyOne(anchor, { useLedger: moved }), `${what}: a ledger with other line numbers`);
  }
  const main = { useLedger: ledger, useHeads: heads, repoRoot: dir };
  for (const [what, anchor] of anchors) assertHistoryRows(main, what, anchor, { archived: true });
  assertHistoryRows(main, "line outside the file", { path: "src/a.js", line: 99 }, { value: "round:2", row: "both.md" });
  assertHistoryRows(main, "line of a missing path", { path: "never-existed.md", line: 1 }, { value: "round:2", row: "both.md" });
  assertHistoryRows(main, "directory with a link", { path: "with-link" }, { value: "round:2", row: "both.md", archived: true });
  assertUndecided(verifyOne({ path: "untouched.md" }, { useLedger: [...ledger, { ...ledger[0], path: "untouched.md" }] }),
    "a ledger row for a path Git never changed");
  assertUndecided(verifyOne({ path: "first.md", line: 0 }), "a line that is neither null nor positive");

  // 9d. A diff that is incomplete, malformed or inconsistent decides nothing,
  //     although some of these share an internal name with real ambiguity.
  const realGit = execFileSync("bash", ["-c", "command -v git"], { encoding: "utf8" }).trim();
  const stubDir = path.join(baseTmp, "git-stub");
  mkdirSync(stubDir, { recursive: true });
  writeFileSync(
    path.join(stubDir, "git"),
    `#!/usr/bin/env bash
case "$STUB_DIFF: $* " in
"warning:"*" --name-status "*) echo 'warning: exhaustive rename detection was skipped' >&2 ;;
"truncated:"*" --name-status "*) printf 'M\\0'; exit 0 ;;
"malformed:"*" --unified=0 "*) echo '@@ malformed @@'; exit 0 ;;
"inconsistent:"*" --diff-algorithm=patience "*) echo '@@ -1,9 +1,9 @@'; exit 0 ;;
"failed:"*" --diff-algorithm=histogram "*) exit 1 ;;
"no-tree:"*" ls-tree "*) exit 1 ;;
"no-blob:"*" cat-file blob "*) exit 1 ;;
"no-one-blob:"*" cat-file blob $STUB_OID "*) exit 1 ;;
"huge-blob:"*" cat-file blob "*) head -c 33600000 /dev/zero; exit 0 ;;
"huge-error:"*" cat-file blob "*) head -c 33600000 /dev/zero >&2; exit 0 ;;
"no-pair:"*" --name-status "*":(literal)"*) exit 1 ;;
esac
exec '${realGit}' "$@"
`,
    { mode: 0o755 },
  );
  const savedPath = process.env.PATH;
  process.env.PATH = `${stubDir}:${savedPath}`;
  // The named algorithms run only for a line whose optimal origin is unique.
  const uniqueLine = [["line with a unique origin", { path: "swap.js", line: 1 }]];
  const wrongCitations = [["path not in the tree", { path: "never-existed.md" }], ["line outside the file", { path: "src/a.js", line: 99 }]];
  const renamedLine = [["line of a renamed file", { path: "new-name.md", line: 2 }]];
  const addedLine = [["line of an added file", { path: "src-notes.md", line: 1 }]];
  const oidOf = (rev) => execFileSync("git", ["rev-parse", rev], { cwd: dir, env: gitEnv, encoding: "utf8" }).trim();
  try {
    for (const [mode, affected, oid = ""] of [
      ["warning", [...anchors, ...wrongCitations]],
      ["truncated", [...anchors, ...wrongCitations]],
      ["malformed", lineAnchors],
      ["no-tree", [...anchors, ...wrongCitations]],
      ["inconsistent", uniqueLine],
      ["failed", uniqueLine],
      // Git reports these files but cannot read them: the cited one, the one
      // before the fix, and one that competes as the source of a rename.
      ["no-blob", [...lineAnchors, ...uniqueLine, wrongCitations[1]]],
      ["no-one-blob", uniqueLine, oidOf(`${h1}:swap.js`)],
      ["no-one-blob", renamedLine, oidOf(`${h1}:deleted.md`)],
      ["no-pair", [...renamedLine, ...addedLine]],
      // Error output that reaches the limit is a failure, not a large file.
      ["huge-error", [...lineAnchors, ...uniqueLine]],
    ]) {
      Object.assign(process.env, { STUB_DIFF: mode, STUB_OID: oid });
      for (const [what, anchor] of affected) assertUndecided(verifyOne(anchor), `${what}: ${mode} answer`);
    }
    process.env.STUB_DIFF = "none";
    for (const [what, anchor] of anchors) assertDecided(verifyOne(anchor), "round:1", `${what}: stub control`);
    for (const [what, anchor] of wrongCitations) assertDecided(verifyOne(anchor), "round:2", `${what}: stub control`);
    for (const [what, anchor] of [...uniqueLine, ...renamedLine]) assertProven(verifyOne(anchor), "original", `${what}: stub control`);
    assertProven(verifyOne(addedLine[0][1]), "round:1", "line of an added file: stub control");
    // A file too large to read is no failure: Git answered, the limit is ours.
    process.env.STUB_DIFF = "huge-blob";
    const huge = verifyOne({ path: "first.md", line: 1 });
    assertDecided(huge, "round:1", "a very large file");
    assert.match(huge.provenanceReason, /that fix touched "first\.md", which is too large to compare/);
    assertProven(verifyOne({ path: "untouched.md", line: 1 }), "original", "a very large file no fix touched");
  } finally {
    process.env.PATH = savedPath;
    delete process.env.STUB_DIFF;
    delete process.env.STUB_OID;
  }

  // 9e. Files Git reports completely but that have no lines to compare.
  const wide = createRepo("no-lines-to-compare");
  const nested = path.join(wide.dir, "vendor");
  mkdirSync(nested);
  execFileSync("git", ["init", "-q"], { cwd: nested, env: gitEnv });
  execFileSync("git", ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "nested"], { cwd: nested, env: gitEnv });
  symlinkSync("still.md", path.join(wide.dir, "typed.md"));
  // Git looks for the zero byte only at the start, so it reports lines here.
  const lateZero = `${"text\n".repeat(2000)}\0\nlast\n`;
  const w1 = wide.commit(
    { "changed.bin": "\0one\n", "still.bin": "\0still\n", "was-binary.txt": "\0old\n", "late-zero.txt": lateZero, "still.md": "still\n", "gone.bin": "\0gone\n", "odd\nname.txt": "odd\n" },
    "feat: files without lines",
  );
  unlinkSync(path.join(wide.dir, "typed.md"));
  const w2 = wide.commit(
    { "changed.bin": "\0two\n", "was-binary.txt": "text\n", "late-zero.txt": "text\nmore\n", "typed.md": "typed\n", "gone.bin": null, "added.js": "added();\n" },
    "fix: round 1",
  );
  const w3 = wide.commit({ "odd\nname.txt": null, "later.js": "later();\n" }, "fix: round 2");
  const wideContext = { useLedger: [...wide.ledgerBetween(1, w1, w2), ...wide.ledgerBetween(2, w2, w3)], useHeads: [w1, w2, w3], repoRoot: wide.dir };
  for (const [file, value, why] of [
    ["changed.bin", "round:1", /that fix touched "changed\.bin", which is a binary file/],
    ["was-binary.txt", "round:1", /before that fix "was-binary\.txt" is a binary file/],
    ["late-zero.txt", "round:1", /before that fix "late-zero\.txt" is a binary file/],
    ["typed.md", "round:1", /"typed\.md" was not a regular file before that fix/],
    ["added.js", "round:1", /cannot be compared with potential rename source/],
    ["later.js", "round:2", /cannot be compared with potential rename source/],
  ]) {
    assertHistoryRows(wideContext, file, { path: file, line: 1 }, { value });
    assert.match(verifyOne({ path: file, line: 1 }, wideContext).provenanceReason, why);
    if (file.endsWith(".bin")) continue;
    const moved = wideContext.useLedger.map((e) => (e.path === file ? { ...e, added_lines: [...e.added_lines, 99] } : e));
    assertUndecided(verifyOne({ path: file, line: 1 }, { ...wideContext, useLedger: moved }), `${file}: a ledger with other line numbers`);
  }
  for (const deleted_lines of [[], [2], [1, 2]]) {
    const other = wideContext.useLedger.map((e) => (e.path === "typed.md" ? { ...e, deleted_lines } : e));
    assertUndecided(verifyOne({ path: "typed.md", line: 1 }, { ...wideContext, useLedger: other }), `a type change that deleted ${JSON.stringify(deleted_lines)}`);
  }
  // The caller's pathspec settings must not change what Git is asked.
  for (const name of ["LITERAL", "GLOB", "NOGLOB", "ICASE"].map((kind) => `GIT_${kind}_PATHSPECS`)) {
    process.env[name] = "1";
    try {
      assertProven(verifyOne({ path: "untouched.md", line: 1 }), "original", `${name}: an untouched line`);
      assertProven(verifyOne({ path: "both.md", line: 1 }), "round:2", `${name}: a line the fix added`);
      assertProven(verifyOne({ path: "src" }), "original", `${name}: an untouched directory`);
      assertDecided(verifyOne({ path: "SRC/a.js", line: 1 }), "round:2", `${name}: a path in the wrong case`);
    } finally {
      delete process.env[name];
    }
  }
  assertProven(verifyOne({ path: "still.bin", line: 1 }, wideContext), "original", "a binary file no fix touched");
  assertProven(verifyOne({ path: "vendor" }, wideContext), "original", "a submodule no fix touched");
  const inSubmodule = verifyOne({ path: "vendor", line: 1 }, wideContext);
  assertDecided(inSubmodule, "round:2", "a line of a submodule");
  assert.match(inSubmodule.provenanceReason, /"vendor" is not a regular file/);

  // A setting that hides submodule changes never makes a moved submodule a
  // proven original. A ledger written under that setting lacks the change.
  for (const hiddenBy of ["nothing", "diff.ignoreSubmodules", ".gitmodules"]) {
    const { dir: sub, commit: commitSub, ledgerBetween: ledgerSub } = createRepo(`moved-submodule-${hiddenBy}`);
    const inSub = (...args) => execFileSync("git", args, { cwd: sub, env: gitEnv, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
    const first = commitSub({ "file.md": "one\n" }, "feat: a commit to point at");
    const ignore = hiddenBy === ".gitmodules" ? "\tignore = all\n" : "";
    writeFileSync(path.join(sub, ".gitmodules"), `[submodule "vendor"]\n\tpath = vendor\n\turl = ./vendor\n${ignore}`);
    inSub("add", ".gitmodules");
    const pointAt = (target, parent) => {
      inSub("update-index", "--add", "--cacheinfo", `160000,${target},vendor`);
      return inSub("commit-tree", "-m", "point the submodule", "-p", parent, inSub("write-tree"));
    };
    const s1 = pointAt(first, first);
    const s2 = pointAt(s1, s1);
    const complete = ledgerSub(1, s1, s2);
    if (hiddenBy === "diff.ignoreSubmodules") inSub("config", "diff.ignoreSubmodules", "all");
    const written = ledgerSub(1, s1, s2);
    assert.equal(written.length, hiddenBy === "nothing" ? 1 : 0, `fixture precondition: ${hiddenBy} hides the change from the ledger`);
    const verifySub = (useLedger) => verifyOne({ path: "vendor" }, { useLedger, useHeads: [s1, s2], repoRoot: sub });
    if (hiddenBy === "nothing") assertDecided(verifySub(written), "round:1", "a moved submodule");
    else assertUndecided(verifySub(written), `a moved submodule hidden by ${hiddenBy}`);
    if (hiddenBy === "diff.ignoreSubmodules") assertDecided(verifySub(complete), "round:1", "a hidden submodule change with a complete ledger");
  }

  // 9f. A decided origin, or a path that is only untouched, proves no repeat.
  for (const [context, earlier, later, why] of [
    [main, { path: "swap.js", line: 3 }, { path: "swap.js", line: 2 }, /multiple equal-cost alignments/],
    [main, { path: "src/a.js", line: 99 }, { path: "src/a.js", line: 99 }, /has no such line/],
    [wideContext, { path: "still.bin", line: 1 }, { path: "still.bin", line: 1 }, /no earlier round's fix touched "still\.bin"/],
  ]) {
    const [first, , last] = context.useHeads;
    const target = { id: "c-r1-rep-1", round: 1, reviewedHead: first, provenance: "original", fingerprint: "new", disposition: "defer", ...earlier };
    const repeat = { id: "c-r3-rep-1", round: 3, reviewedHead: last, provenance: "original", fingerprint: `repeat-of:${target.id}`, ...later };
    const corrections = applyVerification(
      context.useHeads.map((reviewedHead, i) => ({ round: i + 1, status: "complete", reviewedHead, findings: [[target], [], [repeat]][i] })),
      context.useLedger,
      { repoRoot: context.repoRoot },
    );
    assert.match(corrections.find((c) => c.field === "fingerprint").evidence, why);
    assert.equal(repeat.fingerprintStatus, "corrected", `${later.path}:${later.line} is not proven to repeat`);
    assert.equal(repeat.verifiedFingerprint, "new");
  }
}

console.log("shifted-line provenance checks OK");
JS

echo "== conformance fixture corpus (ai/schemas/fixtures/exit/) =="
[ -d ai/schemas/fixtures/exit ] || fail "missing ai/schemas/fixtures/exit/"
node ai/skills/universal/dev-flow-support/assets/lib/run-exit-fixtures.mjs

echo "dev-flow-exit conformance OK"
