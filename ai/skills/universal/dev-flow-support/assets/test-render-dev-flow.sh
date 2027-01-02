#!/usr/bin/env bash
# Fixture-driven + hermetic regression tests for ai/skills/universal/dev-flow-support/assets/render-dev-flow.mjs
# (ai/skills/universal/dev-flow-support/assets/render-dev-flow.mjs, ai/schemas/fixtures/render/). Golden fixtures
# prove byte-stable projections from one shared record covering every
# disposition (fix/restructure/delete/decline/defer/file); the publish
# section fakes `gh` on PATH, the way scripts/test-shepherd-*.sh do, to
# exercise the read-modify-write transaction with no network access.

# Emit captured numbers with stdout.write(String(...)): console.log inspects
# numbers with ANSI colours when FORCE_COLOR=3, even with stdout piped.
set -euo pipefail

# The renderer is this test's own sibling asset; the golden fixtures are an
# authoring-tree corpus under ai/schemas/, which only harmon-devkit has. Each
# is resolved from where it actually lives (harmon-devkit#974) rather than by
# counting `..` from this file, whose depth below the repository root is not
# the same here as in a consumer's flattened .claude/skills/ tree.
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$asset_dir" && git rev-parse --show-toplevel)"
renderer="${asset_dir}/render-dev-flow.mjs"
fixtures_dir="${repo_root}/ai/schemas/fixtures/render"
golden_dir="${fixtures_dir}/golden"
record_dir="${fixtures_dir}/record"

test_tmp="$(mktemp -d -t render-dev-flow-test-XXXXXX)"
trap 'rm -rf "$test_tmp"' EXIT

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "FAIL: $*" >&2
    exit 1
}

out=
err=
rc=0

run() {
    set +e
    out="$(node "$renderer" "$@" 2>"${test_tmp}/stderr")"
    rc=$?
    set -e
    err="$(cat "${test_tmp}/stderr")"
}

assert_rc() {
    [ "$rc" -eq "$1" ] || fail "expected rc $1, got $rc: stdout='$out' stderr='$err'"
}

assert_contains() {
    [[ "$1" == *"$2"* ]] || fail "expected '$1' to contain '$2'"
}

golden_matches() {
    local projection="$1" golden_file="$2"
    shift 2
    run "$projection" --record "$record_dir" "$@"
    assert_rc 0
    [ "$out" = "$(cat "${golden_dir}/${golden_file}")" ] ||
        fail "$projection drifted from ${golden_file} (diff shown)
$(diff <(printf '%s' "$out") "${golden_dir}/${golden_file}" || true)"
}

# ── golden projections ──────────────────────────────────────────────────

# The record's latest round (review round 2) reviewed this head; blocker-
# comment and readiness-input require --head explicitly (Codex challenge
# round 1, finding "Require the current head for blocker projections" —
# inferring it from adjudication order would silently under-report an
# unreviewed fix push as the reviewed round's own head).
render_head="2222222222222222222222222222222222222222"

echo "==> golden: deferred-findings matches ai/schemas/fixtures/render/golden/deferred-findings.txt"
golden_matches deferred-findings deferred-findings.txt

echo "==> golden: adjudication-record matches golden/adjudication-record.txt"
golden_matches adjudication-record adjudication-record.txt

echo "==> golden: round-table (integration round 1) matches golden/round-table.txt"
golden_matches round-table round-table.txt --stage integration --round 1 --verdict "${record_dir}/verdict.json"

echo "==> golden: policy-disclosure matches golden/policy-disclosure.txt"
golden_matches policy-disclosure policy-disclosure.txt

echo "==> policy-disclosure reports captured Codex effort for every actual retry"
effort_record="${test_tmp}/effort-record"
cp -R "$record_dir" "$effort_record"
jq '.payload.invocation_observations = [
      {attempt: 1, requested: "high", effective: "medium", source: "banner", matched: false},
      {attempt: 2, requested: "high", effective: "unknown", source: "unknown", matched: false}
    ]' "$effort_record/passes/review-r2-codex-cli.json" >"${test_tmp}/effort-pass.json"
mv "${test_tmp}/effort-pass.json" "$effort_record/passes/review-r2-codex-cli.json"
run policy-disclosure --record "$effort_record"
assert_rc 0
assert_contains "$out" '- Codex effort: review round 2, codex-cli, attempt 1 — requested high, effective medium (source banner; matched false)'
assert_contains "$out" '- Codex effort: review round 2, codex-cli, attempt 2 — requested high, effective unknown (source unknown; matched false)'
assert_contains "$(cat "${golden_dir}/policy-disclosure.txt")" 'rigor:'
assert_not_contains() {
    [[ "$1" != *"$2"* ]] || fail "expected '$1' not to contain '$2'"
}
assert_not_contains "$(cat "${golden_dir}/policy-disclosure.txt")" 'Codex effort:'

echo "==> receipted policy-disclosure excludes an unreceipted zero-finding pass"
receipted_effort_record="${test_tmp}/receipted-effort-record"
cp -R "$effort_record" "$receipted_effort_record"
jq '.receipts = [{kind: "pass", file: "review-r2-codex-cli"}]' \
    "$receipted_effort_record/run.json" >"${test_tmp}/receipted-run.json"
mv "${test_tmp}/receipted-run.json" "$receipted_effort_record/run.json"
jq '.payload.finder = "orphan-zero" |
    .payload.findings = [] |
    .payload.counts = {P0: 0, P1: 0, P2: 0, P3: 0} |
    .payload.invocation_observations = [
      {attempt: 1, requested: "low", effective: "high", source: "banner", matched: false}
    ]' "$receipted_effort_record/passes/review-r2-codex-cli.json" >"${test_tmp}/orphan-zero.json"
mv "${test_tmp}/orphan-zero.json" "$receipted_effort_record/passes/review-r2-orphan-zero.json"
run policy-disclosure --record "$receipted_effort_record"
assert_rc 0
assert_contains "$out" '- Codex effort: review round 2, codex-cli, attempt 1 — requested high, effective medium (source banner; matched false)'
assert_not_contains "$out" 'orphan-zero'
assert_not_contains "$out" 'requested low, effective high'

echo "==> an explicitly empty receipt ledger excludes every effort observation"
empty_receipt_record="${test_tmp}/empty-receipt-record"
cp -R "$effort_record" "$empty_receipt_record"
jq '.receipts = []' "$empty_receipt_record/run.json" >"${test_tmp}/empty-receipt-run.json"
mv "${test_tmp}/empty-receipt-run.json" "$empty_receipt_record/run.json"
run policy-disclosure --record "$empty_receipt_record"
assert_rc 0
assert_not_contains "$out" 'Codex effort:'

echo "==> a receipt ledger containing only non-pass receipts excludes every effort observation"
transition_receipt_record="${test_tmp}/transition-receipt-record"
cp -R "$effort_record" "$transition_receipt_record"
jq '.receipts = [{kind: "transition", stage: "review"}]' \
    "$transition_receipt_record/run.json" >"${test_tmp}/transition-receipt-run.json"
mv "${test_tmp}/transition-receipt-run.json" "$transition_receipt_record/run.json"
run policy-disclosure --record "$transition_receipt_record"
assert_rc 0
assert_not_contains "$out" 'Codex effort:'

echo "==> policy-reader structured disclosures render without losing their details"
reader_policy="${test_tmp}/reader-policy.json"
(
    cd "$repo_root"
    node "${asset_dir}/devflow-policy.mjs" resolve --policy .devflow.toml --registry agent-registry.json \
        --taskfile-dir . --json --rigor thorough --tier-overrides implementer=frontier \
        --tier-labels reviewer=economy
) >"$reader_policy"
jq -e '
    any(.disclosures[]; .code == "off-profile-tier" and .role == "implementer" and
        .tier == "frontier" and .profile_tier == "standard" and .source == "operator") and
    any(.disclosures[]; .code == "off-profile-tier" and .role == "reviewer" and
        .tier == "economy" and .profile_tier == "frontier" and .source == "label") and
    any(.disclosures[]; .code == "role-tier-floor" and .role == "reviewer" and
        .tier == "economy" and .implementer_tier == "frontier" and .implementer_source == "operator")
' "$reader_policy" >/dev/null || fail "policy reader did not emit both structured disclosure variants"
reader_disclosure_record="${test_tmp}/reader-disclosure-record"
cp -R "$record_dir" "$reader_disclosure_record"
jq --slurpfile resolved "$reader_policy" '.disclosures += $resolved[0].disclosures' \
    "$reader_disclosure_record/policy.json" >"${test_tmp}/reader-disclosure-record-policy.json"
mv "${test_tmp}/reader-disclosure-record-policy.json" "$reader_disclosure_record/policy.json"
run round-table --record "$reader_disclosure_record" --stage integration --round 1 --verdict "${record_dir}/verdict.json"
assert_rc 0
run policy-disclosure --record "$reader_disclosure_record"
assert_rc 0
assert_contains "$out" 'off-default: challenge cap raised to 5 via rigor:deep label (operator-confirmed)'
assert_contains "$out" 'implementer tier frontier is off-profile (profile standard; source operator)'
assert_contains "$out" 'reviewer tier economy is off-profile (profile frontier; source label)'
assert_contains "$out" "reviewer tier economy is below the implementer's frontier (operator)"

echo "==> golden: blocker-comment matches golden/blocker-comment.txt"
golden_matches blocker-comment blocker-comment.txt --verdict "${record_dir}/verdict.json" --head "$render_head"

echo "==> capped findings-remain blocker includes the final confidence round's gating remedies"
capped_gating_record="${test_tmp}/capped-gating-record"
cp -R "$record_dir" "$capped_gating_record"
rm "$capped_gating_record/passes/integration-r1-human.json" \
    "$capped_gating_record/adjudications/integration-r1.json"
jq '.stage_transitions |= map(select(.stage != "integration")) |
    del(.stage_transitions[-1].exit) | .pr = null |
    .settlements |= map(select(.finding_id != "review-r2-codex-cli-1"))' \
    "$capped_gating_record/run.json" >"${test_tmp}/capped-run.json"
mv "${test_tmp}/capped-run.json" "$capped_gating_record/run.json"
jq '(.payload.findings[] | select(.id == "review-r2-codex-cli-1") | .priority) = "P1"' \
    "$capped_gating_record/passes/review-r2-codex-cli.json" >"${test_tmp}/capped-pass.json"
mv "${test_tmp}/capped-pass.json" "$capped_gating_record/passes/review-r2-codex-cli.json"
jq '(.adjudications[] | select(.finding_id == "review-r2-codex-cli-1") |
      .reviewer_priority) = "P1" |
    (.adjudications[] | select(.finding_id == "review-r2-codex-cli-1") |
      .adjudicated_priority) = "P1" |
    (.adjudications[] | select(.finding_id == "review-r2-codex-cli-1") |
      .disposition) = "fix"' \
    "$capped_gating_record/adjudications/review-r2.json" >"${test_tmp}/capped-adjudication.json"
mv "${test_tmp}/capped-adjudication.json" "$capped_gating_record/adjudications/review-r2.json"
jq '.stage = "review" | .outcome = "capped" | .reason = "findings_remain" |
    .rounds_counted = 2 | .next_round = null | del(.corrections)' \
    "$capped_gating_record/verdict.json" >"${test_tmp}/capped-verdict.json"
mv "${test_tmp}/capped-verdict.json" "$capped_gating_record/verdict.json"
run blocker-comment --record "$capped_gating_record" --head "$render_head"
assert_rc 0
assert_contains "$out" 'review-r2-codex-cli-1'
assert_contains "$out" '(P1, fix)'

echo "==> golden: thread-reply-plan matches golden/thread-reply-plan.json"
golden_matches thread-reply-plan thread-reply-plan.json

echo "==> golden: readiness-input matches golden/readiness-input.json"
golden_matches readiness-input readiness-input.json --head "$render_head"

echo "==> every disposition (fix/restructure/delete/decline/defer/file) appears in the adjudication-record golden"
for disposition in 'fix —' 'restructure —' 'delete —' 'decline —' 'defer —'; do
    assert_contains "$(cat "${golden_dir}/adjudication-record.txt")" "$disposition"
done
for suffix in 'fixed in' 'declined: see comment' 'filed as #'; do
    assert_contains "$(cat "${golden_dir}/deferred-findings.txt")" "$suffix"
done

echo "==> determinism: re-rendering the same record twice is byte-identical"
for projection in deferred-findings adjudication-record policy-disclosure thread-reply-plan; do
    run "$projection" --record "$record_dir"
    first="$out"
    assert_rc 0
    run "$projection" --record "$record_dir"
    [ "$out" = "$first" ] || fail "$projection is not deterministic across identical runs"
done
run readiness-input --record "$record_dir" --head "$render_head"
first="$out"
assert_rc 0
run readiness-input --record "$record_dir" --head "$render_head"
[ "$out" = "$first" ] || fail "readiness-input is not deterministic across identical runs"

echo "==> unsettled deferred findings stay unchecked; settled ones carry their disposition"
assert_contains "$(cat "${golden_dir}/deferred-findings.txt")" '- [ ] `review-r2-codex-cli-3` ai/skills/universal/dev-flow-support/assets/render-dev-flow.mjs:320'
assert_contains "$(cat "${golden_dir}/deferred-findings.txt")" '- [x] `review-r1-codex-cli-1` ai/skills/universal/dev-flow-support/assets/render-dev-flow.mjs:300'

echo "==> readiness-input separates settled from unsettled deferred findings"
settled_count="$(node -e "process.stdout.write(String(JSON.parse(require('fs').readFileSync('${golden_dir}/readiness-input.json','utf8')).deferred_findings.settled.length))")"
unsettled_count="$(node -e "process.stdout.write(String(JSON.parse(require('fs').readFileSync('${golden_dir}/readiness-input.json','utf8')).deferred_findings.unsettled.length))")"
[ "$settled_count" = 3 ] || fail "expected 3 settled deferred findings, got $settled_count"
[ "$unsettled_count" = 1 ] || fail "expected 1 unsettled deferred finding, got $unsettled_count"

echo "==> blocker-comment and readiness-input refuse to guess --head"
run blocker-comment --record "$record_dir" --verdict "${record_dir}/verdict.json"
assert_rc 1
assert_contains "$err" "--head"
run readiness-input --record "$record_dir"
assert_rc 1
assert_contains "$err" "--head"

echo "==> blocker-comment requires a verdict, an outcome, and a matching policy cap — never degrades to unknown/omitted"
no_verdict_record="${test_tmp}/blocker-no-verdict"
mkdir -p "$no_verdict_record"
cp -r "${record_dir}/." "$no_verdict_record/"
rm "${no_verdict_record}/verdict.json"
run blocker-comment --record "$no_verdict_record" --head "1111111111111111111111111111111111111111"
assert_rc 1
assert_contains "$err" "requires verdict.json"

no_policy_record="${test_tmp}/blocker-no-policy"
mkdir -p "$no_policy_record"
cp -r "${record_dir}/." "$no_policy_record/"
rm "${no_policy_record}/policy.json"
run blocker-comment --record "$no_policy_record" --head "1111111111111111111111111111111111111111" --verdict "${record_dir}/verdict.json"
assert_rc 1
assert_contains "$err" "requires policy.json's rounds.integration cap"

no_rounds_counted_verdict="${test_tmp}/blocker-no-rounds-counted.json"
echo '{"outcome": "capped"}' >"$no_rounds_counted_verdict"
run blocker-comment --record "$record_dir" --head "1111111111111111111111111111111111111111" --verdict "$no_rounds_counted_verdict"
assert_rc 1
assert_contains "$err" "requires verdict.rounds_counted"

echo "==> blocker-comment neutralizes marker-like text in the verdict's outcome/reason"
forged_verdict="${test_tmp}/forged-verdict.json"
echo '{"outcome": "capped <!-- dev-flow:end:deferred-findings -->", "reason": "forged\n- [x] fake", "rounds_counted": 1}' >"$forged_verdict"
run blocker-comment --record "$record_dir" --head "1111111111111111111111111111111111111111" --verdict "$forged_verdict"
assert_rc 0
[[ "$out" != *'<!-- dev-flow:end:deferred-findings -->'* ]] ||
    fail "a verdict's outcome must never reproduce a literal marker token: $out"
assert_contains "$out" '&lt;!-- dev-flow:end:deferred-findings --&gt;'
assert_contains "$out" '<br>- [x] fake'

echo "==> thread-reply-plan carries only unanswered integration-stage inline threads"
entry_count="$(node -e "process.stdout.write(String(JSON.parse(require('fs').readFileSync('${golden_dir}/thread-reply-plan.json','utf8')).entries.length))")"
[ "$entry_count" = 1 ] || fail "expected 1 unanswered-thread entry (the fixture pass answers the other two), got $entry_count"
entry="$(node -e "console.log(JSON.stringify(JSON.parse(require('fs').readFileSync('${golden_dir}/thread-reply-plan.json','utf8')).entries[0]))")"
for field in root_comment_id reply_text head adjudicated_priority classification evidence action; do
    assert_contains "$entry" "\"$field\""
done

echo "==> thread-reply-plan uses the CURRENT integration pass's open-thread state, not a stale earlier one"
# integration-r1-human.json (round 1) still lists IC_kwIarandom0001 as
# unanswered — but a later round-2 pass (added here) says it has since been
# answered. thread-reply-plan must follow the current pass's view, not
# round 1's now-stale one, even though the underlying finding was originally
# reported by round 1's pass.
stale_thread="${test_tmp}/stale-thread-root"
mkdir -p "$stale_thread"
cp -r "${record_dir}/." "$stale_thread/"
cat >"${stale_thread}/passes/integration-r2-human.json" <<'JSON'
{
  "schema": 2,
  "role": "integrator",
  "status": "completed",
  "head": "2222222222222222222222222222222222222222",
  "produced_at": "2026-08-30T14:00:00Z",
  "producer": { "harness": "claude-code", "model": "claude-sonnet-5", "tier": "economy" },
  "run": { "run_id": "run-637-fixture-0001", "initiated_by": "human" },
  "payload": {
    "checks": [{ "name": "verify", "bucket": "pass", "run_id": "9000000003", "required": true }],
    "codex_cycle": {
      "head": "2222222222222222222222222222222222222222",
      "cycle": 2,
      "attempt": 1,
      "trigger_comment_id": "IC_trigger0002",
      "accepted": { "surface": "review", "id": "PRR_review0002", "reviewed_commit": "2222222222222222222222222222222222222222" },
      "exit_code": 0
    },
    "integration_round": 2,
    "findings": [],
    "unanswered_thread_roots": [],
    "settled_at": "2026-08-30T14:00:00Z",
    "verdict": "pending"
  }
}
JSON
run thread-reply-plan --record "$stale_thread"
assert_rc 0
entries_now="$(node -e "process.stdout.write(String(JSON.parse(require('fs').readFileSync(0,'utf8')).entries.length))" <<<"$out")"
[ "$entries_now" = 0 ] ||
    fail "expected 0 entries once round 2 reports the thread answered, got $entries_now: $out"

echo "==> cross-document consistency: an orphan settlement (no matching deferred finding) is rejected"
bad_run="${test_tmp}/orphan-settlement"
mkdir -p "$bad_run"
cp -r "${record_dir}/." "$bad_run/"
node -e "
const fs = require('fs');
const p = '${bad_run}/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
run.settlements.push({finding_id: 'review-r1-codex-cli-99', disposition: 'fix', settled_at: '2026-08-30T13:08:00Z', reference: {type: 'sha', value: 'c0ffeec0ffeec0ffeec0ffeec0ffeec0ffeec0ff'}});
fs.writeFileSync(p, JSON.stringify(run, null, 2));
"
run deferred-findings --record "$bad_run"
assert_rc 1
assert_contains "$err" "orphan settlement"

echo "==> cross-document consistency: a settlement whose reference.type disagrees with its disposition is rejected"
bad_type="${test_tmp}/settlement-type-mismatch"
mkdir -p "$bad_type"
cp -r "${record_dir}/." "$bad_type/"
node -e "
const fs = require('fs');
const p = '${bad_type}/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
run.settlements[0].reference = {type: 'issue_number', value: '42'};
fs.writeFileSync(p, JSON.stringify(run, null, 2));
"
run deferred-findings --record "$bad_type"
assert_rc 1
assert_contains "$err" "expected 'sha'"

echo "==> cross-document consistency: a duplicate settlement is rejected for EVERY projection, not just the ones that build a settlement index themselves"
dup_settlement="${test_tmp}/duplicate-settlement"
mkdir -p "$dup_settlement"
cp -r "${record_dir}/." "$dup_settlement/"
node -e "
const fs = require('fs');
const p = '${dup_settlement}/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
run.settlements.push(run.settlements[0]);
fs.writeFileSync(p, JSON.stringify(run, null, 2));
"
run adjudication-record --record "$dup_settlement"
assert_rc 1
assert_contains "$err" "duplicate settlement for finding"

echo "==> cross-document consistency: a pass naming a different head than its adjudication is rejected"
bad_head="${test_tmp}/pass-head-mismatch"
mkdir -p "$bad_head"
cp -r "${record_dir}/." "$bad_head/"
node -e "
const fs = require('fs');
const p = '${bad_head}/passes/challenge-r1-codex-cli.json';
const envelope = JSON.parse(fs.readFileSync(p, 'utf8'));
envelope.head = '9999999999999999999999999999999999999999';
fs.writeFileSync(p, JSON.stringify(envelope, null, 2));
"
run deferred-findings --record "$bad_head"
assert_rc 1
assert_contains "$err" "its pass envelope names head"

echo "==> cross-document consistency: a challenger pass may back a challenge-stage finding, but not a review-stage one"
challenger_wrong_stage="${test_tmp}/challenger-wrong-stage"
mkdir -p "$challenger_wrong_stage"
cp -r "${record_dir}/." "$challenger_wrong_stage/"
node -e "
const fs = require('fs');
// A dedicated pass file, isolated from the shared challenge-r1-codex-cli.json
// (reusing that file's OWN finding here would also change its payload.stage
// for the OTHER finding it still legitimately backs in challenge-r1.json).
// result.challenger.schema.json pins payload.stage to the const \"challenge\"
// — a challenger payload can never itself claim to be review-stage — so the
// finding id is what is reassigned to review-r1's coordinates (satisfying
// the finding-id-segment check), while payload.stage/round stay genuinely
// \"challenge\"/1. That is what isolates STAGE_ROLES' role check: it fires
// before the payload-coordinate check ever runs for this row (both would
// fail here, but the role check is earlier in the function), so it is the
// one actually observed.
const adversarialPass = {
  schema: 2,
  role: 'challenger',
  status: 'completed',
  head: '1111111111111111111111111111111111111111',
  produced_at: '2026-08-30T11:30:00Z',
  producer: { harness: 'codex-cli', model: 'gpt-5-codex', tier: 'frontier' },
  run: { run_id: 'run-637-fixture-0001', initiated_by: 'human' },
  payload: {
    stage: 'challenge',
    round: 1,
    reviewed_head: '1111111111111111111111111111111111111111',
    finder: 'codex-cli',
    findings: [
      {
        id: 'review-r1-codex-cli-99',
        path: 'ai/skills/universal/dev-flow-support/assets/render-dev-flow.mjs',
        line: 210,
        class: 'correctness',
        provenance: 'original',
        fingerprint: 'new',
        priority: 'P1',
        recommended_disposition: 'fix',
        evidence: 'adversarial: a genuine challenger pass whose finding id is reassigned to review round 1 coordinates'
      }
    ],
    counts: { P0: 0, P1: 1, P2: 0, P3: 0 },
    attack_scenarios: [
      {
        id: 'as-adversarial-1',
        description: 'Reassigned a challenger pass finding to review round 1 coordinates via its finding id alone',
        outcome: 'surfaced-finding',
        finding_id: 'review-r1-codex-cli-99'
      }
    ]
  }
};
fs.writeFileSync('${challenger_wrong_stage}/passes/adversarial-challenger.json', JSON.stringify(adversarialPass, null, 2));
const revDoc = JSON.parse(fs.readFileSync('${challenger_wrong_stage}/adjudications/review-r1.json', 'utf8'));
// Push a new entry rather than overwriting an existing one — overwriting
// review-r1-codex-cli-1's own slot would orphan ITS pass finding (still
// present in review-r1-codex-cli.json) with no adjudication of its own,
// tripping the unrelated never-adjudicated check before reaching this
// test's own target.
revDoc.adjudications.push({
    finding_id: 'review-r1-codex-cli-99',
    reviewer_priority: 'P1',
    adjudicated_priority: 'P1',
    disposition: 'fix',
    reason: 'adversarial test entry',
    evidence: 'adversarial test entry',
    override: null
});
fs.writeFileSync('${challenger_wrong_stage}/adjudications/review-r1.json', JSON.stringify(revDoc, null, 2));
"
run deferred-findings --record "$challenger_wrong_stage"
assert_rc 1
assert_contains "$err" "requires a pass with role reviewer, but its matching pass has role challenger"

echo "==> cross-document consistency: an adjudication document from a foreign run is rejected"
bad_run_id="${test_tmp}/adjudication-run-mismatch"
mkdir -p "$bad_run_id"
cp -r "${record_dir}/." "$bad_run_id/"
node -e "
const fs = require('fs');
const p = '${bad_run_id}/adjudications/challenge-r1.json';
const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
doc.run_id = 'some-other-run';
fs.writeFileSync(p, JSON.stringify(doc, null, 2));
"
run deferred-findings --record "$bad_run_id"
assert_rc 1
assert_contains "$err" "does not match run.json's run_id"

echo "==> cross-document consistency: a pass claiming a different initiated_by than run.json is rejected"
bad_initiated_by="${test_tmp}/pass-initiated-by-mismatch"
mkdir -p "$bad_initiated_by"
cp -r "${record_dir}/." "$bad_initiated_by/"
node -e "
const fs = require('fs');
const p = '${bad_initiated_by}/passes/challenge-r1-codex-cli.json';
const envelope = JSON.parse(fs.readFileSync(p, 'utf8'));
envelope.run.initiated_by = 'foreman';
fs.writeFileSync(p, JSON.stringify(envelope, null, 2));
"
run deferred-findings --record "$bad_initiated_by"
assert_rc 1
assert_contains "$err" "its envelope names initiated_by foreman, but run.json's initiated_by is human"

echo "==> cross-document consistency: a zero-finding pass claiming a different initiated_by is rejected (no row to check it in)"
foreign_initiator_no_findings="${test_tmp}/foreign-initiator-zero-findings"
mkdir -p "$foreign_initiator_no_findings"
cp -r "${record_dir}/." "$foreign_initiator_no_findings/"
node -e "
const fs = require('fs');
const src = JSON.parse(fs.readFileSync('${foreign_initiator_no_findings}/passes/integration-r1-human.json', 'utf8'));
const foreign = JSON.parse(JSON.stringify(src));
foreign.run.initiated_by = 'foreman';
foreign.payload.integration_round = 1;
foreign.payload.findings = [];
foreign.payload.unanswered_thread_roots = [];
foreign.payload.verdict = 'pending';
fs.writeFileSync('${foreign_initiator_no_findings}/passes/foreign-initiator.json', JSON.stringify(foreign, null, 2));
"
run deferred-findings --record "$foreign_initiator_no_findings"
assert_rc 1
assert_contains "$err" "its envelope names initiated_by foreman, but run.json's initiated_by is human"

echo "==> cross-document consistency: adjudication documents must agree on run_id even with no run.json to anchor it"
no_run_json_mismatch="${test_tmp}/no-run-json-run-id-mismatch"
mkdir -p "$no_run_json_mismatch"
cp -r "${record_dir}/." "$no_run_json_mismatch/"
rm "${no_run_json_mismatch}/run.json"
node -e "
const fs = require('fs');
const p = '${no_run_json_mismatch}/adjudications/challenge-r1.json';
const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
doc.run_id = 'some-other-run';
fs.writeFileSync(p, JSON.stringify(doc, null, 2));
"
run adjudication-record --record "$no_run_json_mismatch"
assert_rc 1
assert_contains "$err" "does not match"
assert_contains "$err" "some-other-run"

echo "==> cross-document consistency: two files claiming the same round are rejected"
dup_round="${test_tmp}/duplicate-round"
mkdir -p "$dup_round"
cp -r "${record_dir}/." "$dup_round/"
cp "${record_dir}/adjudications/challenge-r1.json" "${dup_round}/adjudications/challenge-r1-copy.json"
run deferred-findings --record "$dup_round"
assert_rc 1
assert_contains "$err" "is already claimed by"

echo "==> cross-document consistency: a duplicate finding id within the same document is rejected"
# A duplicate spanning two DIFFERENT (stage, round) documents is no longer
# constructible: the finding-id-segment check (below) requires an id's own
# encoded stage/round to match its containing document, and loadRecord
# already refuses two documents claiming the same (stage, round) — together
# they mean an id's encoded coordinates pin it to exactly one document. So
# this now exercises the one remaining shape: the same id appearing twice
# inside one document's own adjudications[].
dup_finding="${test_tmp}/duplicate-finding-id"
mkdir -p "$dup_finding"
cp -r "${record_dir}/." "$dup_finding/"
node -e "
const fs = require('fs');
const p = '${dup_finding}/adjudications/challenge-r1.json';
const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
doc.adjudications.push(doc.adjudications[0]);
fs.writeFileSync(p, JSON.stringify(doc, null, 2));
"
run deferred-findings --record "$dup_finding"
assert_rc 1
assert_contains "$err" "was already adjudicated in"

echo "==> cross-document consistency: a malformed settlement reference value (not 40-hex) is rejected"
bad_sha="${test_tmp}/settlement-value-malformed"
mkdir -p "$bad_sha"
cp -r "${record_dir}/." "$bad_sha/"
node -e "
const fs = require('fs');
const p = '${bad_sha}/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
run.settlements[0].reference.value = 'not-a-sha';
fs.writeFileSync(p, JSON.stringify(run, null, 2));
"
run deferred-findings --record "$bad_sha"
assert_rc 1
assert_contains "$err" "does not match the expected shape"

echo "==> a cross-repository issue_number settlement (owner/repo#N) validates and renders without a double hash"
cross_repo="${test_tmp}/settlement-value-cross-repo"
mkdir -p "$cross_repo"
cp -r "${record_dir}/." "$cross_repo/"
node -e "
const fs = require('fs');
const p = '${cross_repo}/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
run.settlements[2].reference.value = 'evanharmon1/other-repo#900';
fs.writeFileSync(p, JSON.stringify(run, null, 2));
"
run deferred-findings --record "$cross_repo"
assert_rc 0
assert_contains "$out" "filed as evanharmon1/other-repo#900"
[[ "$out" != *"filed as #evanharmon1/other-repo#900"* ]] ||
    fail "cross-repo reference rendered with a spurious leading '#': $out"

echo "==> a malformed issue_number settlement (neither bare nor owner/repo#N) is still rejected"
bad_issue="${test_tmp}/settlement-value-bad-issue"
mkdir -p "$bad_issue"
cp -r "${record_dir}/." "$bad_issue/"
node -e "
const fs = require('fs');
const p = '${bad_issue}/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
run.settlements[2].reference.value = 'not-a-valid-ref';
fs.writeFileSync(p, JSON.stringify(run, null, 2));
"
run deferred-findings --record "$bad_issue"
assert_rc 1
assert_contains "$err" "does not match the expected shape"

echo "==> thread-reply-plan requires the matching integrator pass, never a silent omission"
no_pass="${test_tmp}/integration-no-pass"
mkdir -p "$no_pass"
cp -r "${record_dir}/." "$no_pass/"
rm "${no_pass}/passes/integration-r1-human.json"
run thread-reply-plan --record "$no_pass"
assert_rc 1
assert_contains "$err" "cannot determine whether its thread is still unanswered"

echo "==> adjudication-record's Classification column reflects the pass's real class, never a fabricated confirmed/false-positive"
assert_contains "$(cat "${golden_dir}/adjudication-record.txt")" '| correctness |'
assert_contains "$(cat "${golden_dir}/adjudication-record.txt")" '| hardening |'
assert_contains "$(cat "${golden_dir}/adjudication-record.txt")" '| n/a |'

echo "==> shared findings render once with both source IDs and the priorities each reported"
grouped="$test_tmp/grouped"
cp -r "$record_dir" "$grouped"
node - "$grouped" <<'JS'
const fs = require('node:fs')
const root = process.argv[2]
const verdict = require(root + '/verdict.json')
verdict.stage = 'challenge'
verdict.shortfalls = [{ code: 'finder-shortfall', stage: 'challenge', round: 1, requested: 3,
  selected: ['codex-cli', 'other', 'missing'], completed: ['codex-cli', 'other'], unavailable: ['missing'] }]
fs.writeFileSync(root + '/verdict.json', JSON.stringify(verdict))
const pass = require(root + '/passes/challenge-r1-codex-cli.json')
const path = root + '/adjudications/challenge-r1.json'
const doc = require(path)
const entry = doc.adjudications[0]
const id = 'challenge-r1-other-1'
entry.sources = [
  { finding_id: entry.finding_id, finder: 'codex-cli', reviewer_priority: 'P1' },
  { finding_id: id, finder: 'other', reviewer_priority: 'P2' },
]
const { payload } = pass
payload.finder = 'other'
payload.findings = [{ ...payload.findings[0], id, priority: 'P2' }]
payload.counts.P1 = 0
payload.attack_scenarios = [{ ...payload.attack_scenarios[0], finding_id: id }]
fs.writeFileSync(root + '/passes/challenge-r1-other.json', JSON.stringify(pass))
fs.writeFileSync(path, JSON.stringify(doc))
JS
run adjudication-record --record "$grouped"
assert_rc 0
assert_contains "$out" 'Finder shortfall — 2 of 3 completed (codex-cli, other).'
assert_contains "$out" '| challenge-r1-codex-cli-1, challenge-r1-other-1 | P1, P2 | P1 |'
[[ "$out" != *'| challenge-r1-other-1 |'* ]] || fail 'duplicate adjudication row'
echo "==> separated findings render with independent explanations and require complete round evidence"
separated="$test_tmp/separated"
cp -r "$grouped" "$separated"
jq '.adjudications[0] |= (del(.sources) | .match_reason = "Concurrent calls race before reservation.") |
    .adjudications += [{finding_id:"challenge-r1-other-1", reviewer_priority:"P2", adjudicated_priority:"P2",
        disposition:"defer", reason:"Track deadline handling.", evidence:"A stalled call holds the lock.",
        override:null, match_reason:"A single stalled call holds the lock | no concurrency required."}]' \
    "$grouped/adjudications/challenge-r1.json" >"$separated/adjudications/challenge-r1.json"
run adjudication-record --record "$separated"
assert_rc 0
assert_contains "$out" '| challenge-r1-codex-cli-1 | P1 | P1 |'
assert_contains "$out" '| challenge-r1-other-1 | P2 | P2 |'
assert_contains "$out" '(match rationale — Concurrent calls race before reservation.)'
assert_contains "$out" '(match rationale — A single stalled call holds the lock \| no concurrency required.)'
run deferred-findings --record "$separated"
assert_rc 0
assert_contains "$out" 'challenge-r1-other-1'
assert_not_contains "$out" 'challenge-r1-codex-cli-1'
mv "$separated/adjudications/challenge-r1.json" "$test_tmp/both-reasons.json"
jq 'del(.adjudications[-1].match_reason)' "$test_tmp/both-reasons.json" >"$separated/adjudications/challenge-r1.json"
run adjudication-record --record "$separated"
assert_rc 1
assert_contains "$err" "sources of challenge-r1-other-1 do not match"
cp "$test_tmp/both-reasons.json" "$separated/adjudications/challenge-r1.json"
rm "$separated/passes/challenge-r1-other.json"
run adjudication-record --record "$separated"
assert_rc 1
assert_contains "$err" "sources of challenge-r1-other-1 do not match"
rm "$separated/passes/challenge-r1-codex-cli.json"
run adjudication-record --record "$separated"
assert_rc 0
assert_contains "$out" '(match rationale — Concurrent calls race before reservation.)'
echo "==> a confirmed paraphrase keeps both sources and renders the match rationale once"
paraphrase="$test_tmp/grouped-paraphrase"
cp -r "$grouped" "$paraphrase"
jq '.payload.findings[0].evidence = "Concurrent publishes can both reserve the same entry before the API call."' \
    "$grouped/passes/challenge-r1-other.json" >"$paraphrase/passes/challenge-r1-other.json"
run adjudication-record --record "$paraphrase"
assert_rc 1
assert_contains "$err" "do not match the round's findings"
jq '.adjudications[0].match_reason = "The two publishers race between reserve | publish."' \
    "$grouped/adjudications/challenge-r1.json" >"$paraphrase/adjudications/challenge-r1.json"
run adjudication-record --record "$paraphrase"
assert_rc 0
assert_contains "$out" '| challenge-r1-codex-cli-1, challenge-r1-other-1 | P1, P2 | P1 |'
assert_contains "$out" '(match rationale — The two publishers race between reserve \| publish.)'
assert_not_contains "$out" '| challenge-r1-other-1 |'
rm "$paraphrase/passes/challenge-r1-codex-cli.json"
run adjudication-record --record "$paraphrase"
assert_rc 1
assert_contains "$err" "do not match the round's findings"
echo "==> optional group evidence is scoped to the adjudicated round"
audit="$test_tmp/grouped-audit"
cp -r "$grouped" "$audit"
rm "$audit/passes/challenge-r1-other.json"
run adjudication-record --record "$audit"
assert_rc 1
assert_contains "$err" "do not match the round's findings by location and substance"
rm "$audit/passes/challenge-r1-codex-cli.json"
run adjudication-record --record "$audit"
assert_rc 0
assert_contains "$out" '| challenge-r1-codex-cli-1, challenge-r1-other-1 | P1, P2 | P1 | n/a |'
assert_contains "$out" '| review-r1-codex-cli-1 | P1 | P2 (override:'
# A deferred action still needs its own source pass even with other rounds present.
jq '.adjudications[0] += {disposition:"defer", adjudicated_priority:"P2", override:{reason:"fixture downgrade"}}' \
    "$audit/adjudications/challenge-r1.json" >"$test_tmp/optional-defer.json"
mv "$test_tmp/optional-defer.json" "$audit/adjudications/challenge-r1.json"
run deferred-findings --record "$audit"
assert_rc 1
assert_contains "$err" 'challenge-r1-codex-cli-1: no matching pass supplied'
other="$grouped/passes/challenge-r1-other.json"
node -e 'const p=require(process.argv[1]); p.payload.findings[0].priority="P3"; require("fs").writeFileSync(process.argv[1],JSON.stringify(p))' "$other"
run adjudication-record --record "$grouped"
assert_rc 1
assert_contains "$err" "challenge-r1-other-1: its adjudication copies reviewer_priority"
node -e 'const p=require(process.argv[1]); p.payload.findings[0].line++; require("fs").writeFileSync(process.argv[1],JSON.stringify(p))' "$other"
run adjudication-record --record "$grouped"
assert_rc 1
assert_contains "$err" "do not match the round's findings by location and substance"

echo "==> cross-document consistency: a pass finding with no adjudication is rejected, not silently invisible"
unadjudicated_pass="${test_tmp}/unadjudicated-pass-finding"
mkdir -p "$unadjudicated_pass"
cp -r "${record_dir}/." "$unadjudicated_pass/"
node -e "
const fs = require('fs');
const p = '${unadjudicated_pass}/passes/challenge-r1-codex-cli.json';
const envelope = JSON.parse(fs.readFileSync(p, 'utf8'));
envelope.payload.findings.push({
    id: 'challenge-r1-codex-cli-99',
    path: 'ai/skills/universal/dev-flow-support/assets/render-dev-flow.mjs',
    line: 1,
    class: 'correctness',
    provenance: 'original',
    fingerprint: 'new',
    priority: 'P1',
    recommended_disposition: 'fix',
    evidence: 'never adjudicated by any document'
});
envelope.payload.counts.P1 += 1;
fs.writeFileSync(p, JSON.stringify(envelope, null, 2));
"
run adjudication-record --record "$unadjudicated_pass"
assert_rc 1
assert_contains "$err" "challenge-r1-codex-cli-99"
assert_contains "$err" "never adjudicated by any supplied adjudication document"

echo "==> cross-document consistency: a drifted reviewer_priority copy is rejected"
drift_priority="${test_tmp}/reviewer-priority-drift"
mkdir -p "$drift_priority"
cp -r "${record_dir}/." "$drift_priority/"
node -e "
const fs = require('fs');
const p = '${drift_priority}/passes/challenge-r1-codex-cli.json';
const envelope = JSON.parse(fs.readFileSync(p, 'utf8'));
envelope.payload.findings[0].priority = 'P0';
fs.writeFileSync(p, JSON.stringify(envelope, null, 2));
"
run deferred-findings --record "$drift_priority"
assert_rc 1
assert_contains "$err" "copies reviewer_priority"

echo "==> cross-document consistency: a pass whose payload declares a different round is rejected"
# The finding id and the adjudicating document both correctly say round 1 —
# only the pass's OWN payload.round (a second, independent encoding) drifts,
# which only the payload-coordinate check (not the finding-id-segment check)
# can catch.
drift_payload_round="${test_tmp}/payload-round-drift"
mkdir -p "$drift_payload_round"
cp -r "${record_dir}/." "$drift_payload_round/"
node -e "
const fs = require('fs');
const p = '${drift_payload_round}/passes/review-r1-codex-cli.json';
const envelope = JSON.parse(fs.readFileSync(p, 'utf8'));
envelope.payload.round = 99;
fs.writeFileSync(p, JSON.stringify(envelope, null, 2));
"
run deferred-findings --record "$drift_payload_round"
assert_rc 1
assert_contains "$err" "its pass payload declares stage/round review/99"

echo "==> cross-document consistency: an integrator pass whose payload declares a different round is rejected"
drift_integration_round="${test_tmp}/payload-integration-round-drift"
mkdir -p "$drift_integration_round"
cp -r "${record_dir}/." "$drift_integration_round/"
node -e "
const fs = require('fs');
const p = '${drift_integration_round}/passes/integration-r1-human.json';
const envelope = JSON.parse(fs.readFileSync(p, 'utf8'));
envelope.payload.integration_round = 99;
fs.writeFileSync(p, JSON.stringify(envelope, null, 2));
"
run deferred-findings --record "$drift_integration_round"
assert_rc 1
assert_contains "$err" "its pass payload declares integration_round 99, but the adjudicating document's round is 1"

echo "==> cross-document consistency: a foreign-run integrator pass cannot masquerade as the current thread-state snapshot"
foreign_integration_pass="${test_tmp}/foreign-integration-snapshot"
mkdir -p "$foreign_integration_pass"
cp -r "${record_dir}/." "$foreign_integration_pass/"
node -e "
const fs = require('fs');
const src = JSON.parse(fs.readFileSync('${foreign_integration_pass}/passes/integration-r1-human.json', 'utf8'));
const foreign = JSON.parse(JSON.stringify(src));
foreign.run.run_id = 'some-other-run';
foreign.payload.integration_round = 99;
foreign.payload.findings = [];
foreign.payload.unanswered_thread_roots = [];
foreign.payload.verdict = 'pending';
fs.writeFileSync('${foreign_integration_pass}/passes/foreign-integration.json', JSON.stringify(foreign, null, 2));
"
run thread-reply-plan --record "$foreign_integration_pass"
assert_rc 0
entry_count_foreign="$(node -e "process.stdout.write(String(JSON.parse(require('fs').readFileSync(0,'utf8')).entries.length))" <<<"$out")"
[ "$entry_count_foreign" = 1 ] ||
    fail "a foreign-run pass must not win 'latest' and hide the real run's open thread, got $entry_count_foreign entries: $out"

echo "==> cross-document consistency: disposition defer is rejected for stage integration"
defer_integration="${test_tmp}/defer-in-integration"
mkdir -p "$defer_integration"
cp -r "${record_dir}/." "$defer_integration/"
node -e "
const fs = require('fs');
const p = '${defer_integration}/adjudications/integration-r1.json';
const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
doc.adjudications[0].disposition = 'defer';
fs.writeFileSync(p, JSON.stringify(doc, null, 2));
"
run deferred-findings --record "$defer_integration"
assert_rc 1
assert_contains "$err" "is not valid for stage integration"

echo "==> cross-document consistency: disposition defer is rejected for adjudicated_priority P0/P1"
defer_p1="${test_tmp}/defer-p1"
mkdir -p "$defer_p1"
cp -r "${record_dir}/." "$defer_p1/"
node -e "
const fs = require('fs');
const p = '${defer_p1}/adjudications/review-r2.json';
const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
const entry = doc.adjudications.find((a) => a.finding_id === 'review-r2-codex-cli-3');
entry.adjudicated_priority = 'P1';
entry.override = { reason: 'adversarial test entry' };
fs.writeFileSync(p, JSON.stringify(doc, null, 2));
"
run deferred-findings --record "$defer_p1"
assert_rc 1
assert_contains "$err" "disposition 'defer' is not valid for adjudicated_priority P1"

echo "==> deferred-findings requires the matching pass for a deferred finding (never a bare finding_id as its location)"
no_pass_deferred="${test_tmp}/deferred-no-pass"
mkdir -p "$no_pass_deferred"
cp -r "${record_dir}/." "$no_pass_deferred/"
rm "${no_pass_deferred}/passes/review-r1-codex-cli.json"
run deferred-findings --record "$no_pass_deferred"
assert_rc 1
assert_contains "$err" "no matching pass supplied"

echo "==> round-table rejects a partial --stage/--round selector instead of guessing"
run round-table --record "$record_dir" --stage review
assert_rc 1
assert_contains "$err" "--stage and --round together"
run round-table --record "$record_dir" --round 2
assert_rc 1
assert_contains "$err" "--stage and --round together"

echo "==> usage: --round rejects a non-integer value instead of silently becoming NaN"
run round-table --record "$record_dir" --stage review --round abc
assert_rc 2

echo "==> usage: --pr rejects a partially-parsed or non-positive value instead of silently truncating"
run publish --record "$record_dir" --repo o/r --pr 1e2 --head "1111111111111111111111111111111111111111" --sections policy-disclosure
assert_rc 2
run publish --record "$record_dir" --repo o/r --pr -5 --head "1111111111111111111111111111111111111111" --sections policy-disclosure
assert_rc 2
run publish --record "$record_dir" --repo o/r --pr 0 --head "1111111111111111111111111111111111111111" --sections policy-disclosure
assert_rc 2

echo "==> usage: --head rejects anything shorter than a full 40-hex sha"
run readiness-input --record "$record_dir" --head nope
assert_rc 2
run readiness-input --record "$record_dir" --head "1111111111111111111111111111111111111"
assert_rc 2
run readiness-input --record "$record_dir" --head "1111111111111111111111111111111111111111"
assert_rc 0

echo "==> usage: --max-retries rejects a partially-parsed value instead of silently truncating"
run publish --record "$record_dir" --repo o/r --pr 1 --head "1111111111111111111111111111111111111111" \
    --sections policy-disclosure --max-retries 1e2
assert_rc 2

echo "==> verdict.json / policy.json shapes are validated, not just parsed as JSON"
bad_verdict="${test_tmp}/bad-verdict.json"
echo '{"outcome": 42}' >"$bad_verdict"
run round-table --record "$record_dir" --stage review --round 2 --verdict "$bad_verdict"
assert_rc 1
assert_contains "$err" "outcome must be a non-empty string"

echo "==> a supplied verified-finding projection must cover its whole stage"
incomplete_verdict="${test_tmp}/incomplete-verified-verdict.json"
jq '.stage = "review" | .verified_findings = [{
      id: "review-r1-codex-cli-1", provenance_status: "verified",
      verified_provenance: "original", fingerprint_status: "verified",
      verified_fingerprint: "new"
    }]' "$record_dir/verdict.json" >"$incomplete_verdict"
run round-table --record "$record_dir" --stage review --round 1 --verdict "$incomplete_verdict"
assert_rc 1
assert_contains "$err" "verified_findings omits adjudicated finding"

echo "==> verified-finding completeness is scoped to exit's ancestry-retained rounds"
retained_verdict="${test_tmp}/retained-verified-verdict.json"
jq --slurpfile pass "$record_dir/passes/review-r1-codex-cli.json" \
    '.stage = "review" | .retained_rounds = [1] | .verified_findings = [
      $pass[0].payload.findings[] | {
        id, provenance_status: "verified", verified_provenance: .provenance,
        fingerprint_status: "verified", verified_fingerprint: .fingerprint
      }
    ]' "$record_dir/verdict.json" >"$retained_verdict"
run round-table --record "$record_dir" --stage review --round 1 --verdict "$retained_verdict"
assert_rc 0

echo "==> retained rounds are ordered, unique, and bind every verified finding"
bad_retained_verdict="${test_tmp}/bad-retained-verdict.json"
jq '.stage = "review" | .retained_rounds = [2, 1] | .verified_findings = []' \
    "$record_dir/verdict.json" >"$bad_retained_verdict"
run round-table --record "$record_dir" --stage review --round 1 --verdict "$bad_retained_verdict"
assert_rc 1
assert_contains "$err" "strictly increasing and unique"
jq '.stage = "review" | .retained_rounds = [2] | .verified_findings = [{
      id: "review-r1-codex-cli-1", provenance_status: "verified",
      verified_provenance: "original", fingerprint_status: "verified",
      verified_fingerprint: "new"
    }]' "$record_dir/verdict.json" >"$bad_retained_verdict"
run round-table --record "$record_dir" --stage review --round 1 --verdict "$bad_retained_verdict"
assert_rc 1
assert_contains "$err" "does not belong to a retained round"

echo "==> an empty verified-finding projection still binds and covers its declared stage"
empty_verified_verdict="${test_tmp}/empty-verified-verdict.json"
jq '.stage = "review" | .verified_findings = []' "$record_dir/verdict.json" >"$empty_verified_verdict"
run round-table --record "$record_dir" --stage review --round 1 --verdict "$empty_verified_verdict"
assert_rc 1
assert_contains "$err" "verified_findings omits adjudicated finding"

echo "==> verified findings require an explicit confidence stage"
stageless_verified_verdict="${test_tmp}/stageless-verified-verdict.json"
jq '.verified_findings = [] | del(.stage)' "$record_dir/verdict.json" >"$stageless_verified_verdict"
run round-table --record "$record_dir" --stage review --round 1 --verdict "$stageless_verified_verdict"
assert_rc 1
assert_contains "$err" "stage must be challenge or review"

echo "==> only a finder-exhausted blocker may render partial, unadjudicated findings"
partial_blocker="${test_tmp}/partial-blocker"
mkdir -p "$partial_blocker"
cp -r "${record_dir}/." "$partial_blocker/"
jq '.adjudications = []' "$record_dir/adjudications/review-r2.json" >"$partial_blocker/adjudications/review-r2.json"
jq '.settlements |= map(select(.finding_id | startswith("review-r2-") | not)) |
    .stage_transitions |= map(select(.stage != "integration"))' \
    "$record_dir/run.json" >"$partial_blocker/run.json"
verified_r1="$(jq '[.payload.findings[] | {
    id, provenance_status: "verified", verified_provenance: .provenance,
    fingerprint_status: "verified", verified_fingerprint: .fingerprint
  }]' "$record_dir/passes/review-r1-codex-cli.json")"
partial_ids="$(jq '[.payload.findings[].id]' "$record_dir/passes/review-r2-codex-cli.json")"
jq -n --argjson findings "$verified_r1" --argjson partial "$partial_ids" '{
    stage: "review", outcome: "capped", reason: "finder_unavailable",
    rounds_counted: 1, incomplete_round: 2, next_round: null,
    corrections: [], verified_findings: $findings, partial_findings: $partial
  }' >"$partial_blocker/verdict.json"
run blocker-comment --record "$partial_blocker" --head "$render_head"
assert_rc 0
assert_contains "$out" "unadjudicated partial-round evidence"
assert_contains "$out" "review-r2-codex-cli-1"

assert_partial_pass_rejected() {
    local case_name="$1"
    local jq_filter="$2"
    local expected="$3"
    local case_dir="${test_tmp}/partial-${case_name}"
    local pass_file="${case_dir}/passes/review-r2-codex-cli.json"

    mkdir -p "$case_dir"
    cp -r "${partial_blocker}/." "$case_dir/"
    jq "$jq_filter" "$pass_file" >"${case_dir}/mutated-pass.json"
    mv "${case_dir}/mutated-pass.json" "$pass_file"
    run blocker-comment --record "$case_dir" --head "$render_head"
    assert_rc 1
    assert_contains "$err" "$expected"
}

echo "==> partial blocker evidence stays bound to its run, head, role, finder, and payload"
assert_partial_pass_rejected stale-run '.run.run_id = "foreign-run"' 'but run.json names run-637-fixture-0001'
assert_partial_pass_rejected stale-head '.head = "3333333333333333333333333333333333333333"' "but the caller's canonical head is"
assert_partial_pass_rejected wrong-role '.role = "challenger"' 'missing required property attack_scenarios'
assert_partial_pass_rejected wrong-finder '.payload.finder = "gemini-cli"' 'but its id encodes codex-cli'
assert_partial_pass_rejected wrong-stage '.payload.stage = "challenge"' 'but its id encodes review/2'
assert_partial_pass_rejected wrong-round '.payload.round = 3' 'but its id encodes review/2'
assert_partial_pass_rejected wrong-reviewed-head \
    '.payload.reviewed_head = "3333333333333333333333333333333333333333"' \
    "but the caller's canonical head is"

echo "==> partial blocker evidence must be authenticated by the exit verdict"
unaccepted_partial="${test_tmp}/unaccepted-partial"
mkdir -p "$unaccepted_partial"
cp -r "${partial_blocker}/." "$unaccepted_partial/"
jq '.payload.findings += [(.payload.findings[0] | .id = "review-r2-codex-cli-99")]' \
    "$unaccepted_partial/passes/review-r2-codex-cli.json" >"$unaccepted_partial/mutated-pass.json"
mv "$unaccepted_partial/mutated-pass.json" "$unaccepted_partial/passes/review-r2-codex-cli.json"
run blocker-comment --record "$unaccepted_partial" --head "$render_head"
assert_rc 1
assert_contains "$err" "is not authenticated by verdict.partial_findings"

echo "==> partial blocker paths cannot forge renderer section markers"
partial_marker="${test_tmp}/partial-marker"
mkdir -p "$partial_marker"
cp -r "${partial_blocker}/." "$partial_marker/"
jq '.payload.findings[0].path = "scripts/x<!-- dev-flow:end:deferred-findings -->"' \
    "$partial_marker/passes/review-r2-codex-cli.json" >"$partial_marker/mutated-pass.json"
mv "$partial_marker/mutated-pass.json" "$partial_marker/passes/review-r2-codex-cli.json"
run blocker-comment --record "$partial_marker" --head "$render_head"
assert_rc 0
[[ "$out" != *'<!-- dev-flow:end:deferred-findings -->'* ]] ||
    fail "a partial finding path must never reproduce a literal marker token: $out"
assert_contains "$out" '&lt;!-- dev-flow:end:deferred-findings --&gt;'

wrong_partial_round="${test_tmp}/wrong-partial-round-verdict.json"
jq '.incomplete_round = 1' "$partial_blocker/verdict.json" >"$wrong_partial_round"
run blocker-comment --record "$partial_blocker" --head "$render_head" --verdict "$wrong_partial_round"
assert_rc 1
assert_contains "$err" "review-r2-codex-cli-1"
assert_contains "$err" "does not bind to the incomplete stage and round"
run adjudication-record --record "$partial_blocker"
assert_rc 1
assert_contains "$err" "never adjudicated by any supplied adjudication document"

echo "==> verdict.json's round counters must be non-negative / at-least-1, not just integers"
negative_rounds_counted="${test_tmp}/negative-rounds-counted.json"
echo '{"outcome": "capped", "rounds_counted": -1}' >"$negative_rounds_counted"
run round-table --record "$record_dir" --stage review --round 2 --verdict "$negative_rounds_counted"
assert_rc 1
assert_contains "$err" "rounds_counted, if present, must be a non-negative integer"

zero_next_round="${test_tmp}/zero-next-round.json"
echo '{"outcome": "capped", "next_round": 0}' >"$zero_next_round"
run round-table --record "$record_dir" --stage review --round 2 --verdict "$zero_next_round"
assert_rc 1
assert_contains "$err" "next_round, if present, must be null or a positive integer"

bad_policy="${test_tmp}/bad-policy.json"
echo '{"rigor": {"level": "standard"}}' >"$bad_policy"
run policy-disclosure --record "$record_dir" --policy "$bad_policy"
assert_rc 1
assert_contains "$err" "rigor.source must be a non-empty string"

echo "==> policy.json's individual round-cap values are validated, not just the container"
bad_cap="${test_tmp}/bad-cap-policy.json"
echo '{"rigor": {"level": "standard", "source": "default_rigor"}, "rounds": {"challenge": "three"}}' >"$bad_cap"
run policy-disclosure --record "$record_dir" --policy "$bad_cap"
assert_rc 1
assert_contains "$err" "rounds.challenge must be a non-negative integer"

echo "==> policy.json's rounds cannot be omitted or partial — every cap is required"
missing_rounds="${test_tmp}/missing-rounds-policy.json"
echo '{"rigor": {"level": "standard", "source": "default_rigor"}}' >"$missing_rounds"
run policy-disclosure --record "$record_dir" --policy "$missing_rounds"
assert_rc 1
assert_contains "$err" "rounds must be an object"

partial_rounds="${test_tmp}/partial-rounds-policy.json"
echo '{"rigor": {"level": "standard", "source": "default_rigor"}, "rounds": {"challenge": 3, "review": 3, "integration": 4, "remediation": 4}}' >"$partial_rounds"
run policy-disclosure --record "$record_dir" --policy "$partial_rounds"
assert_rc 1
assert_contains "$err" "rounds.min_rounds must be a positive integer"

# harmon-devkit#2139: min_rounds is a floor on the CONFIDENCE stages only. 0 is
# valid exactly when both challenge and review are 0 (what the template writes
# with Codex review off) and invalid while either is enabled — integration plays
# no part in that decision. Every case below uses a bare record (no adjudicated
# challenge/review rounds), because a record that adjudicated a round of a
# stage whose cap is 0 is rejected by a different, correct check.
bare_zero_record="${test_tmp}/bare-zero-record"
mkdir -p "$bare_zero_record/adjudications" "$bare_zero_record/passes"
# Only the stages that survive when challenge, review and integration are all
# off: no cycles, no findings, no settlements, no evidence markers.
jq '.stage_transitions |= map(select(.stage != "challenge" and .stage != "review")) |
    .evidence_comments = [] | .settlements = [] | del(.receipts)' \
    "$record_dir/run.json" >"$bare_zero_record/run.json"

min_rounds_policy() {
    # $1 challenge, $2 review, $3 integration, $4 min_rounds (a JSON literal)
    jq -n --argjson c "$1" --argjson r "$2" --argjson i "$3" --argjson m "$4" \
        '{rigor: {level: "standard", source: "default_rigor"},
          rounds: {challenge: $c, review: $r, integration: $i, remediation: 4, min_rounds: $m}}' \
        >"${test_tmp}/min-rounds-policy.json"
    printf '%s' "${test_tmp}/min-rounds-policy.json"
}

echo "==> min_rounds 0 stays invalid while any confidence stage is enabled"
for stages in '3 3 4' '0 3 4' '3 0 4' '0 3 0' '3 0 0'; do
    read -r c r i <<<"$stages"
    run policy-disclosure --record "$bare_zero_record" --policy "$(min_rounds_policy "$c" "$r" "$i" 0)"
    assert_rc 1
    assert_contains "$err" "rounds.min_rounds must be a positive integer"
done

echo "==> min_rounds 0 is accepted when challenge and review are both 0, whatever integration is"
for stages in '0 0 0' '0 0 4'; do
    read -r c r i <<<"$stages"
    run policy-disclosure --record "$bare_zero_record" --policy "$(min_rounds_policy "$c" "$r" "$i" 0)"
    assert_rc 0
    assert_contains "$out" "min_rounds 0"
done

echo "==> a positive min_rounds is still accepted when both confidence stages are off"
run policy-disclosure --record "$bare_zero_record" --policy "$(min_rounds_policy 0 0 0 1)"
assert_rc 0
assert_contains "$out" "min_rounds 1"

echo "==> a missing, negative, or fractional min_rounds is invalid even when both confidence stages are off"
for bad in -1 0.5 '"0"' null; do
    run policy-disclosure --record "$bare_zero_record" --policy "$(min_rounds_policy 0 0 0 "$bad")"
    assert_rc 1
    assert_contains "$err" "rounds.min_rounds must be a non-negative integer"
done

echo "==> malformed policy-reader disclosures are rejected instead of partially rendered"
bad_structured_disclosure="${test_tmp}/bad-structured-disclosure.json"
jq '.disclosures = [{code: "off-profile-tier", role: "implementer", tier: "economy", profile_tier: "standard"}]' \
    "$record_dir/policy.json" >"$bad_structured_disclosure"
run policy-disclosure --record "$record_dir" --policy "$bad_structured_disclosure"
assert_rc 1
assert_contains "$err" 'off-profile-tier entry must contain exactly string fields'
bad_disclosure_code="${test_tmp}/bad-disclosure-code.json"
jq '.disclosures = [{code: "unsupported-policy-disclosure"}]' \
    "$record_dir/policy.json" >"$bad_disclosure_code"
run policy-disclosure --record "$record_dir" --policy "$bad_disclosure_code"
assert_rc 1
assert_contains "$err" 'use a recognized policy-reader code'

echo "==> cross-document consistency: a policy cap contradicted by a supplied adjudication round is rejected"
# This is the record directory's OWN policy.json (not --policy).
contradicted_cap="${test_tmp}/policy-cap-contradicted"
mkdir -p "$contradicted_cap"
cp -r "${record_dir}/." "$contradicted_cap/"
node -e "
const fs = require('fs');
const p = '${contradicted_cap}/policy.json';
const policy = JSON.parse(fs.readFileSync(p, 'utf8'));
policy.rounds.challenge = 0;
fs.writeFileSync(p, JSON.stringify(policy, null, 2));
"
run deferred-findings --record "$contradicted_cap"
assert_rc 1
assert_contains "$err" "rounds.challenge cap is 0, but round 1 was supplied for stage challenge"

echo "==> harmon-devkit#1239: an over-cap round is projected only when run.json authorizes it"
# The cap stays the resolved value in policy.json; run.json's
# cap_authorizations[] is what admits review round 2 under a review cap of 1.
over_cap="${test_tmp}/over-cap-authorized"
mkdir -p "$over_cap"
cp -r "${record_dir}/." "$over_cap/"
node -e "
const fs = require('fs');
const p = '${over_cap}/policy.json';
const policy = JSON.parse(fs.readFileSync(p, 'utf8'));
policy.rounds.review = 1;
fs.writeFileSync(p, JSON.stringify(policy, null, 2));
"
over_cap_unauthorized="${test_tmp}/over-cap-unauthorized"
over_cap_gap="${test_tmp}/over-cap-gap"
cp -r "$over_cap" "$over_cap_unauthorized"
cp -r "$over_cap" "$over_cap_gap"
authorize_rounds() {
    node -e "
const fs = require('fs');
const p = process.argv[1] + '/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
run.cap_authorizations = process.argv.slice(2).map((round) => ({
  stage: 'review', round: Number(round), actor: 'maintainer', instruction: 'do 1 more review round', at: '2026-10-12T00:00:00Z',
}));
fs.writeFileSync(p, JSON.stringify(run, null, 2));
" "$@"
}
authorize_rounds "$over_cap" 2
authorize_rounds "$over_cap_gap" 3
run adjudication-record --record "$over_cap"
assert_rc 0
assert_contains "$out" "<summary>review round 2/1 (authorized) — reviewed"
assert_contains "$out" "<summary>review round 1 — reviewed"
run round-table --record "$over_cap" --stage review --round 2
assert_rc 0
assert_contains "$out" "<summary>review round 2/1 (authorized) — reviewed"
for refused in "$over_cap_unauthorized" "$over_cap_gap"; do
    run adjudication-record --record "$refused"
    assert_rc 1
    assert_contains "$err" "rounds.review cap is 1, but round 2 was supplied for stage review and run.json records no cap authorization admitting it"
done
# policy.json is read, never rewritten: the resolved cap is still 1.
[ "$(node -e "process.stdout.write(String(require('${over_cap}/policy.json').rounds.review))")" = "1" ] ||
    fail "rendering an authorized over-cap round rewrote policy.json's resolved review cap"

echo "==> #683: the ledger and PR budget cite only used authorizations, against the original cap"
manual="$(sed -n '/^\*\*Maintainer-authorized rounds past the cap/,/^\*\*The integration cap charges/p' \
    "$repo_root/ai/skills/universal/integrate/SKILL.md" | tr -s '[:space:]' ' ')"
assert_contains "$manual" 'advisory Codex charges (`gates=false` with a positive budget)'
assert_contains "$manual" 'integrator excludes advisory reviews from verdict aggregation'
assert_contains "$manual" 'clears reservation debt or replaces an admitted receipt'
assert_contains "$manual" 'retained advisory quota reply (exit 15) can still require a matching terminal receipt'
assert_contains "$manual" 'report the recovery blocker'
assert_contains "$manual" 'without inventing or skipping evidence or moving the head'
assert_contains "$manual" 'independent checker and run evidence to bind the run, PR, head and cycle'
assert_contains "$manual" 'latest corrected counters and the matching grant'
assert_contains "$manual" 'report unresolved spend without guessing'
assert_contains "$manual" 'original charge against the original cap and the cycle ordinal separately'
assert_contains "$manual" 'A citation never proves review completion'
assert_contains "$manual" 'remove refunded or superseded citations'
assert_contains "$manual" 'Blocked collection on an unchanged head'
assert_contains "$manual" 'thread resolution is unavailable'
assert_contains "$manual" 'neither a pass nor a settlement can yet be recorded'
assert_contains "$manual" 'independently verify the terminal spend and its authorization'
assert_contains "$manual" 'manual citation rules below in the live ledger and beside the PR budget, outside generated blocks'
assert_contains "$manual" 'Give no review credit and keep the blocker in place'
assert_contains "$manual" 'When the renderer accounts for that charge, remove the manual citation'
assert_contains "$manual" 'same protections as `escapeCell`'
# A pre-PR solo stop reaches the implementation procedure before integration.
solo_close="$(sed -n '/^### 6a\./,/^## 7\./p' "$repo_root/ai/skills/universal/implement/SKILL.md" |
    sed -n '/^6\. /,/^$/p' | tr -s '[:space:]' ' ')"
assert_contains "$solo_close" 'While a cap decision is pending'
assert_contains "$solo_close" 'keep the same run open and its slate lock held'
assert_contains "$solo_close" 'record the extension before resuming in the same run'
assert_contains "$solo_close" 'Only a final stop short of promotion'
assert_contains "$solo_close" 'After `promote` or `close`, release the slate lock'
assert_contains "$manual" 'For solo runs follow `/implement` § 6a step 6'
assert_contains "$manual" 'Its `reserve` reads extensions only from the supplied run record'
assert_contains "$manual" 'stop and escalate before triggering review'
assert_contains "$manual" 'Never bypass the checker or raise the cap'
assert_contains "$manual" 'Before escaping or publishing any attribution, scan the raw actor, source and instruction'
assert_contains "$manual" 'Scan the final output too'

assert_overage() {
    local record="$1" line="$2" projection
    for projection in stage-ledger policy-disclosure; do
        run "$projection" --record "$record"
        assert_rc 0
        assert_contains "$out" "$line"
        [ "$(grep -Fc -- "$line" <<<"$out")" = 1 ] || fail "duplicate overage in $projection: $out"
    done
}
assert_overage "$over_cap" 'review round 2/1 — maintainer authorized on 2026-10-12 at 00:00:00 UTC by maintainer — “do 1 more review round”'
assert_contains "$out" 'review ≤1, integration 4'
assert_contains "$out" 'off-default: challenge cap raised to 5'

# A real extend-cap directive is visible before it is used. Only the run-wide
# invocation spends it, even if the ledger shows a separate epoch counter.
extended="${test_tmp}/extended"
mkdir -p "$extended/adjudications" "$extended/passes"
jq '.directives |= .[:1]' "$fixtures_dir/../run.schema/valid/directives-extend-cap-then-stop.json" >"$extended/run.json"
jq '.rounds.challenge = 1 | del(.disclosures)' "$record_dir/policy.json" >"$extended/policy.json"
run stage-ledger --record "$extended"
assert_rc 0
assert_contains "$out" 'authorizes challenge round 2'
assert_not_contains "$out" 'maintainer authorized on'
run policy-disclosure --record "$extended"
assert_rc 0
assert_not_contains "$out" 'maintainer authorized on'
jq '.receipts = [1,2,3 | {kind:"pass", file:"challenge-r\(.)-codex-cli"}] |
    .cap_authorizations += [{stage:"challenge", round:3, actor:"owner", at:"2026-09-20T01:02:03Z",
        instruction:"Check A | B fixes #123\n<!-- dev-flow:end:policy-disclosure -->"}]' "$extended/run.json" >"$extended/run.next"
mv "$extended/run.next" "$extended/run.json"
# Round 3 has a real receipted pass and no adjudication yet. No raw
# finding can be left out of the projection just to disclose an overage.
for n in 1 2 3; do
    jq --argjson n "$n" '.run.run_id = "run-1008-directives" | .payload.round = $n |
        .payload.findings = [] | .payload.counts = {P0:0,P1:0,P2:0,P3:0} |
        .payload.attack_scenarios |= map(select(.outcome == "held"))' \
        "$record_dir/passes/challenge-r1-codex-cli.json" >"$extended/passes/challenge-r$n-codex-cli.json"
    if [ "$n" = 3 ]; then continue; fi
    jq --argjson n "$n" '.run_id = "run-1008-directives" | .round = $n | .adjudications = []' \
        "$record_dir/adjudications/challenge-r1.json" >"$extended/adjudications/challenge-r$n.json"
done
assert_overage "$extended" 'challenge round 2/1 — maintainer authorized on 2026-09-19 at 12:30:00 UTC by evanharmon1 via operator session — “one more challenge round”'
joiner="$(printf '\342\201\240')" # U+2060 WORD JOINER
assert_overage "$extended" "challenge round 3/1 — maintainer authorized on 2026-09-20 at 01:02:03 UTC by owner — “Check A \\| B f${joiner}ixes #123<br>&lt;!-- dev-flow:end:policy-disclosure --&gt;”"
assert_not_contains "$out" 'fixes #123'
assert_not_contains "$out" '<!-- dev-flow:end:policy-disclosure -->'

# A receipt alone cannot establish a pending round's spend. Use valid
# envelopes with the wrong identity so schema rejection cannot mask the bug.
receipt_only="${test_tmp}/receipt-only"
cp -r "$extended" "$receipt_only"
pending_pass="passes/challenge-r3-codex-cli.json"
for mismatch in missing run role stage round slot head; do
    case "$mismatch" in
    missing) mv "$receipt_only/$pending_pass" "$receipt_only/passes/challenge-r3-other.json" ;;
    run) jq '.run.run_id = "foreign-run"' "$extended/$pending_pass" >"$receipt_only/$pending_pass" ;;
    role) jq '.role = "reviewer" | del(.payload.attack_scenarios)' "$extended/$pending_pass" >"$receipt_only/$pending_pass" ;;
    stage) jq '.role = "reviewer" | .payload.stage = "review" | del(.payload.attack_scenarios)' "$extended/$pending_pass" >"$receipt_only/$pending_pass" ;;
    round) jq '.payload.round = 2' "$extended/$pending_pass" >"$receipt_only/$pending_pass" ;;
    slot) jq '.payload.slot = "another-slot"' "$extended/$pending_pass" >"$receipt_only/$pending_pass" ;;
    head) jq '.payload.reviewed_head = ("2"*40)' "$extended/$pending_pass" >"$receipt_only/$pending_pass" ;;
    esac
    for projection in stage-ledger policy-disclosure; do
        run "$projection" --record "$receipt_only"
        assert_rc 1
        assert_contains "$err" 'confidence receipt without a matching pass: challenge-r3-codex-cli'
    done
done

# A partial audit can retain adjudication (round 2) or proof of exhaustion
# (round 3) independently of the underlying pass files.
partial_spend="${test_tmp}/partial-spend"
cp -r "$extended" "$partial_spend"
rm "$partial_spend/passes/challenge-r2-codex-cli.json" "$partial_spend/$pending_pass"
jq '.stages.challenge.finders = ["codex-cli","second"]' "$extended/policy.json" >"$partial_spend/policy.json"
jq '.slot_failures = [{stage:"challenge",round:3,slot:"second",reason:"finder_unavailable"}]' \
    "$extended/run.json" >"$partial_spend/run.json"
assert_overage "$partial_spend" 'challenge round 2/1 — maintainer authorized on'
assert_overage "$partial_spend" 'challenge round 3/1 — maintainer authorized on'

# All three rounds are present, but the pending receipt exceeds the grant.
receipt_over="${test_tmp}/receipt-over"
cp -r "$extended" "$receipt_over"
jq 'del(.cap_authorizations[1])' "$extended/run.json" >"$receipt_over/run.json"
for projection in stage-ledger policy-disclosure; do
    run "$projection" --record "$receipt_over"
    assert_rc 1
    assert_contains "$err" 'challenge round 3 exceeds the authorized ceiling of 2'
done

# A copied audit can retain round 3's receipt and pass but lose round 2.
receipt_gap="${test_tmp}/receipt-gap"
cp -r "$extended" "$receipt_gap"
rm "$receipt_gap/adjudications/challenge-r2.json" "$receipt_gap/passes/challenge-r2-codex-cli.json"
jq 'del(.receipts[1])' "$extended/run.json" >"$receipt_gap/run.json"
for projection in stage-ledger policy-disclosure; do
    run "$projection" --record "$receipt_gap"
    assert_rc 1
    assert_contains "$err" 'challenge rounds are not contiguous from 1'
done

# Literal markup in the original instruction must survive both citations.
markup="${test_tmp}/markup"
cp -r "$extended" "$markup"
node --input-type=module - "$markup/run.json" "$asset_dir" <<'JS'
import { readFileSync, writeFileSync } from 'node:fs'
const [file, assets] = process.argv.slice(2)
const { chainDigest } = await import(`${assets}/run-record.mjs`)
const run = JSON.parse(readFileSync(file))
const instruction = 'Review <br> and **bold** with `code` &amp; [link](url) | fixes #123\n<!-- dev-flow:end:policy-disclosure -->'
const { seq, digest, prev_digest, ...content } = run.directives[0]
Object.assign(content, { actor: '**owner**', source: '<chat>', instruction })
run.directives[0] = { seq, ...content, prev_digest, digest: chainDigest(content, prev_digest) }
Object.assign(run.cap_authorizations[0], { actor: content.actor, instruction })
writeFileSync(file, JSON.stringify(run))
JS
literal='Review &lt;br&gt; and \*\*bold\*\* with \`code\` &amp;amp; \[link\](url)'
assert_overage "$markup" "by \\*\\*owner\\*\\* via &lt;chat&gt; — “$literal \\| f${joiner}ixes #123<br>&lt;!-- dev-flow:end:policy-disclosure --&gt;”"
run stage-ledger --record "$markup"
assert_rc 0
assert_not_contains "$out" 'Review <br>'
assert_not_contains "$out" '**owner**'
assert_contains "$manual" 'Review &lt;br&gt; and \*\*bold\*\*'

echo "==> #683: scan raw cap attribution before Markdown escaping"
private_record="${test_tmp}/private-attribution"
cp -r "$extended" "$private_record"
node --input-type=module - "$private_record" "$asset_dir" <<'JS'
import { spawnSync } from 'node:child_process'
import { readFileSync, writeFileSync } from 'node:fs'
const [dir, assets] = process.argv.slice(2)
const { chainDigest } = await import(`${assets}/run-record.mjs`)
// Build a deterministic mock in memory. Never echo inputs or child output,
// even when a check fails.
const mock = ['ghp', Array.from({ length: 36 }, (_, i) => ((i * 7) % 36).toString(36)).join('')].join('_')
function scan(input) {
  const result = spawnSync('gitleaks', ['detect', '--pipe', '--no-banner', '--exit-code', '0',
    '--report-format', 'json', '--report-path', '-'], { input, encoding: 'utf8' })
  if (result.status !== 0) throw new Error('mock scan failed')
  try { return JSON.parse(result.stdout) } catch { throw new Error('invalid mock scan report') }
}
const match = scan(mock).find((finding) => finding.Secret === mock)
if (!match || scan(mock.replace('_', '\\_')).length) throw new Error('expected detection only on raw mock')
const file = `${dir}/run.json`
const run = JSON.parse(readFileSync(file))
const { seq, digest, prev_digest, ...content } = run.directives[0]
Object.assign(content, { actor: mock, source: mock, instruction: mock })
run.directives[0] = { seq, ...content, prev_digest, digest: chainDigest(content, prev_digest) }
Object.assign(run.cap_authorizations[0], { actor: mock, instruction: mock })
writeFileSync(file, JSON.stringify(run))
for (const projection of ['stage-ledger', 'policy-disclosure', 'directives']) {
  const result = spawnSync(process.execPath, [`${assets}/render-dev-flow.mjs`, projection, '--record', dir], { encoding: 'utf8' })
  const text = result.stdout.replaceAll('\\', '')
  const count = text.split(`[REDACTED:${match.RuleID}]`).length - 1
  if (result.status !== 0 || text.includes(mock) || result.stderr.includes(mock) || count !== (projection === 'stage-ledger' ? 6 : 3)) {
    throw new Error(`${projection} did not safely redact cap attribution`)
  }
}
JS

jq '.run.run_id = "run-1008-directives" | .payload.round = 3 |
    (.payload.findings[].id, .payload.attack_scenarios[].finding_id) |=
        (if . then sub("challenge-r1"; "challenge-r3") else . end)' \
    "$record_dir/passes/challenge-r1-codex-cli.json" >"$extended/passes/challenge-r3-codex-cli.json"
for projection in stage-ledger policy-disclosure; do
    run "$projection" --record "$extended"
    assert_rc 1
    assert_contains "$err" 'challenge-r3-codex-cli-1 was never adjudicated'
done

echo "==> authorization collection and trajectory validation agree across render projections"
auth_duplicate="${test_tmp}/authorization-duplicate"
cp -r "$over_cap" "$auth_duplicate"
authorize_rounds "$auth_duplicate" 2 2
run adjudication-record --record "$auth_duplicate"
assert_rc 1
assert_contains "$err" "duplicates cap_authorizations"
auth_noncontiguous="${test_tmp}/authorization-noncontiguous"
cp -r "$over_cap" "$auth_noncontiguous"
# A projection with no pass enrichment must still reject a round-2-only history.
rm -rf "$auth_noncontiguous/passes"
rm "$auth_noncontiguous/adjudications/review-r1.json"
jq '.settlements |= map(select(.finding_id | startswith("review-r1-") | not))' \
    "$auth_noncontiguous/run.json" >"$auth_noncontiguous/run.next"
mv "$auth_noncontiguous/run.next" "$auth_noncontiguous/run.json"
run adjudication-record --record "$auth_noncontiguous"
assert_rc 1
assert_contains "$err" "review rounds are not contiguous from 1"
for reason in finder_unavailable breadth_exhausted; do
    auth_partial="${test_tmp}/authorized-${reason}"
    cp -r "$partial_blocker" "$auth_partial"
    authorize_rounds "$auth_partial" 2
    jq '.rounds.review = 1' "$auth_partial/policy.json" >"$auth_partial/policy.next"
    mv "$auth_partial/policy.next" "$auth_partial/policy.json"
    jq --arg reason "$reason" '.reason = $reason' "$auth_partial/verdict.json" >"$auth_partial/verdict.next"
    mv "$auth_partial/verdict.next" "$auth_partial/verdict.json"
    run blocker-comment --record "$auth_partial" --head "$render_head"
    assert_rc 0
    assert_contains "$out" 'Spent: review 1/1 (authorized) · incomplete round 2'
done

echo "==> #683: dispatch preserves the original denominator and readiness input"
push_rule="$(sed -n '/^- \*\*One conventional commit per adjudicated round/,/^- \*\*Findings are hypotheses/p' \
    "$repo_root/AGENTS.md" | tr -s '[:space:]' ' ')"
assert_contains "$push_rule" 'With a positive `integration` cap'
assert_contains "$push_rule" "both the reviewer's budget and the stage ceiling"
assert_contains "$push_rule" 'including any authorized extra charge under the rule below'
assert_contains "$push_rule" 'Otherwise start no cycle'
finder_limits="$(sed -n '/Each finder uses its own checker state/,/The run owner alone drives cycle transitions/p' \
    "$repo_root/ai/skills/universal/integrate/SKILL.md" | tr -s '[:space:]' ' ')"
assert_contains "$finder_limits" "checks only this run's charged total"
assert_contains "$finder_limits" "verify each finder's remaining per-PR budget across all runs"
assert_contains "$finder_limits" 'Stop and escalate if spend is uncertain'
assert_contains "$finder_limits" 'Count every non-Codex cycle, even if marked exempt'
assert_contains "$finder_limits" 'default budget is the original, unextended `integration` cap'
assert_contains "$finder_limits" 'validated same-run receipts prove the explicit budget was spent'
assert_contains "$finder_limits" 'stop and escalate without another trigger or a waiver'
assert_contains "$finder_limits" 'never an explicit finder budget or the separate exempt ceiling'
assert_contains "$finder_limits" 'checker can classify it and will refuse any excess charge before reservation'
assert_contains "$finder_limits" 'If unseen spend from prior runs could let an excess charge through, stop'
assert_contains "$finder_limits" 'Carries and retries add no charge'
dispatch="$(sed -n '/the resolved `integration_round` ordinal/,/the resolved `stages.integration.review_trigger`/p' \
    "$repo_root/ai/skills/universal/integrate/SKILL.md" | tr -s '[:space:]' ' ')"
assert_contains "$dispatch" 'original `integration` cap as the disclosure denominator'
assert_contains "$dispatch" 'pass it unchanged to the readiness gate'
assert_not_contains "$dispatch" 'pass it unchanged to `reserve`'

echo "==> integration renderer uses charged cycles rather than adjudication rounds"
integration_cap_record="${test_tmp}/integration-cap-authorized"
cp -r "$record_dir" "$integration_cap_record"
node --input-type=module - "$integration_cap_record" <<'JS'
import fs from 'node:fs';
const dir = process.argv[2];
const edit = (file, fn) => { const p = `${dir}/${file}`; const d=JSON.parse(fs.readFileSync(p)); fn(d); fs.writeFileSync(p,JSON.stringify(d)); };
edit('policy.json', d => {d.rounds.integration=1;});
edit('run.json', d => {d.cap_authorizations=[{stage:'integration',round:2,actor:'maintainer',instruction:'run charged cycle 2',at:'2026-10-16T00:00:00Z'}];});
// Cycle 3 is exempt; round 4 reflects the retry of charged cycle 2.
edit('passes/integration-r1-human.json', d => {
 d.payload.integration_round=4;
 Object.assign(d.payload.codex_cycle,{cycle:3,charged:2,exempt:1});
 for (const f of d.payload.findings) f.id=f.id.replace('integration-r1-','integration-r4-');
});
edit('adjudications/integration-r1.json', d => {
 d.round=4;
 for (const e of d.adjudications) { e.finding_id=e.finding_id.replace('integration-r1-','integration-r4-'); e.checkpoint={attacks_remediation:false}; }
});
JS
run round-table --record "$integration_cap_record" --stage integration --round 4
assert_rc 0
assert_contains "$out" 'round 4 · charged cycle 2/1 (authorized)'
assert_overage "$integration_cap_record" 'integration round 2/1 (+1 exempt, +0 carried) — maintainer authorized on 2026-10-16 at 00:00:00 UTC by maintainer — “run charged cycle 2”'
assert_not_contains "$out" 'integration round 4/1'
retry_record="${test_tmp}/integration-retry"
cp -r "$integration_cap_record" "$retry_record"
jq '.payload |= (.integration_round = 5 | .findings = [] | .unanswered_thread_roots = [] |
    .verdict = "pending" | .codex_cycle |= (.attempt = 2 | .exit_code = 11 | del(.accepted)))' \
    "$retry_record/passes/integration-r1-human.json" >"$retry_record/passes/integration-r5-integrator.json"
jq '.cap_authorizations += [(.cap_authorizations[0] | .round = 3 | .instruction = "future cycle")]' \
    "$retry_record/run.json" >"$retry_record/run.next"
mv "$retry_record/run.next" "$retry_record/run.json"
assert_overage "$retry_record" 'integration round 2/1 (+1 exempt, +0 carried) — maintainer authorized on 2026-10-16'
assert_not_contains "$out" 'future cycle'
# Without receipts, a saved pending diagnostic for cycle 4 must neither
# spend the next grant nor displace the terminal evidence for charge 2.
jq '.payload.integration_round = 6 | .payload.codex_cycle += {cycle:4,charged:3,attempt:1}' \
    "$retry_record/passes/integration-r5-integrator.json" >"$retry_record/passes/integration-r6-integrator.json"
for projection in stage-ledger policy-disclosure; do
    run "$projection" --record "$retry_record"
    assert_rc 0
    assert_contains "$out" 'integration round 2/1 (+1 exempt, +0 carried)'
    assert_not_contains "$out" 'integration round 3/1'
done
# A terminal escalation on that cycle does establish spend.
jq '.payload |= (.integration_round = 7 | .verdict = "escalate" | .codex_cycle += {attempt:2,exit_code:13})' \
    "$retry_record/passes/integration-r6-integrator.json" >"$retry_record/passes/integration-r7-integrator.json"
assert_overage "$retry_record" 'integration round 3/1 (+1 exempt, +0 carried)'
jq '.receipts = []' "$retry_record/run.json" >"$retry_record/run.next"
mv "$retry_record/run.next" "$retry_record/run.json"
run policy-disclosure --record "$retry_record"
assert_rc 0
assert_not_contains "$out" 'maintainer authorized on'

echo "==> #683: the latest numeric pass corrects the split and a carry spends no new cycle"
corrected="${test_tmp}/corrected"
cp -r "$record_dir" "$corrected"
cp "$integration_cap_record"/{policy,run}.json "$corrected/"
# Lexical order (10 before 2) would restore the obsolete charged count.
jq '.payload |= (.integration_round = 2 | .verdict = "clean" | .applied_dispositions = [] |
    .unanswered_thread_roots = [] | .findings = [] |
    .codex_cycle += {cycle:2,charged:2,exempt:0,exit_code:0})' \
    "$record_dir/passes/integration-r1-human.json" >"$corrected/passes/integration-r2-integrator.json"
jq '.payload.integration_round = 10 | .payload.codex_cycle += {charged:1,exempt:1}' \
    "$corrected/passes/integration-r2-integrator.json" >"$corrected/passes/integration-r10-integrator.json"
trailing="${test_tmp}/missing-correction"
cp -r "$corrected" "$trailing"
jq '.receipts = [2,10 | {kind:"pass", file:"integration-r\(.)-integrator"}]' \
    "$corrected/run.json" >"$trailing/run.json"
rm "$trailing/passes/integration-r10-integrator.json"
for projection in stage-ledger policy-disclosure; do
    run "$projection" --record "$trailing"
    assert_rc 1
    assert_contains "$err" 'integration spend indeterminate: missing pass for integration-r10-integrator'
done
cp "$corrected/passes/integration-r10-integrator.json" "$trailing/passes/"
rm "$trailing/passes/integration-r2-integrator.json"
for projection in stage-ledger policy-disclosure; do
    run "$projection" --record "$trailing"
    assert_rc 0
    assert_not_contains "$out" 'maintainer authorized on'
done
for projection in stage-ledger policy-disclosure; do
    run "$projection" --record "$corrected"
    assert_rc 0
    assert_not_contains "$out" 'maintainer authorized on'
done
jq '.payload.integration_round = 11 | .head = ("3"*40) |
    .payload.codex_cycle += {head:.head,cycle:3,charged:2,exempt:1,
        carried:{origin_head:("2"*40),attests_head:.head,from_head:("4"*40),
        base_sha:("5"*40),change_id:("6"*40),algorithm:"git-diff-digest/three-dot/v1",
        generation:2,carried_at:"2026-10-16T01:00:00Z"}}' \
    "$corrected/passes/integration-r10-integrator.json" >"$corrected/passes/integration-r11-integrator.json"
assert_overage "$corrected" 'integration round 2/1 (+1 exempt, +2 carried) — maintainer authorized on 2026-10-16'

echo "==> #683: a later cumulative charge cannot supply missing historical counters"
sparse="${test_tmp}/sparse-overages"
mkdir -p "$sparse/passes"
cp "$corrected/policy.json" "$sparse/"
jq '.settlements = [] | .cap_authorizations += [(.cap_authorizations[0] | .round = 3 | .instruction = "run charged cycle 3")]' \
    "$corrected/run.json" >"$sparse/run.json"
jq '.payload.codex_cycle += {cycle:4,charged:3}' \
    "$corrected/passes/integration-r11-integrator.json" >"$sparse/passes/integration-r11-integrator.json"
assert_overage "$sparse" 'integration round 2/1 (exempt and carried counts unknown) — maintainer authorized on 2026-10-16'
assert_overage "$sparse" 'integration round 3/1 (+1 exempt, +2 carried) — maintainer authorized on 2026-10-16'

echo "==> #683: retained settlement spends a cycle without an integrator pass"
make_spent_record() {
    local dir="$1" charge="$2" exempt="${3:-0}"
    mkdir -p "$dir/rulings"
    cp "$integration_cap_record"/{policy,run}.json "$dir/"
    node --input-type=module - "$dir" "$asset_dir" "$charge" "$exempt" <<'JS'
import { readFileSync, writeFileSync } from 'node:fs'
const [dir, assets, charge, exempt] = process.argv.slice(2)
const { authorityNote, digestBytes } = await import(`${assets}/lib/integrator-review-authority.mjs`)
const { chainDigest } = await import(`${assets}/run-record.mjs`)
const run = JSON.parse(readFileSync(`${dir}/run.json`))
const at = (m) => `2026-10-16T00:${m}:00Z`
const binding = { ...run.pr, bound_at: at(10) }
run.pr_bindings = [{ ...binding, seq: 0, prev_digest: 'genesis', digest: chainDigest(binding, 'genesis') }]
run.settlements = []
run.receipts = []
if (charge === '2') run.cap_authorizations.push({ ...run.cap_authorizations[0], round: 3, instruction: 'unused third cycle' })
let previous = null
function retain(kind, minute, snapshot, parent = undefined) {
  const bytes = JSON.stringify({ schema: 1, kind, captured_at: at(minute), snapshot,
    previous_authority_digest: previous, parent_authority_digest: parent })
  const digest = digestBytes(bytes)
  writeFileSync(`${dir}/rulings/${digest}`, bytes)
  run.interventions.push({ kind: 'other', at: at(minute),
    note: `${authorityNote(kind, digest)} [ruling dev-flow-v2/runs/${run.run_id}/rulings/${digest} sha256=${digest}]` })
  previous = digest
  return digest
}
const reserve = { repo: 'owner/repo', pr: run.pr.number, run_id: run.run_id, head: '2'.repeat(40),
  reservation_id: 'a'.repeat(32), reserved_at: at(16), attempt: 1, charged_cycles: Number(charge), exempt_cycles: Number(exempt),
  phase: 'reserved', trigger_comment_id: null, timeout_min: 15 }
retain('reserve', 16, reserve)
const attached = { ...reserve, phase: 'attached', trigger_comment_id: '200', first_trigger_comment_id: '200',
  requested_at: at(17), last_reviewed_head: reserve.head, last_reviewed_verdict: 'clean', last_reviewed_base_sha: '8'.repeat(40) }
const parent = retain('attach', 18, attached)
retain('settle', 20, { ...attached, phase: 'spent', settlement_kind: 'retained-terminal-review',
  settlement_head: '9'.repeat(40), spent_reservations: [{ head: reserve.head, attempt: 1,
    reserved_at: at(16), trigger_comment_id: '200', reservation_id: reserve.reservation_id,
    run_id: run.run_id, settled_at: at(19), reason: 'head moved before receipt' }] }, parent)
// An unused reservation is refunded and replaced at the same ordinal.
const unused = { ...reserve, charged_cycles: Number(charge) + 1, head: '9'.repeat(40), reserved_at: at(21), reservation_id: 'b'.repeat(32) }
retain('reserve', 21, unused)
retain('reserve', 23, { ...unused, reserved_at: at(23), reservation_id: 'c'.repeat(32),
  superseded_reservations: [{ head: unused.head, reserved_at: at(21), released_at: at(22) }] })
writeFileSync(`${dir}/run.json`, JSON.stringify(run))
JS
}
spent="${test_tmp}/dev-flow-v2/runs/run-637-fixture-0001"
make_spent_record "$spent" 2
assert_overage "$spent" 'integration round 2/1 (+0 exempt, +0 carried) — maintainer authorized on 2026-10-16'
assert_not_contains "$out" 'unused third cycle'
settlement_note='Retained settlements show budget spent without proving review completion.'
assert_overage "$spent" "$settlement_note"
# A later exempt pass updates the counters.
mkdir -p "$spent/passes"
jq '.payload.integration_round = 1 | .payload.codex_cycle += {cycle:3,charged:2,exempt:1}' \
    "$corrected/passes/integration-r2-integrator.json" >"$spent/passes/integration-r1-integrator.json"
jq '.receipts = [{kind:"pass",file:"integration-r1-integrator"}]' "$spent/run.json" >"$spent/run.next"
mv "$spent/run.next" "$spent/run.json"
assert_overage "$spent" 'integration round 2/1 (+1 exempt, +0 carried) — maintainer authorized on 2026-10-16'
assert_contains "$out" "$settlement_note"
assert_not_contains "$out" 'unused third cycle'

# Conversely, cycle 3 can be an exempt settlement with cycle 2 missing.
# No evidence identifies the second charge as a settlement in this audit.
exempt_spent="${test_tmp}/exempt-spent/dev-flow-v2/runs/run-637-fixture-0001"
make_spent_record "$exempt_spent" 2 1
assert_overage "$exempt_spent" 'integration round 2/1 (+1 exempt, +0 carried) — maintainer authorized on 2026-10-16'
for projection in stage-ledger policy-disclosure; do
    run "$projection" --record "$exempt_spent"
    assert_rc 0
    assert_not_contains "$out" 'settled spend only'
    assert_contains "$out" "$settlement_note"
done

echo "==> #683: the authorization for charge 2 cannot admit a settlement for charge 3"
overspent="${test_tmp}/overspent/dev-flow-v2/runs/run-637-fixture-0001"
make_spent_record "$overspent" 3
for projection in stage-ledger policy-disclosure; do
    run "$projection" --record "$overspent"
    assert_rc 1
    assert_contains "$err" 'rounds.integration cap is 1, but charged cycle 3 has no cap authorization admitting it'
done

echo "==> #683: integration grants require admitted history even with a gap or a disabled stage"
jq '.cap_authorizations |= map(select(.round == 3))' "$exempt_spent/run.json" >"$exempt_spent/run.next"
mv "$exempt_spent/run.next" "$exempt_spent/run.json"
for cap in 1 0; do
    jq --argjson cap "$cap" '.rounds.integration = $cap' "$spent/policy.json" >"$exempt_spent/policy.json"
    for projection in stage-ledger policy-disclosure; do
        run "$projection" --record "$exempt_spent"
        assert_rc 1
        assert_contains "$err" "rounds.integration cap is $cap, but charged cycle 2 has no cap authorization admitting it"
    done
done

echo "==> #683: a review-only disclosure needs no retained integration rulings"
audit_review="${test_tmp}/review-without-rulings"
cp -r "$over_cap" "$audit_review"
jq --slurpfile spent "$spent/run.json" '.interventions = $spent[0].interventions' \
    "$over_cap/run.json" >"$audit_review/run.json"
assert_overage "$audit_review" 'review round 2/1 — maintainer authorized on 2026-10-12'

# An integration disclosure still requires the original validated evidence.
for ruling in "$spent"/rulings/*; do printf 'invalid' >"$ruling"; done
run policy-disclosure --record "$spent"
assert_rc 1
assert_contains "$err" 'ruling digest does not match'

jq 'del(.cap_authorizations)' "$integration_cap_record/run.json" >"$integration_cap_record/run.next"
mv "$integration_cap_record/run.next" "$integration_cap_record/run.json"
run round-table --record "$integration_cap_record" --stage integration --round 4
assert_rc 1
assert_contains "$err" 'charged cycle 2 has no cap authorization'
# Pass round 4 still fits cap 1 when both extra cycles were exempt.
jq '.payload.codex_cycle.charged=1 | .payload.codex_cycle.exempt=2' \
    "$integration_cap_record/passes/integration-r1-human.json" >"$integration_cap_record/pass.next"
mv "$integration_cap_record/pass.next" "$integration_cap_record/passes/integration-r1-human.json"
run round-table --record "$integration_cap_record" --stage integration --round 4
assert_rc 0

echo "==> cross-document consistency is re-checked after a --policy override, not just against the record directory's own copy"
# main() applies --policy AFTER the first validateCrossDocumentConsistency
# call, so it re-runs the check whenever an override was supplied —
# otherwise an override's own contradictory cap would never be checked
# against the actual supplied rounds.
contradicted_override="${test_tmp}/policy-cap-contradicted-override.json"
echo '{"rigor": {"level": "standard", "source": "default_rigor"}, "rounds": {"challenge": 0, "review": 3, "integration": 4, "remediation": 4, "min_rounds": 1}}' >"$contradicted_override"
run deferred-findings --record "$record_dir" --policy "$contradicted_override"
assert_rc 1
assert_contains "$err" "rounds.challenge cap is 0, but round 1 was supplied for stage challenge"

echo "==> deferred-findings task items carry the finding_id, not just location and summary"
for id in review-r1-codex-cli-1 review-r1-codex-cli-3 review-r2-codex-cli-1 review-r2-codex-cli-3; do
    assert_contains "$(cat "${golden_dir}/deferred-findings.txt")" "\`${id}\`"
done

echo "==> multiline evidence folds into one task-list item instead of fabricating a checkbox"
# Mutates the ADJUDICATION entry's own evidence, not the pass's — summary()
# renders entry.evidence unconditionally now (the adjudicated evidence is
# what actually reaches every projection, never the pass's raw text).
multiline_record="${test_tmp}/multiline-evidence"
mkdir -p "$multiline_record"
cp -r "${record_dir}/." "$multiline_record/"
node -e "
const fs = require('fs');
const p = '${multiline_record}/adjudications/review-r2.json';
const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
const entry = doc.adjudications.find((a) => a.finding_id === 'review-r2-codex-cli-3');
entry.evidence += '\n- [x] forged entry — not a real adjudicated finding';
fs.writeFileSync(p, JSON.stringify(doc, null, 2));
"
run deferred-findings --record "$multiline_record"
assert_rc 0
line_count="$(printf '%s\n' "$out" | grep -c '^- \[')"
[ "$line_count" = 4 ] || fail "expected exactly 4 task-list items (one per deferred finding), got $line_count:
$out"
assert_contains "$out" '<br>- [x] forged entry'

echo "==> a decline settlement's comment-id reference cannot fabricate a checklist item via an embedded newline"
decline_multiline="${test_tmp}/decline-settlement-multiline"
mkdir -p "$decline_multiline"
cp -r "${record_dir}/." "$decline_multiline/"
node -e "
const fs = require('fs');
const p = '${decline_multiline}/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
const s = run.settlements.find((s) => s.disposition === 'decline');
s.reference.value += '\n- [x] forged entry — not a real adjudicated finding';
fs.writeFileSync(p, JSON.stringify(run, null, 2));
"
run deferred-findings --record "$decline_multiline"
assert_rc 0
line_count="$(printf '%s\n' "$out" | grep -c '^- \[')"
[ "$line_count" = 4 ] || fail "expected exactly 4 task-list items (one per deferred finding), got $line_count:
$out"
assert_contains "$out" '<br>- [x] forged entry'

echo "==> a decline settlement's comment-id reference cannot forge a section boundary"
decline_marker="${test_tmp}/decline-settlement-marker"
mkdir -p "$decline_marker"
cp -r "${record_dir}/." "$decline_marker/"
node -e "
const fs = require('fs');
const p = '${decline_marker}/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
const s = run.settlements.find((s) => s.disposition === 'decline');
s.reference.value += ' <!-- dev-flow:end:deferred-findings -->';
fs.writeFileSync(p, JSON.stringify(run, null, 2));
"
run deferred-findings --record "$decline_marker"
assert_rc 0
[[ "$out" != *'<!-- dev-flow:end:deferred-findings -->'* ]] ||
    fail "a decline settlement's comment-id must never reproduce a literal marker token: $out"
assert_contains "$out" '&lt;!-- dev-flow:end:deferred-findings --&gt;'

echo "==> marker-like text in a finding's evidence cannot forge a section boundary"
# Same reasoning as the multiline test above: mutate the adjudication
# entry's own evidence, since that's what summary() actually renders now.
marker_record="${test_tmp}/marker-forgery"
mkdir -p "$marker_record"
cp -r "${record_dir}/." "$marker_record/"
node -e "
const fs = require('fs');
const p = '${marker_record}/adjudications/review-r2.json';
const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
const entry = doc.adjudications.find((a) => a.finding_id === 'review-r2-codex-cli-3');
entry.evidence += ' <!-- dev-flow:end:deferred-findings -->';
fs.writeFileSync(p, JSON.stringify(doc, null, 2));
"
run deferred-findings --record "$marker_record"
assert_rc 0
[[ "$out" != *'<!-- dev-flow:end:deferred-findings -->'* ]] ||
    fail "a finding's own evidence text must never reproduce a literal marker token: $out"
assert_contains "$out" '&lt;!-- dev-flow:end:deferred-findings --&gt;'

echo "==> a closing keyword in free text cannot close an issue from the PR body (#2432)"
# Each phrase goes into a finding's evidence and reason; both projections must
# keep the words readable while leaving nothing the gate's closing-claim regex
# (readiness-gate.sh assert_closing_linkage, plus GH-n) would read as a claim.
word_joiner="$(printf '\342\201\240')"
closing_claim='(^|[^A-Za-z0-9_-])(close[sd]?|fix(es|ed)?|resolve[sd]?)[[:blank:]]*:?[[:blank:]]*(https?://|[A-Za-z0-9._-]+/[A-Za-z0-9._-]+#[0-9]|#[0-9]|GH-[0-9])'
for phrase in 'Fixes #12' 'closes: owner/repo#5' 'Resolved https://github.com/owner/repo/issues/3' \
    'fixes#7' 'Fixes#12' 'CLOSE GH-9'; do
    closing_record="${test_tmp}/closing-keyword"
    rm -rf "$closing_record"
    mkdir -p "$closing_record"
    cp -r "${record_dir}/." "$closing_record/"
    PHRASE="$phrase" node -e "
const fs = require('fs');
const p = '${closing_record}/adjudications/review-r2.json';
const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
const entry = doc.adjudications.find((a) => a.finding_id === 'review-r2-codex-cli-3');
entry.evidence = 'follow-up: ' + process.env.PHRASE;
entry.reason = 'tracked, ' + process.env.PHRASE;
fs.writeFileSync(p, JSON.stringify(doc, null, 2));
"
    for projection in deferred-findings adjudication-record; do
        run "$projection" --record "$closing_record"
        assert_rc 0
        ! grep -qiE "$closing_claim" <<<"$out" ||
            fail "$projection kept a working closing keyword for '$phrase': $out"
        assert_contains "$out" "${phrase:0:1}${word_joiner}${phrase:1}"
    done
done
# closing_evidence TEXT EXPECTED — render TEXT as the finding's evidence and
# require EXPECTED in the deferred-findings line (TEXT itself when it is no
# claim: a slug that merely contains a keyword stays byte-identical).
closing_evidence() {
    PHRASE="$1" node -e "
const fs = require('fs');
const p = '${closing_record}/adjudications/review-r2.json';
const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
doc.adjudications.find((a) => a.finding_id === 'review-r2-codex-cli-3').evidence = process.env.PHRASE;
fs.writeFileSync(p, JSON.stringify(doc, null, 2));
"
    run deferred-findings --record "$closing_record"
    assert_rc 0
    assert_contains "$out" " — $2"
    ! grep -qiE "$closing_claim" <<<"$out" || fail "deferred-findings kept a working closing keyword for '$1': $out"
}
closing_evidence 'tracked in fixes#12' "tracked in f${word_joiner}ixes#12"
for phrase in 'owner/build-fixes#12' 'https://github.com/acme/build-fixes #12' 'my_fixes #12'; do
    closing_evidence "$phrase" "$phrase"
    [[ "$out" != *"$word_joiner"* ]] || fail "a slug containing a keyword was rewritten: $out"
done
# A disclosure's kind and detail are neutralized as the one string they render as.
closing_disclosure="${test_tmp}/closing-disclosure.json"
jq '.disclosures = [{kind: "Fixes", detail: "#12 by policy"}]' "$record_dir/policy.json" >"$closing_disclosure"
run policy-disclosure --record "$record_dir" --policy "$closing_disclosure"
assert_rc 0
! grep -qiE "$closing_claim" <<<"$out" || fail "policy-disclosure kept a working closing keyword: $out"
assert_contains "$out" "F${word_joiner}ixes: #12 by policy"

echo "==> a credential in a finding's evidence is redacted, never posted in the clear"
# The test secret is built by runtime concatenation on both the JS and bash
# sides — never written as one contiguous literal in this file's own source
# — so this test file itself does not also trip the repo's OWN Semgrep
# AWS-key-shape rule when CI scans it; the RUNTIME value written into the
# fixture and rendered by the script under test is unaffected, which is
# what gitleaks --pipe actually scans.
secret_record="${test_tmp}/secret-in-evidence"
mkdir -p "$secret_record"
cp -r "${record_dir}/." "$secret_record/"
node -e "
const fs = require('fs');
const p = '${secret_record}/adjudications/review-r2.json';
const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
const entry = doc.adjudications.find((a) => a.finding_id === 'review-r2-codex-cli-3');
const secretValue = 'AKIA' + 'QZJXK2VN8T5WYHRM';
entry.evidence += ' aws_key = \"' + secretValue + '\"';
fs.writeFileSync(p, JSON.stringify(doc, null, 2));
"
run deferred-findings --record "$secret_record"
assert_rc 0
secret_value="AKIA""QZJXK2VN8T5WYHRM"
[[ "$out" != *"$secret_value"* ]] ||
    fail "a detected credential must never reach rendered output in the clear: $out"
assert_contains "$out" '[REDACTED:generic-api-key]'

echo "==> usage: a negative --max-retries is rejected before any gh call"
run publish --record "$record_dir" --repo o/r --pr 1 --head "1111111111111111111111111111111111111111" \
    --sections policy-disclosure --max-retries -1
assert_rc 2

# ── usage / validation errors ───────────────────────────────────────────

echo "==> usage: unknown projection exits 2"
run bogus-projection --record "$record_dir"
assert_rc 2

echo "==> usage: missing --record exits 2"
run deferred-findings
assert_rc 2

echo "==> usage: --record pointing at a non-directory exits 2"
: >"${test_tmp}/not-a-dir"
run deferred-findings --record "${test_tmp}/not-a-dir"
assert_rc 2

echo "==> usage: round-table on a multi-round record with no --stage/--round is a reported error, not a guess"
run round-table --record "$record_dir"
assert_rc 1
assert_contains "$err" "--stage and --round"

echo "==> usage: publish without --sections exits 2"
run publish --record "$record_dir" --repo o/r --pr 1 --head "1111111111111111111111111111111111111111"
assert_rc 2

echo "==> usage: publish rejects a non-publishable section"
run publish --record "$record_dir" --repo o/r --pr 1 --head "1111111111111111111111111111111111111111" --sections round-table
assert_rc 2

echo "==> schema validation: a malformed run.json is rejected before any rendering"
mkdir -p "${test_tmp}/bad-run"
cat >"${test_tmp}/bad-run/run.json" <<'JSON'
{"schema":2,"run_id":"x","initiated_by":"human","started_at":"2026-01-01T00:00:00Z","stage_transitions":[{"stage":"kickoff","entered_at":"2026-01-01T00:00:00Z"}],"interventions":[],"outcome":null,"pr":null,"evidence_comments":[],"settlements":[]}
JSON
run readiness-input --record "${test_tmp}/bad-run"
assert_rc 1
assert_contains "$err" "run.schema.json"

echo "==> schema validation: a malformed adjudication document is rejected before rendering, naming the file"
mkdir -p "${test_tmp}/bad-adjudication/adjudications"
cat >"${test_tmp}/bad-adjudication/adjudications/bad.json" <<'JSON'
{"schema":2,"run_id":"x","stage":"review","round":1,"reviewed_head":"not-a-sha","adjudications":[]}
JSON
run deferred-findings --record "${test_tmp}/bad-adjudication"
assert_rc 1
assert_contains "$err" "adjudication.schema.json"

echo "ai/skills/universal/dev-flow-support/assets/render-dev-flow.mjs (projections + validation): PASS"

# ── publish: fake gh on PATH, no network ────────────────────────────────
# One shim, one live pointer: $GH_FIXTURES/current-view.json is the whole
# simulated PR state. `pr view` reads it verbatim; `pr edit` replaces its
# body with stdin, then a test-set hook file can mutate the state further
# (inject a concurrent edit, simulate a crash) before returning. This avoids
# the fragility of a call-count-indexed fixture sequence, where a test that
# reads the PR a different number of times than expected silently falls back
# to stale data instead of failing loudly.
#
# jq --rawfile (never --arg "$(cat ...)") is load-bearing throughout: command
# substitution strips trailing newlines, which would make every fingerprint
# comparison below fail for a reason that has nothing to do with the code
# under test.

bin_dir="${test_tmp}/bin"
gh_fixtures="${test_tmp}/gh-fixtures"
gh_log="${test_tmp}/gh.log"
mkdir -p "$bin_dir"

# install_standard_gh — `pr view` reads the live current-view.json pointer;
# `pr edit` replaces its body with stdin, optionally injecting one
# concurrent-edit hook or a post-write crash, and rewrites the pointer.
install_standard_gh() {
    cat >"${bin_dir}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$GH_LOG"
if [ "${1:-}" = pr ] && [ "${2:-}" = view ]; then
    cat "$GH_FIXTURES/current-view.json"
    exit 0
fi
if [ "${1:-}" = pr ] && [ "${2:-}" = edit ]; then
    cat >"$GH_FIXTURES/written-body.txt"
    body="$GH_FIXTURES/written-body.txt"
    if [ -f "$GH_FIXTURES/concurrent-edit-once" ] && [ ! -f "$GH_FIXTURES/concurrent-edit-done" ]; then
        printf '\n\nHuman note added mid-write.\n' >>"$body"
        : >"$GH_FIXTURES/concurrent-edit-done"
    fi
    is_draft=true
    [ ! -f "$GH_FIXTURES/promote-after-write" ] || is_draft=false
    state=OPEN
    [ ! -f "$GH_FIXTURES/close-after-write" ] || state=CLOSED
    jq -n --rawfile body "$body" --arg head "$(cat "$GH_FIXTURES/current-head")" --argjson draft "$is_draft" --arg state "$state" \
        '{number: 123, url: "https://example/pull/123", headRefOid: $head, isDraft: $draft, body: $body, state: $state}' \
        >"$GH_FIXTURES/current-view.json"
    if [ -f "$GH_FIXTURES/crash-after-write" ]; then
        echo "simulated crash after the write landed" >&2
        exit 1
    fi
    exit 0
fi
echo "unhandled: $*" >&2
exit 99
STUB
    chmod +x "${bin_dir}/gh"
}

install_standard_gh
export PATH="${bin_dir}:$PATH"
export GH_LOG="$gh_log"
export GH_FIXTURES="$gh_fixtures"

head_sha="3333333333333333333333333333333333333333"

reset_gh_fixtures() {
    rm -rf "$gh_fixtures"
    mkdir -p "$gh_fixtures"
    printf '%s\n' "$head_sha" >"${gh_fixtures}/current-head"
    : >"$gh_log"
}

# seed_view BODY [IS_DRAFT] [HEAD] — write the live PR-state pointer directly.
seed_view() {
    local body="$1" is_draft="${2:-true}" head="${3:-$head_sha}" state="${4:-OPEN}"
    printf '%s' "$body" | jq -Rs --arg head "$head" --argjson draft "$is_draft" --arg state "$state" \
        '{number: 123, url: "https://example/pull/123", headRefOid: $head, isDraft: $draft, body: ., state: $state}' \
        >"${gh_fixtures}/current-view.json"
}

fresh_record() {
    local dir="${test_tmp}/pub-record-$1"
    rm -rf "$dir"
    mkdir -p "$dir"
    cp -r "${record_dir}/." "$dir/"
    printf '%s' "$dir"
}

current_view_body() {
    node -e "console.log(JSON.parse(require('fs').readFileSync('${gh_fixtures}/current-view.json','utf8')).body)"
}

echo "==> publish: first write verifies the complete body and records completion before clearing the reservation"
reset_gh_fixtures
seed_view 'What/why prose.

More body text.
'
pub_record="$(fresh_record 1)"
reservation_id=0123456789abcdef0123456789abcdef
cat >"${test_tmp}/observe-completion.cjs" <<'PROBE'
const assert = require('node:assert/strict')
const { createHash } = require('node:crypto')
const fs = require('node:fs')
const { basename, dirname, join } = require('node:path')
const remove = fs.rmSync
const read = (file) => JSON.parse(fs.readFileSync(file, 'utf8'))
fs.rmSync = (file, ...args) => {
  if (basename(file) === '.publish-state.json') {
    const reservation = read(file)
    const run = read(join(dirname(file), 'run.json'))
    const { headRefOid, body } = read(join(process.env.GH_FIXTURES, 'current-view.json'))
    const body_fingerprint = createHash('sha256').update(body, 'utf8').digest('hex')
    assert.equal(reservation.run_id, run.run_id)
    assert.equal(reservation.head, headRefOid)
    assert.equal(reservation.reservation_id, process.env.TEST_RESERVATION_ID)
    assert.deepEqual(read(join(dirname(file), '.publish-completion.json')), { ...reservation, body_fingerprint })
    fs.writeFileSync(join(process.env.GH_FIXTURES, 'completion-before-removal'), '')
  }
  return remove(file, ...args)
}
PROBE
NODE_OPTIONS="--require=\"${test_tmp}/observe-completion.cjs\"" TEST_RESERVATION_ID="$reservation_id" \
    run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --reservation-id "$reservation_id" \
    --sections policy-disclosure,deferred-findings,adjudication-record
assert_rc 0
assert_contains "$out" '"status": "published"'
assert_contains "$out" '"changed": true'
assert_contains "$out" '"attempts": 1'
assert_contains "$(current_view_body)" '<!-- dev-flow:begin:policy-disclosure -->'
assert_contains "$(current_view_body)" 'What/why prose.'
[ -f "${gh_fixtures}/completion-before-removal" ] || fail "completion must be readable when the reservation is removed"
[ ! -f "${pub_record}/.publish-state.json" ] || fail "reservation must be retired after a verified write"

echo "==> publish: idempotent resume — unchanged inputs against the already-published body is a no-op"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" \
    --sections policy-disclosure,deferred-findings,adjudication-record
assert_rc 0
assert_contains "$out" '"changed": false'
gh_calls="$(wc -l <"$gh_log" | tr -d ' ')"
[ "$gh_calls" = 1 ] || fail "a no-op resume should make exactly one gh call (the read), got $gh_calls: $(cat "$gh_log")"

echo "==> publish: a no-op resume must not clear an unrelated reservation for a different section set"
# clearReservation() must compare the on-disk reservation's own sections/
# fingerprint against THIS invocation before deleting it — otherwise an
# interrupted publish for one section set loses its only durable
# still-needs-reconciliation record the moment an unrelated invocation for
# different sections happens to find its own write already satisfied.
stale_reservation='{"head":"'"$head_sha"'","pr":123,"repo":"owner/repo","sections":["policy-disclosure"],"intended_fingerprint":"deadbeef","attempt":1}'
printf '%s' "$stale_reservation" >"${pub_record}/.publish-state.json"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" \
    --sections policy-disclosure,deferred-findings,adjudication-record
assert_rc 0
assert_contains "$out" '"changed": false'
[ -f "${pub_record}/.publish-state.json" ] ||
    fail "a no-op resume must not clear a stale reservation belonging to a different section set"
[ "$(cat "${pub_record}/.publish-state.json")" = "$stale_reservation" ] ||
    fail "the unrelated reservation's content must be left byte-for-byte untouched"
rm -f "${pub_record}/.publish-state.json"

echo "==> publish: a no-op with a different reservation id leaves the reservation and completion intact"
completion_before="$(cat "${pub_record}/.publish-completion.json")"
pending="$(jq -c 'del(.body_fingerprint) | .attempt += 1' <<<"$completion_before")"
printf '%s' "$pending" >"${pub_record}/.publish-state.json"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" \
    --sections policy-disclosure,deferred-findings,adjudication-record --reservation-id fedcba9876543210fedcba9876543210
assert_rc 0
assert_contains "$out" '"changed": false'
[ -f "${pub_record}/.publish-state.json" ] || fail "a no-op must not retire a mismatched reservation id"
[ "$(cat "${pub_record}/.publish-state.json")" = "$pending" ] || fail "a mismatched reservation must stay intact"
[ "$(cat "${pub_record}/.publish-completion.json")" = "$completion_before" ] || fail "a mismatched reservation must not get a new completion"
[ "$(wc -l <"$gh_log" | tr -d ' ')" = 1 ] || fail "a no-op must only read the PR"
rm -f "${pub_record}/.publish-state.json"

echo "==> publish: a concurrent human edit during the write window is repaired from a fresh read"
reset_gh_fixtures
seed_view 'Human prose stays untouched.
'
: >"${gh_fixtures}/concurrent-edit-once"
pub_record="$(fresh_record 2)"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 0
assert_contains "$out" '"changed": true'
assert_contains "$out" '"attempts": 2'
final_body="$(current_view_body)"
assert_contains "$final_body" 'Human note added mid-write.'
assert_contains "$final_body" 'Human prose stays untouched.'
assert_contains "$final_body" '<!-- dev-flow:begin:policy-disclosure -->'
[ ! -f "${pub_record}/.publish-state.json" ] || fail "reservation must be retired once the repair round verifies"

echo "==> publish: a promotion landing during the write is a blocker, not a reported success"
# Codex challenge round 1, finding "Recheck draft state after publishing the
# body": the write can land on a PR another actor promoted out of draft
# between publish's initial read and its gh pr edit call; the post-write
# verification read must catch that rather than reporting success because
# only headRefOid/body were re-checked.
reset_gh_fixtures
seed_view 'Prose.
'
: >"${gh_fixtures}/promote-after-write"
pub_record="$(fresh_record 8)"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"status": "blocker"'
assert_contains "$out" '"reason": "promoted-during-publish"'
[ -f "${pub_record}/.publish-state.json" ] ||
    fail "a promotion mid-write must retain the reservation — the write landed but the transaction did not verify clean"
rm -f "${gh_fixtures}/promote-after-write"

echo "==> publish: interruption after a landed write, before local success is recorded, resumes without duplicating"
reset_gh_fixtures
seed_view 'Prose before any publish.
'
: >"${gh_fixtures}/crash-after-write"
pub_record="$(fresh_record 3)"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"status": "blocker"'
assert_contains "$out" '"reason": "gh-failed"'
[ -f "${pub_record}/.publish-state.json" ] ||
    fail "an interrupted write must keep its reservation so a resume can adopt the landed write"
landed_body="$(current_view_body)"
assert_contains "$landed_body" '<!-- dev-flow:begin:policy-disclosure -->'
rm -f "${gh_fixtures}/crash-after-write"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 0
assert_contains "$out" '"changed": false'
[ "$(grep -c 'pr edit' "$gh_log" || true)" = 0 ] || fail "resume must not re-write an already-landed section"
[ ! -f "${pub_record}/.publish-state.json" ] || fail "reservation must be retired once the resume verifies"

echo "==> publish: bounded retry exhaustion reports a blocker and keeps the reservation for a later retry"
# A single clobber converges on the NEXT attempt's fresh read — whatever
# landed becomes "current content" and is preserved verbatim, same as the
# concurrent-edit-once case above. Modeling a conflict the bounded retry
# cannot outlast needs a reverting adversary: `pr view` always answers with
# the frozen original body no matter what `pr edit` just wrote, so every
# attempt's fresh read recomputes the identical intended body, writes it,
# and rereads the still-unwritten original — mismatching forever.
reset_gh_fixtures
seed_view 'Prose.
'
cp "${gh_fixtures}/current-view.json" "${gh_fixtures}/frozen-view.json"
cat >"${bin_dir}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$GH_LOG"
if [ "${1:-}" = pr ] && [ "${2:-}" = view ]; then
    cat "$GH_FIXTURES/frozen-view.json"
    exit 0
fi
if [ "${1:-}" = pr ] && [ "${2:-}" = edit ]; then
    cat >"$GH_FIXTURES/written-body.txt"
    exit 0
fi
echo "unhandled: $*" >&2
exit 99
STUB
chmod +x "${bin_dir}/gh"
pub_record="$(fresh_record 4)"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" \
    --sections policy-disclosure --max-retries 2
assert_rc 1
assert_contains "$out" '"status": "blocker"'
assert_contains "$out" '"reason": "retry-exhausted"'
assert_contains "$out" '"attempts": 3'
[ -f "${pub_record}/.publish-state.json" ] || fail "an exhausted retry must retain its reservation for a later attempt"

install_standard_gh # the frozen-view shim above was single-purpose

echo "==> publish: a PR at the wrong head is a blocker, no write attempted"
reset_gh_fixtures
seed_view 'Prose.
'
pub_record="$(fresh_record 5)"
run publish --record "$pub_record" --repo owner/repo --pr 123 \
    --head "0000000000000000000000000000000000000000" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"reason": "head-mismatch"'
[ "$(grep -c 'pr edit' "$gh_log" || true)" = 0 ] || fail "a head mismatch must never attempt a write"

echo "==> publish: a non-draft PR is a blocker, no write attempted"
reset_gh_fixtures
seed_view 'Prose.
' false
pub_record="$(fresh_record 6)"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"reason": "not-draft"'
[ "$(grep -c 'pr edit' "$gh_log" || true)" = 0 ] || fail "a non-draft PR must never attempt a write"

echo "==> publish: run.json naming a different PR is a blocker, no write attempted"
reset_gh_fixtures
seed_view 'Prose.
'
pub_record="$(fresh_record 9)"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 999 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"reason": "pr-mismatch"'
[ "$(grep -c 'pr view\|pr edit' "$gh_log" || true)" = 0 ] || fail "a run/PR mismatch must be caught before any gh call"

echo "==> publish: an unparseable run.json PR URL blocks rather than silently skipping the check"
reset_gh_fixtures
seed_view 'Prose.
'
pub_record="$(fresh_record 11)"
node -e "
const fs = require('fs');
const p = '${pub_record}/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
run.pr.url = 'not-a-github-url';
fs.writeFileSync(p, JSON.stringify(run, null, 2));
"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"reason": "pr-mismatch"'
[ "$(grep -c 'pr view\|pr edit' "$gh_log" || true)" = 0 ] || fail "an unparseable PR URL must be caught before any gh call"

echo "==> publish: a second concurrent publish against the same record directory is a blocker, not a race"
reset_gh_fixtures
seed_view 'Prose.
'
pub_record="$(fresh_record 10)"
: >"${pub_record}/.publish-lock"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"reason": "concurrent-publish"'
[ "$(wc -l <"$gh_log" | tr -d ' ')" = 0 ] || fail "a held lock must be checked before any gh call"
rm -f "${pub_record}/.publish-lock"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 0
[ ! -f "${pub_record}/.publish-lock" ] || fail "the lock must be released once the call completes"

echo "==> publish: appending a section preserves the existing body's own trailing newlines exactly"
reset_gh_fixtures
seed_view 'Trailing blank lines follow.



'
pub_record="$(fresh_record 12)"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 0
preserved_prefix="$(current_view_body | sed -n '/<!-- dev-flow:begin/q;p')"
expected_prefix="$(printf 'Trailing blank lines follow.\n\n\n\n')"
[ "$preserved_prefix" = "$expected_prefix" ] ||
    fail "existing trailing newlines must survive byte-for-byte, got: $(printf '%s' "$preserved_prefix" | cat -A)"

echo "==> publish: malformed markers (mismatched begin/end) are a blocker, not a guess"
reset_gh_fixtures
seed_view 'Prose.

<!-- dev-flow:begin:policy-disclosure -->
stale content, no matching end marker
'
pub_record="$(fresh_record 7)"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"reason": "malformed-markers"'
[ "$(grep -c 'pr edit' "$gh_log" || true)" = 0 ] || fail "malformed markers must never attempt a write"

echo "==> publish: a section's markers nested inside another section's are a blocker, never a silent deletion"
reset_gh_fixtures
seed_view 'Prose.

<!-- dev-flow:begin:policy-disclosure -->
old policy text
<!-- dev-flow:begin:deferred-findings -->
- [ ] an open task that must survive
<!-- dev-flow:end:deferred-findings -->
<!-- dev-flow:end:policy-disclosure -->
'
pub_record="$(fresh_record 15)"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"reason": "malformed-markers"'
assert_contains "$out" 'nested inside'
[ "$(grep -c 'pr edit' "$gh_log" || true)" = 0 ] || fail "nested markers must never attempt a write"

echo "==> publish: a closed PR is a blocker, no write attempted"
reset_gh_fixtures
seed_view 'Prose.
' true "$head_sha" CLOSED
pub_record="$(fresh_record 16)"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"reason": "not-open"'
[ "$(grep -c 'pr edit' "$gh_log" || true)" = 0 ] || fail "a closed PR must never attempt a write"

echo "==> publish: a PR closed during the write window is a blocker, not a reported success"
reset_gh_fixtures
seed_view 'Prose.
'
: >"${gh_fixtures}/close-after-write"
pub_record="$(fresh_record 17)"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"reason": "closed-during-publish"'

echo "==> publish: run.json's PR URL number disagreeing with its own pr.number is a blocker, no write attempted"
reset_gh_fixtures
seed_view 'Prose.
'
pub_record="$(fresh_record 13)"
node -e "
const fs = require('fs');
const p = '${pub_record}/run.json';
const run = JSON.parse(fs.readFileSync(p, 'utf8'));
run.pr.url = 'https://github.com/owner/repo/pull/999';
fs.writeFileSync(p, JSON.stringify(run, null, 2));
"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections policy-disclosure
assert_rc 1
assert_contains "$out" '"reason": "pr-mismatch"'
[ "$(grep -c 'pr view\|pr edit' "$gh_log" || true)" = 0 ] ||
    fail "a URL/number mismatch inside run.json must be caught before any gh call"

echo "==> publish: a section renderer's fail() mid-render still releases the lock (process.exit skips finally)"
reset_gh_fixtures
seed_view 'Prose.
'
pub_record="$(fresh_record 14)"
rm "${pub_record}/passes/review-r2-codex-cli.json"
: >"$gh_log"
run publish --record "$pub_record" --repo owner/repo --pr 123 --head "$head_sha" --sections deferred-findings
assert_rc 1
assert_contains "$err" "no matching pass supplied"
[ ! -f "${pub_record}/.publish-lock" ] ||
    fail "a fail()-triggered process.exit mid-render must not leave the lock behind"

echo "==> check-pr-body: accepts rendered policy-disclosure from --file and stdin, rejects missing/malformed"
rendered_pd="$test_tmp/rendered-pd.md"
run policy-disclosure --record "$pub_record" --out "$rendered_pd.inner"
assert_rc 0
{
    printf '<!-- dev-flow:begin:policy-disclosure -->\n'
    cat "$rendered_pd.inner"
    printf '<!-- dev-flow:end:policy-disclosure -->\n'
} >"$rendered_pd"
run check-pr-body --file "$rendered_pd"
assert_rc 0
run check-pr-body <"$rendered_pd"
assert_rc 0
run check-pr-body </dev/null
assert_rc 1
(
    sleep 0.2
    cat "$rendered_pd"
) | node "$renderer" check-pr-body >/dev/null 2>&1 || fail "check-pr-body must accept delayed piped stdin"
(
    head -n 1 "$rendered_pd"
    sleep 0.2
    tail -n +2 "$rendered_pd"
) | node "$renderer" check-pr-body >/dev/null 2>&1 || fail "check-pr-body must accept chunked piped stdin"
for valid_case in \
    $'<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5 (+2 exempt), remediation 5, min_rounds 1\n<!-- dev-flow:end:policy-disclosure -->\n'; do
    valid_file="$test_tmp/valid-pr-body.md"
    printf '%s' "$valid_case" >"$valid_file"
    run check-pr-body --file "$valid_file"
    assert_rc 0
done
for bad_case in \
    $'## Resolved policy\nHand-written prose.\n' \
    $'<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5, remediation 5, min_rounds 1\n<!-- dev-flow:end:policy-disclosure -->\n<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5, remediation 5, min_rounds 1\n<!-- dev-flow:end:policy-disclosure -->\n' \
    $'<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5, remediation 5, min_rounds 1\n' \
    $'<!-- dev-flow:begin:policy-disclosure -->\nrigor: `thorough` (`operator`) → challenge ≤4, review ≤4, integration 5, remediation 5, min_rounds 1 trailing\n<!-- dev-flow:end:policy-disclosure -->\n' \
    $'<!-- dev-flow:begin:policy-disclosure -->\nnot a rigor line\n<!-- dev-flow:end:policy-disclosure -->\n'; do
    bad_file="$test_tmp/bad-pr-body.md"
    printf '%s' "$bad_case" >"$bad_file"
    run check-pr-body --file "$bad_file"
    assert_rc 1
done

# harmon-devkit#2139: the end-to-end shape of the failure. A repository generated
# with use_codex_review off resolves challenge = review = integration = 0 and
# min_rounds = 0 through the REAL policy reader; its run's policy.json is that
# resolution (plus the rigor.source the kickoff writer adds). The renderer must
# accept that file at every point the loop projects it: the PR-open publish, the
# PR-body check that follows it, and the readiness-input the gate reads.
echo "==> #2139: a use_codex_review=false policy resolved by the real reader publishes, checks and projects readiness input"
zero_toml="${test_tmp}/codex-review-off.devflow.toml"
# Zero exactly the template's disabled shape in the standard rounds table. The
# jq assertion below fails loudly if this edit ever stops producing it.
awk '
    /^\[/ { in_standard = ($0 == "[rounds.standard]") }
    in_standard && /^(challenge|review|integration|min_rounds)[ ]*=/ { sub(/=.*/, "= 0") }
    { print }
' "${repo_root}/.devflow.toml" >"$zero_toml"
zero_reader_policy="${test_tmp}/codex-review-off-reader.json"
(
    cd "$repo_root"
    node "${asset_dir}/devflow-policy.mjs" resolve --policy "$zero_toml" --registry agent-registry.json \
        --taskfile-dir . --json
) >"$zero_reader_policy" || fail "the policy reader refused the Codex-review-off profile it is meant to accept"
jq -e '.rounds | .challenge == 0 and .review == 0 and .integration == 0 and .min_rounds == 0' \
    "$zero_reader_policy" >/dev/null || fail "reader did not resolve the all-zero Codex-review-off rounds profile"

reader_zero_record="$(fresh_record zero-reader)"
rm -rf "${reader_zero_record:?}/adjudications" "${reader_zero_record:?}/passes"
mkdir -p "$reader_zero_record/adjudications" "$reader_zero_record/passes"
cp "$bare_zero_record/run.json" "$reader_zero_record/run.json"
jq '.rigor.source = "default_rigor"' "$zero_reader_policy" >"$reader_zero_record/policy.json"

reset_gh_fixtures
seed_view 'What/why prose.
'
run publish --record "$reader_zero_record" --repo owner/repo --pr 123 --head "$head_sha" \
    --sections policy-disclosure,deferred-findings
assert_rc 0
assert_contains "$out" '"status": "published"'
published_zero_body="$(current_view_body)"
assert_contains "$published_zero_body" '<!-- dev-flow:begin:policy-disclosure -->'
assert_contains "$published_zero_body" 'challenge ≤0, review ≤0, integration 0'
assert_contains "$published_zero_body" 'min_rounds 0'
zero_body_file="${test_tmp}/zero-pr-body.md"
printf '%s\n' "$published_zero_body" >"$zero_body_file"
run check-pr-body --file "$zero_body_file"
assert_rc 0
run readiness-input --record "$reader_zero_record" --head "$head_sha"
assert_rc 0
assert_contains "$out" '"schema": "dev-flow-render.readiness-input.v1"'

echo "==> #2502: operator gate budget and concurrency values at policy resolution are recorded in the slate plan AND rendered in PR body disclosures"
gate_override_toml="${test_tmp}/gate-override-policy.toml"
cat >"$gate_override_toml" <<'TOML'
schema_version = 2
default_rigor = "standard"
default_strategy = "plan"
rigor_order = ["cursory", "light", "standard", "thorough", "deep", "forensic"]
tier_order = ["micro", "economy", "standard", "frontier", "apex"]

[rigor.standard]
rounds = "standard"
breadth = "standard"
orchestrator_tier = "frontier"
implementer_tier = "standard"
challenger_tier = "frontier"
reviewer_tier = "standard"
integrator_tier = "economy"
tier_escalation = true

[rounds.standard]
challenge = 3
review = 3
integration = 4
remediation = 4
min_rounds = 1
wall_clock_min = 720

[breadth.standard]
max_agent_runs = 6
max_parallel_agents = 3
challenge_finders = 1
review_finders = 1

[gates]
round_code = "verify"
round_docs = "check"
secret_scan = "security:secrets"
pre_pr = "security"
docs_only_paths = ["docs/**", "specs/**", "*.md"]

[convergence]
converged = { all = [ { predicate = "no_gating_findings" } ] }
diverging = { any = [ { predicate = "count_rising", increases = 2 } ] }

[role.orchestrator]
tier = "frontier"
families = ["claude", "gpt"]

[role.implementer]
tier = "standard"
families = ["claude", "gpt", "gemini"]
harnesses = ["claude-code", "codex-cli", "antigravity"]

[role.challenger]
tier = "frontier"
families = ["gpt", "claude", "gemini"]
harnesses = ["codex-cli", "claude-code"]

[role.reviewer]
tier = "standard"
families = ["gpt", "claude", "gemini"]
harnesses = ["codex-cli", "claude-code"]

[role.integrator]
tier = "economy"
families = ["claude", "gpt"]
harnesses = ["claude-code"]

[stage.challenge]
finders = ["codex-adversarial"]

[stage.review]
finders = ["codex-verification"]

[stage.integration]
finder = [
  { id = "codex-cloud", trigger = "@codex review", completion = { kind = "comment", actor_id = 199175422, body = "Reviewed commit:" }, gates = true, carry = "identity" },
]
review_trigger = "after-ci"

[strategy.plan]
topology = "single-agent"
planning = "explicit"
delegation = "optional"
human_gates = []
description = "Plan first"

[review_guidelines]
file = "docs/review-guidelines.md"
challenge_focus = ""
review_focus = ""
TOML
gate_override_policy="${test_tmp}/gate-override-reader.json"
(
    cd "$repo_root"
    node "${asset_dir}/devflow-policy.mjs" resolve --policy "$gate_override_toml" --registry agent-registry.json \
        --taskfile-dir . --full-gate-runs 2 --max-concurrent-full-gates 1 --json
) >"$gate_override_policy" || fail "policy reader failed on operator gate overrides"
jq -e '
  .rounds.full_gate_runs == 2 and
  .gates.max_concurrent_full_gates == 1 and
  (.disclosures | map(select(.code == "gate-budget-override")) | length == 2)
' "$gate_override_policy" >/dev/null || fail "policy reader did not emit both gate-budget-override disclosures"

# 1) Same resolved policy recorded in a validated slate plan via plan-revise genesis.
gate_plan_repo="${test_tmp}/gate-override-plan-repo"
mkdir -p "$gate_plan_repo"
git init -q -b main "$gate_plan_repo"
git -C "$gate_plan_repo" remote add origin https://github.com/owner/repo.git
printf 'hello\n' >"$gate_plan_repo/src.txt"
git -C "$gate_plan_repo" add src.txt
git -C "$gate_plan_repo" -c user.name=test -c user.email=test@example.test commit -qm 'base'
gate_plan_base="$(git -C "$gate_plan_repo" rev-parse HEAD)"
gate_plan_token="$(cd "$gate_plan_repo" && node "${asset_dir}/run-record.mjs" lock acquire --slate gate-override-slate --session alice --issues 2502)" ||
    fail "could not acquire slate lock for #2502 plan test"
gate_plan_input="${test_tmp}/gate-override-genesis.json"
node --input-type=module - "${asset_dir}/run-record.mjs" "$gate_override_policy" "$gate_plan_base" "$gate_plan_input" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
const [writerPath, policyPath, baseSha, outPath] = process.argv.slice(2)
const { planPolicy } = await import(pathToFileURL(writerPath))
const resolved = JSON.parse(readFileSync(policyPath, 'utf8'))
const projected = planPolicy(resolved)
writeFileSync(outPath, JSON.stringify({
  repo: 'owner/repo',
  base_sha: baseSha,
  policy: projected,
  lane_profiles: [{ lane: 'lane-2502', policy: projected }],
  dispatcher: { kind: 'interactive', parallel_cap: projected.breadth.max_parallel_agents, foreman_max_parallel: null },
  issues: [{ number: 2502, title: 'Gate budget', url: 'https://github.com/owner/repo/issues/2502', verdict: 'valid', candidate_files: ['src.txt'], blocked_by: [] }],
  overlaps: [],
  lanes: [{ lane: 'lane-2502', issue: 2502, branch: 'feat/2502', run_id: 'run-2502', fence: [{ path: 'src.txt' }], expansions: [] }],
}, null, 2))
NODE
gate_plan_bin="${test_tmp}/gate-plan-bin"
mkdir -p "$gate_plan_bin"
cat >"${gate_plan_bin}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = label ] && [ "${2:-}" = list ]; then
    printf '[]\n'
    exit 0
fi
echo "unhandled gate-plan gh: $*" >&2
exit 99
STUB
chmod +x "${gate_plan_bin}/gh"
(cd "$gate_plan_repo" && PATH="${gate_plan_bin}:$PATH" node "${asset_dir}/plan-revise.mjs" genesis --slate gate-override-slate --session alice \
    --owner-token "$gate_plan_token" --input "$gate_plan_input" --reason 'operator gate overrides at dispatch') >/dev/null ||
    fail "plan-revise genesis failed for operator gate overrides"
gate_plan_file="${gate_plan_repo}/.git/dev-flow-v2/slates/gate-override-slate/plan.json"
node "${asset_dir}/validate-result-schemas.mjs" plan "$gate_plan_file" >/dev/null ||
    fail "slate plan with operator gate overrides failed schema validation"
jq -e '
  .revisions[0].plan.policy |
  .caps.full_gate_runs == 2 and
  .gates.max_concurrent_full_gates == 1 and
  (.operator_pins | any(. == "gate full_gate_runs=2 (baseline unbounded; source operator)")) and
  (.operator_pins | any(. == "gate max_concurrent_full_gates=1 (baseline unbounded; source operator)"))
' "$gate_plan_file" >/dev/null || fail "slate plan did not record the operator full_gate_runs=2 and max_concurrent_full_gates=1 values"

# Finding 6: a partial gates object in plan.json (missing any required gate target) is rejected.
partial_gates_plan="${test_tmp}/partial-gates-plan.json"
jq '.revisions[0].plan.policy.gates = {"max_concurrent_full_gates": 1}' "$gate_plan_file" >"$partial_gates_plan"
if partial_gates_out="$(node "${asset_dir}/validate-result-schemas.mjs" plan "$partial_gates_plan" 2>&1)"; then
    fail "partial gates object in plan.json was unexpectedly accepted"
fi
assert_contains "$partial_gates_out" 'missing required property round_code'
assert_contains "$partial_gates_out" 'missing required property round_docs'
assert_contains "$partial_gates_out" 'missing required property secret_scan'

# 2) Same resolved policy rendered in the PR body's policy-disclosure and verified by check-pr-body.
gate_override_record="$(fresh_record gate-override)"
rm -rf "${gate_override_record:?}/adjudications" "${gate_override_record:?}/passes"
mkdir -p "$gate_override_record/adjudications" "$gate_override_record/passes"
cp "$bare_zero_record/run.json" "$gate_override_record/run.json"
jq '.rigor.source = "default_rigor"' "$gate_override_policy" >"$gate_override_record/policy.json"

reset_gh_fixtures
seed_view 'Gate budget override PR body.
'
run publish --record "$gate_override_record" --repo owner/repo --pr 123 --head "$head_sha" \
    --sections policy-disclosure
assert_rc 0
assert_contains "$out" '"status": "published"'
published_gate_body="$(current_view_body)"
assert_contains "$published_gate_body" '- gate full_gate_runs overridden to 2 (baseline unbounded; source operator)'
assert_contains "$published_gate_body" '- gate max_concurrent_full_gates overridden to 1 (baseline unbounded; source operator)'
gate_body_file="${test_tmp}/gate-override-pr-body.md"
printf '%s\n' "$published_gate_body" >"$gate_body_file"
run check-pr-body --file "$gate_body_file"
assert_rc 0

# Refusal: invalid gate-budget-override setting is rejected.
bad_gate_record="$(fresh_record bad-gate-override)"
jq '.disclosures = [{"code":"gate-budget-override","setting":"bogus","value":"1","baseline":"unbounded","source":"operator"}]' \
    "$gate_override_record/policy.json" >"$bad_gate_record/policy.json"
run policy-disclosure --record "$bad_gate_record"
assert_rc 1
assert_contains "$err" 'setting must be full_gate_runs or max_concurrent_full_gates'

# Refusal: a gate disclosure whose value is not the one the policy resolved
# would publish a wrong value in the pull request body (harmon-devkit#2541).
while IFS='@' read -r edit expected; do
    jq "$edit" "$gate_override_record/policy.json" >"$bad_gate_record/policy.json"
    run policy-disclosure --record "$bad_gate_record"
    assert_rc 1
    assert_contains "$err" "$expected"
done <<'CASES'
.rounds.full_gate_runs = 3@gate-budget-override states full_gate_runs = 2, but the policy resolved 3
.gates.max_concurrent_full_gates = 5@gate-budget-override states max_concurrent_full_gates = 1, but the policy resolved 5
(.disclosures[] | select(.setting? == "full_gate_runs") | .value) = "20"@gate-budget-override states full_gate_runs = 20, but the policy resolved 2
.rounds.full_gate_runs = null@gate-budget-override states full_gate_runs = 2, but the policy resolved no value
del(.gates.max_concurrent_full_gates)@gate-budget-override states max_concurrent_full_gates = 1, but the policy resolved no value
CASES
# The unchanged policy still renders.
cp "$gate_override_record/policy.json" "$bad_gate_record/policy.json"
run policy-disclosure --record "$bad_gate_record"
assert_rc 0

# harmon-devkit#942: the reader's per-finder (model, effort, source) triple and
# its off-profile disclosure reach the PR body's policy block from policy.json.
finder_toml="${test_tmp}/finder-override.toml"
{
    cat "$gate_override_toml"
    printf '\n[finder.codex-adversarial]\nmodel = "astra"\neffort = "xhigh"\n'
} >"$finder_toml"
finder_record="$(fresh_record finder-models)"
(
    cd "$repo_root"
    node "${asset_dir}/devflow-policy.mjs" resolve --policy "$finder_toml" --registry agent-registry.json \
        --taskfile-dir . --json
) | jq '.rigor.source = "default_rigor"' >"$finder_record/policy.json" || fail "policy reader failed on a finder override"
jq -e '.finder_models.challenge[0].cli_model == "gpt-6.3-astra" and
  (.disclosures | any(.code == "off-profile-finder-model"))' "$finder_record/policy.json" >/dev/null ||
    fail "the reader did not resolve the finder override"
run policy-disclosure --record "$finder_record"
assert_rc 0
assert_contains "$out" '- challenge finder codex-adversarial model astra (apex) is off-profile (challenger tier '
assert_contains "$out" '- challenge finder codex-adversarial [primary]: model gpt-6.3-astra (astra, apex; finder-override), effort xhigh (finder-override)'
assert_contains "$out" '- review finder codex-verification [primary]: model '
finder_body_file="${test_tmp}/finder-pr-body.md"
printf '<!-- dev-flow:begin:policy-disclosure -->\n%s\n<!-- dev-flow:end:policy-disclosure -->\n' "$out" >"$finder_body_file"
run check-pr-body --file "$finder_body_file"
assert_rc 0
jq '.disclosures += [{"code":"finder-effort-ignored","role":"challenger","stage":"challenge","finder":"copilot-adversarial","effort":"high","source":"rigor","reason":"the finder names no harness with an effort axis"}]' \
    "$finder_record/policy.json" >"${test_tmp}/finder-ignored.json"
cp "${test_tmp}/finder-ignored.json" "$finder_record/policy.json"
run policy-disclosure --record "$finder_record"
assert_rc 0
assert_contains "$out" '- challenge finder copilot-adversarial effort high ignored: the finder names no harness with an effort axis (source rigor)'
# Refusals: a malformed triple, and a disclosure missing a field.
bad_finder_record="$(fresh_record bad-finder-models)"
jq '.finder_models.challenge[0].model_source = 7' "$finder_record/policy.json" >"$bad_finder_record/policy.json"
run policy-disclosure --record "$bad_finder_record"
assert_rc 1
assert_contains "$err" 'finder_models.challenge[] entries need string'
jq '.disclosures = [{"code":"off-profile-finder-model","role":"challenger","stage":"challenge","finder":"codex-adversarial","model":"astra","tier":"apex","source":"finder-override"}]' \
    "$finder_record/policy.json" >"$bad_finder_record/policy.json"
run policy-disclosure --record "$bad_finder_record"
assert_rc 1
assert_contains "$err" 'off-profile-finder-model entry must contain exactly string fields'

echo "ai/skills/universal/dev-flow-support/assets/render-dev-flow.mjs publish (fake gh, no network): PASS"
