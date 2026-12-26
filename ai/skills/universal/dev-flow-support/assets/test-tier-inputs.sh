#!/usr/bin/env bash
# test-tier-inputs.sh — unit and end-to-end cases for tier-inputs.mjs, the
# consumer-side label translation /orchestrate and /implement run before
# devflow-policy.mjs resolve (harmon-devkit#1248).
#
# The unit cases pin the translation rules (stored Tier vs pin, the ambiguous
# pin, role-label conflicts, rigor/strategy label conflicts, Risk/Complexity
# from labels or fields). The end-to-end cases feed the translation to the
# vendored reader over this repository's fixture base policy (which carries a
# [tier.matrix]) and check the resolved implementer tier, its source, and the
# PR-body disclosure lines — including the routed cases from the issue
# comments: a pin beats a scoped label (and the label is disclosed as
# overridden), a scoped label beats the derived Tier, and a leftover
# tier:adaptive label resolves as absent.
#
# Run from scripts/test-skills.sh (task test:skills).
set -euo pipefail

asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
helper="$asset_dir/tier-inputs.mjs"
reader="$asset_dir/devflow-policy.mjs"
package_dir="$(cd "$asset_dir/.." && pwd -P)"
repo_root="$(git -C "$asset_dir" rev-parse --show-toplevel 2>/dev/null || true)"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/tier-inputs.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

# The policy fixtures belong to the source repository, not this package.
# A consumer runs the independent cases with the built-in policy fallback.
fixture_dir="${repo_root:-$scratch/no-repository}/ai/schemas/fixtures/devflow-conformance"
fixtures_available=0
# Only the source-tree copy of this package owns the fixtures: a vendored copy
# never reads a consumer's same-named directory, whatever it contains.
source_tree=0
if [ -n "$repo_root" ] && [ -d "$repo_root/ai/skills/universal/dev-flow-support" ] &&
    [ "$(cd "$repo_root/ai/skills/universal/dev-flow-support" && pwd -P)" = "$package_dir" ]; then
    source_tree=1
fi
if [ "$source_tree" -eq 1 ]; then
    [ -d "$fixture_dir" ] || {
        echo "test-tier-inputs: missing source-tree fixtures: $fixture_dir" >&2
        exit 1
    }
    for fixture in policy.toml agent-registry.json task-targets.json; do
        [ -f "$fixture_dir/$fixture" ] || {
            echo "test-tier-inputs: missing source-tree fixture: $fixture_dir/$fixture" >&2
            exit 1
        }
    done
    fixtures_available=1
fi
base_policy="$fixture_dir/policy.toml"
# An absent final file under an existing parent selects the built-in fallback;
# an absent parent is a malformed policy path and must not be used as fallback.
[ "$fixtures_available" -eq 1 ] || base_policy="$scratch/absent-policy.toml"
fixture_dir_recipe="$fixture_dir"
run_profile_policy="$scratch/run-profile-policy.toml"
if [ "$fixtures_available" -eq 1 ]; then
    cp "$base_policy" "$run_profile_policy"
    cat >>"$run_profile_policy" <<'TOML'

[run.standardize-repo]
rigor = "standard"
breadth = "standard"
strategy = "orchestrate"
TOML
fi
# The failure recipes need only a working directory, even outside a Git repo.
repo_root="${repo_root:-$package_dir}"

failures=0
pass=0
skipped=0
fail() {
    echo "  ✗ $*" >&2
    failures=$((failures + 1))
    return 0
}
ok() {
    pass=$((pass + 1))
    return 0
}

# Each counted case has one assertion, matching ok/fail's pass accounting.
need_fixtures() {
    if [ "$fixtures_available" -eq 1 ]; then
        return 0
    fi
    skipped=$((skipped + ${1:-1}))
    return 1
}
fixture_expect_args() { if need_fixtures; then expect_args "$@"; fi; }
fixture_expect_warning() { if need_fixtures; then expect_warning "$@"; fi; }
fixture_expect_source() { if need_fixtures; then expect_source "$@"; fi; }

# translate JSON → prints the helper's JSON output. The policy defaults to
# the fixture base policy; TRANSLATE_POLICY overrides it (an absent path is the
# built-in fallback).
translate() {
    printf '%s' "$1" | node "$helper" --policy "${TRANSLATE_POLICY:-$base_policy}"
}

# expect_args NAME INPUT EXPECTED_ARGS_JSON — exact argument vector.
expect_args() {
    local name="$1" input="$2" want="$3" got
    got="$(translate "$input" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.stringify(JSON.parse(s).args)))')"
    if [ "$got" = "$want" ]; then ok; else fail "$name: args $got, expected $want"; fi
}

# expect_warning NAME INPUT CODE [SUBSTRING...] — a warning with CODE whose
# message contains every SUBSTRING.
expect_warning() {
    local name="$1" input="$2" code="$3"
    shift 3
    local out
    out="$(translate "$input")"
    if ! node -e '
const out = JSON.parse(process.argv[1]);
const [code, ...subs] = process.argv.slice(2);
const w = out.warnings.find((x) => x.code === code);
process.exit(w && subs.every((s) => w.message.includes(s)) ? 0 : 1);
' "$out" "$code" "$@"; then
        fail "$name: no warning $code containing [$*] in $(printf '%s' "$out" | tr '\n' ' ')"
    else
        ok
    fi
}

echo "==> tier-inputs.mjs: translation rules"
expect_args "no policy labels" '{"labels":["bug","area:skills"]}' '[]'
expect_args "unqualified tier is the stored Tier" '{"labels":["tier:standard"]}' '["--stored-tier=standard"]'
expect_args "trusted pin" \
    '{"labels":["tier:pinned","tier:frontier"],"pin_provenance":{"marker_trusted":true,"value_trusted":true}}' \
    '["--pinned-tier=frontier","--pin-marker-trusted","--pin-value-trusted"]'
expect_args "unverified pin passes no trust flags" '{"labels":["tier:pinned","tier:frontier"]}' '["--pinned-tier=frontier"]'
expect_args "ambiguous pin passes no pinned Tier and keeps the classification" \
    '{"owner_type":"User","labels":["tier:pinned","tier:frontier","tier:standard","risk:high","complexity:m"],"pin_provenance":{"marker_trusted":true,"value_trusted":true}}' \
    '["--risk=high","--complexity=m"]'
expect_warning "ambiguous pin names both values" \
    '{"labels":["tier:pinned","tier:frontier","tier:standard"]}' pin-ambiguous "tier:frontier" "tier:standard"
expect_warning "a pin with no value is reported" '{"labels":["tier:pinned"]}' pin-without-tier
expect_args "two stored Tiers without a pin pass neither" '{"labels":["tier:local","tier:apex"]}' '[]'

echo "==> tier-inputs.mjs: ambiguity is counted over RAW values (review round 2, R2-1, and its property audit)"
pin_trust='"pin_provenance":{"marker_trusted":true,"value_trusted":true}'
expect_args "a malformed second Tier label makes a pin ambiguous" \
    "{\"labels\":[\"tier:pinned\",\"tier:apex\",\"tier:APEX\"],$pin_trust}" '[]'
expect_warning "the mixed-validity ambiguous pin names both values" \
    "{\"labels\":[\"tier:pinned\",\"tier:apex\",\"tier:APEX\"],$pin_trust}" pin-ambiguous "tier:apex" "tier:APEX"
expect_args "an empty Tier label still counts toward pin ambiguity" \
    "{\"labels\":[\"tier:pinned\",\"tier:apex\",\"tier:\"],$pin_trust}" '[]'
expect_args "a lone malformed pinned value is never forwarded" "{\"labels\":[\"tier:pinned\",\"tier:APEX\"],$pin_trust}" '[]'
expect_warning "a lone malformed pinned value is named" "{\"labels\":[\"tier:pinned\",\"tier:APEX\"],$pin_trust}" pin-value-invalid "tier:APEX"
expect_args "a malformed second stored Tier makes the cache ambiguous" '{"labels":["tier:apex","tier:APEX"]}' '[]'
expect_warning "the mixed-validity stored Tier is named" '{"labels":["tier:apex","tier:APEX"]}' stored-tier-ambiguous "tier:apex" "tier:APEX"
expect_args "an empty classification label passes the sentinel, never nothing" '{"owner_type":"User","labels":["risk:"]}' '["--risk=conflict"]'
expect_args "an empty classification label beside a valid one is a conflict" \
    '{"owner_type":"User","labels":["risk:high","risk:"]}' '["--risk=conflict"]'
expect_warning "a malformed role-label rival is named in the conflict" \
    '{"labels":["tier:implementer:economy","tier:implementer:APEX"],"authorized_labels":["tier:implementer:economy","tier:implementer:APEX"]}' \
    tier-role-label-conflict "tier:implementer:APEX" "economy is the one passed"
expect_args "the valid role label still applies beside a malformed rival" \
    '{"labels":["tier:implementer:economy","tier:implementer:APEX"],"authorized_labels":["tier:implementer:economy","tier:implementer:APEX"]}' \
    '["--tier-labels=implementer=economy"]'
for bad_operator in '{"operator":{"rigor":"Deep"}}' '{"operator":{"strategy":"Plan"}}'; do
    if printf '%s' "$bad_operator" | node "$helper" --policy "$base_policy" >/dev/null 2>&1; then
        fail "a malformed operator value must be a usage error, never dropped: $bad_operator"
    else
        ok
    fi
done

echo "==> tier-inputs.mjs: the input document's shape and keys are validated (integration remediation 1)"
# expect_usage_error_input NAME INPUT — the helper exits 2 on INPUT.
expect_usage_error_input() {
    local name="$1" input="$2" rc=0
    printf '%s' "$input" | node "$helper" --policy "$base_policy" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 2 ]; then ok; else fail "$name: expected exit 2, got $rc"; fi
}
expect_usage_error_input "a null document (thread 4176257533)" 'null'
expect_usage_error_input "an array document (thread 4176257533)" '[]'
expect_usage_error_input "a string document (thread 4176257533)" '"oops"'
expect_usage_error_input "an unknown operator key (thread 4176257545)" '{"operator":{"rigour":"deep"}}'
expect_usage_error_input "an unknown top-level key (thread 4176257545)" '{"labelz":["tier:apex"]}'
expect_usage_error_input "a policy key inside the document" '{"policy":{"rigors":[],"strategies":[]}}'
expect_usage_error_input "an unknown fields key (integration remediation 2, thread 4178249112)" '{"owner_type":"Organization","fields":{"rsk":"critical"}}'
expect_args "the two known fields keys still apply" '{"owner_type":"Organization","fields":{"risk":"critical","complexity":"xl"}}' '["--risk=critical","--complexity=xl"]'
expect_warning "a non-slug classification value says it becomes the sentinel, not 'ignored'" \
    '{"owner_type":"User","labels":["risk:HIGH"]}' label-value-invalid "--risk=conflict"

echo "==> tier-inputs.mjs: pin_provenance keys and types (integration remediation 3, thread 4178487551)"
expect_usage_error_input "an unknown pin_provenance key" '{"pin_provenance":{"markerTrusted":true}}'
expect_usage_error_input "a non-boolean pin_provenance value" '{"pin_provenance":{"marker_trusted":"yes"}}'
expect_usage_error_input "a null pin_provenance value" '{"pin_provenance":{"value_trusted":null}}'

echo "==> tier-inputs.mjs: every path records the rigor and strategy source (thread 4178487553)"
# expect_source NAME INPUT AXIS SOURCE — translation inputs.<AXIS>.source.
expect_source() {
    local name="$1" input="$2" axis="$3" want="$4" got
    got="$(translate "$input" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const i=JSON.parse(s).inputs[process.argv[1]];console.log(i?i.source:"MISSING")})' "$axis")"
    if [ "$got" = "$want" ]; then ok; else fail "$name: inputs.$axis.source is $got, expected $want"; fi
}
expect_source "no strategy label: default" '{"labels":[]}' strategy default
fixture_expect_source "an authorized strategy label: label" '{"labels":["strategy:council"],"authorized_labels":["strategy:council"]}' strategy label
expect_source "an operator strategy: operator" '{"operator":{"strategy":"council"}}' strategy operator
fixture_expect_source "two strategy labels: default (ambiguous)" \
    '{"labels":["strategy:plan","strategy:council"],"authorized_labels":["strategy:plan","strategy:council"]}' strategy default
expect_source "an unknown strategy label: default" '{"labels":["strategy:bogus"],"authorized_labels":["strategy:bogus"]}' strategy default
expect_source "no rigor label: default" '{"labels":[]}' rigor default
fixture_expect_source "an authorized rigor label: label" '{"labels":["rigor:deep"],"authorized_labels":["rigor:deep"]}' rigor label
expect_source "an operator rigor: operator" '{"operator":{"rigor":"light"}}' rigor operator
if need_fixtures 4; then
    echo "==> tier-inputs.mjs: a named run is translated with its label provenance intact"
    TRANSLATE_POLICY="$run_profile_policy"
    expect_args "an operator run emits the reader's --run option" \
        '{"operator":{"run":"standardize-repo"}}' '["--run","standardize-repo"]'
    expect_args "run translation retains a label-sourced rigor" \
        '{"labels":["rigor:standard"],"authorized_labels":["rigor:standard"],"operator":{"run":"standardize-repo"}}' \
        '["--run","standardize-repo","--rigor","standard","--rigor-source=label"]'
    expect_args "run translation carries the strategy label source into the reader" \
        '{"labels":["strategy:plan"],"authorized_labels":["strategy:plan"],"operator":{"run":"standardize-repo"}}' \
        '["--run","standardize-repo","--strategy","plan","--strategy-source=label"]'
    expect_warning "ambiguous strategy labels disclose that the selected run supplies the axis" \
        '{"labels":["strategy:plan","strategy:council"],"authorized_labels":["strategy:plan","strategy:council"],"operator":{"run":"standardize-repo"}}' \
        strategy-label-ambiguous 'run profile "standardize-repo" supplies strategy "orchestrate"'
    unset TRANSLATE_POLICY
fi

echo "==> tier-inputs.mjs: extra-colon labels are counted, never dropped (integration remediation 1, thread 4176257550)"
expect_args "an extra-colon Risk label is the off-scale sentinel" '{"owner_type":"User","labels":["risk:high:typo"]}' '["--risk=conflict"]'
expect_args "an extra-colon Complexity label is the off-scale sentinel" \
    '{"owner_type":"User","labels":["risk:high","complexity:m:typo"]}' '["--risk=high","--complexity=conflict"]'
expect_args "an extra-colon Tier label makes a pin ambiguous" \
    "{\"labels\":[\"tier:pinned\",\"tier:apex\",\"tier:apex:old\"],$pin_trust}" '[]'
expect_warning "the extra-colon ambiguous pin names both values" \
    "{\"labels\":[\"tier:pinned\",\"tier:apex\",\"tier:apex:old\"],$pin_trust}" pin-ambiguous "tier:apex" "tier:apex:old"
expect_args "an extra-colon Tier label makes the stored Tier ambiguous" '{"labels":["tier:apex","tier:apex:old"]}' '[]'
expect_args "an unknown-role tier label still counts toward pin ambiguity" \
    "{\"labels\":[\"tier:pinned\",\"tier:apex\",\"tier:foo:bar\"],$pin_trust}" '[]'
expect_warning "an extra-colon role label is a named rival, never forwarded" \
    '{"labels":["tier:implementer:apex:x","tier:implementer:economy"],"authorized_labels":["tier:implementer:apex:x","tier:implementer:economy"]}' \
    tier-role-label-conflict "tier:implementer:apex:x" "economy is the one passed"
expect_args "an extra-colon role label is never forwarded" \
    '{"labels":["tier:implementer:apex:x","tier:implementer:economy"],"authorized_labels":["tier:implementer:apex:x","tier:implementer:economy"]}' \
    '["--tier-labels=implementer=economy"]'
expect_args "an extra-colon rigor label names nothing and is ignored" \
    '{"labels":["rigor:deep:x"],"authorized_labels":["rigor:deep:x"]}' '[]'
expect_args "an extra-colon strategy label names nothing and is ignored" \
    '{"labels":["strategy:plan:x"],"authorized_labels":["strategy:plan:x"]}' '[]'
expect_args "an unauthorized extra-colon role label is still gated" '{"labels":["tier:implementer:apex:x"]}' '[]'
expect_warning "two stored Tiers without a pin warn" '{"labels":["tier:local","tier:apex"]}' stored-tier-ambiguous "tier:local" "tier:apex"
expect_args "role-label conflict takes the strongest" \
    '{"labels":["tier:implementer:economy","tier:implementer:frontier"],"authorized_labels":["tier:implementer:economy","tier:implementer:frontier"]}' \
    '["--tier-labels=implementer=frontier"]'
expect_warning "role-label conflict is disclosed" \
    '{"labels":["tier:implementer:economy","tier:implementer:frontier"],"authorized_labels":["tier:implementer:economy","tier:implementer:frontier"]}' \
    tier-role-label-conflict "frontier"
expect_args "a leftover tier:<role>:adaptive reaches the reader to be named retired" \
    '{"labels":["tier:reviewer:adaptive"],"authorized_labels":["tier:reviewer:adaptive"]}' '["--tier-labels=reviewer=adaptive"]'
fixture_expect_args "rigor-label conflict takes the strongest" \
    '{"labels":["rigor:light","rigor:deep"],"authorized_labels":["rigor:light","rigor:deep"]}' '["--rigor","deep","--rigor-source=label"]'
expect_args "operator rigor outranks a rigor label" \
    '{"labels":["rigor:deep"],"authorized_labels":["rigor:deep"],"operator":{"rigor":"light"}}' '["--rigor","light","--rigor-source=operator"]'
fixture_expect_args "two strategy labels pass none" \
    '{"labels":["strategy:plan","strategy:council"],"authorized_labels":["strategy:plan","strategy:council"]}' '[]'
fixture_expect_warning "two strategy labels warn" \
    '{"labels":["strategy:plan","strategy:council"],"authorized_labels":["strategy:plan","strategy:council"]}' strategy-label-ambiguous
expect_args "operator tiers" '{"operator":{"tiers":{"implementer":"apex","reviewer":"frontier"}}}' \
    '["--tier-overrides=implementer=apex,reviewer=frontier"]'
expect_args "org fields are the classification" '{"owner_type":"Organization","fields":{"risk":"low","complexity":"xl"}}' '["--risk=low","--complexity=xl"]'
expect_args "org field options keep their own capitalization" '{"owner_type":"Organization","fields":{"risk":"High","complexity":"XL"}}' '["--risk=high","--complexity=xl"]'
expect_args "a field wins over a disagreeing label" '{"owner_type":"Organization","labels":["risk:high"],"fields":{"risk":"low"}}' '["--risk=low"]'
expect_warning "a disagreeing org label is named inert" '{"owner_type":"Organization","labels":["risk:high"],"fields":{"risk":"low"}}' risk-label-inert "risk:high"

echo "==> tier-inputs.mjs: the owner type is the classification's storage mode (harmon-devkit#1328)"
# Organization: Risk and Complexity come ONLY from issue fields. An unset,
# omitted or null field leaves the axis unset whatever labels the issue
# carries — a stale same-axis label must never select the derived Tier.
for org_input in \
    '{"owner_type":"Organization","labels":["risk:critical","complexity:xl"],"fields":{}}' \
    '{"owner_type":"Organization","labels":["risk:critical","complexity:xl"],"fields":{"risk":null,"complexity":null}}' \
    '{"owner_type":"Organization","labels":["risk:critical","complexity:xl"],"fields":{"risk":"","complexity":""}}'; do
    expect_args "org: unset fields read no rating label ($org_input)" "$org_input" '[]'
done
# A field read that never completed is not "unset": with no fields object the
# caller has nothing authoritative, so translation refuses (indeterminate).
expect_usage_error_input "org: no fields object (a failed or skipped read) is refused" \
    '{"owner_type":"Organization","labels":["risk:critical","complexity:xl"]}'
expect_usage_error_input "org: even with no labels, the fields read is required" \
    '{"owner_type":"Organization"}'
expect_args "org: an unset field leaves only its own axis unset" \
    '{"owner_type":"Organization","labels":["risk:critical","complexity:xl"],"fields":{"risk":"low","complexity":null}}' '["--risk=low"]'
expect_warning "org: a label beside an unset field says the axis stays unset" \
    '{"owner_type":"Organization","labels":["complexity:xl"],"fields":{"complexity":null}}' complexity-label-inert "complexity:xl" "stays unset"
expect_args "org: conflicting stale labels are inert too, never the sentinel" \
    '{"owner_type":"Organization","labels":["risk:high","risk:low"],"fields":{"risk":"medium"}}' '["--risk=medium"]'
# User: labels are the storage of record, exactly as before.
expect_args "personal: labels are the classification" '{"owner_type":"User","labels":["risk:low","complexity:xl"]}' '["--risk=low","--complexity=xl"]'
expect_usage_error_input "personal: issue fields are refused (they exist only on org repositories)" \
    '{"owner_type":"User","labels":["risk:low"],"fields":{"risk":"high"}}'
expect_usage_error_input "personal: even a null field is refused" '{"owner_type":"User","fields":{"risk":null}}'
expect_usage_error_input "personal: even an empty fields object is refused" '{"owner_type":"User","labels":["risk:low"],"fields":{}}'
# No owner type: the storage mode is unknown, so a classification input is a
# usage error rather than read from either source or silently dropped.
expect_usage_error_input "no owner_type with a rating label" '{"labels":["risk:high","complexity:m"]}'
expect_usage_error_input "no owner_type with a set field" '{"fields":{"risk":"high"}}'
expect_args "no owner_type and no classification input still translates" '{"labels":["tier:standard"],"fields":{"risk":null}}' '["--stored-tier=standard"]'
expect_usage_error_input "an unknown owner_type" '{"owner_type":"organization","labels":["risk:high"]}'
expect_args "conflicting risk labels pass the off-scale sentinel (review round 1, R1-1)" \
    '{"owner_type":"User","labels":["risk:high","risk:low","complexity:s"]}' '["--risk=conflict","--complexity=s"]'
expect_args "a non-slug classification value passes the sentinel, never nothing" '{"owner_type":"User","labels":["risk:HIGH"]}' '["--risk=conflict"]'
expect_args "a non-slug value never reaches the reader" '{"labels":["tier:--json"]}' '[]'
if printf '%s' '{"labels":"tier:standard"}' | node "$helper" --policy "$base_policy" >/dev/null 2>&1; then
    fail "malformed input must exit non-zero"
else
    ok
fi

echo "==> tier-inputs.mjs: labels naming nothing in the policy are ignored (challenge round 1, C1-2)"
expect_args "an unknown strategy label is dropped" \
    '{"labels":["strategy:bogus"],"authorized_labels":["strategy:bogus"]}' '[]'
expect_warning "an unknown strategy label warns" \
    '{"labels":["strategy:bogus"],"authorized_labels":["strategy:bogus"]}' strategy-label-unknown "strategy:bogus"
fixture_expect_args "an unknown strategy label does not make a known one ambiguous" \
    '{"labels":["strategy:bogus","strategy:council"],"authorized_labels":["strategy:bogus","strategy:council"]}' '["--strategy","council","--strategy-source=label"]'
expect_args "an unknown rigor label is dropped" '{"labels":["rigor:extreme"],"authorized_labels":["rigor:extreme"]}' '[]'
expect_warning "an unknown rigor label warns" \
    '{"labels":["rigor:extreme"],"authorized_labels":["rigor:extreme"]}' rigor-label-unknown "rigor:extreme"
expect_args "an operator strategy is never filtered" '{"operator":{"strategy":"bogus"}}' '["--strategy","bogus"]'
mkdir -p "$scratch/absent"
TRANSLATE_POLICY="$scratch/absent/.devflow.toml"
expect_args "absent policy: rigor:deep names nothing in the built-in fallback" \
    '{"labels":["rigor:deep"],"authorized_labels":["rigor:deep"]}' '[]'
expect_args "absent policy: rigor:standard is the fallback's own level" \
    '{"labels":["rigor:standard"],"authorized_labels":["rigor:standard"]}' '["--rigor","standard","--rigor-source=label"]'
expect_args "absent policy: strategy:council names nothing" \
    '{"labels":["strategy:council"],"authorized_labels":["strategy:council"]}' '[]'
expect_args "absent policy: strategy:plan is the fallback's own strategy" \
    '{"labels":["strategy:plan"],"authorized_labels":["strategy:plan"]}' '["--strategy","plan","--strategy-source=label"]'
unset TRANSLATE_POLICY

ln -s missing "$scratch/dangling-parent"
rc=0
printf '%s' '{"labels":[]}' | node "$helper" --policy "$scratch/dangling-parent/.devflow.toml" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok; else fail "a dangling policy parent must exit 2, got $rc"; fi
ln -s missing.toml "$scratch/dangling-policy.toml"
rc=0
printf '%s' '{"labels":[]}' | node "$helper" --policy "$scratch/dangling-policy.toml" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok; else fail "a dangling final policy symlink must exit 2, got $rc"; fi

echo "==> tier-inputs.mjs: execution-policy labels need verified provenance (challenge round 2, C2-1)"
expect_args "an unauthorized rigor label is dropped" '{"labels":["rigor:deep"]}' '[]'
expect_warning "an unauthorized rigor label is named" '{"labels":["rigor:deep"]}' policy-label-unauthorized "rigor:deep"
expect_args "an unauthorized strategy label is dropped" '{"labels":["strategy:council"]}' '[]'
expect_args "an unauthorized role label is dropped" '{"labels":["tier:implementer:apex"]}' '[]'
expect_warning "an unauthorized role label is named" '{"labels":["tier:implementer:apex"]}' policy-label-unauthorized "tier:implementer:apex"
expect_args "authorization is per label" \
    '{"labels":["rigor:deep","tier:implementer:apex"],"authorized_labels":["tier:implementer:apex"]}' '["--tier-labels=implementer=apex"]'
expect_args "authorizing a label the issue does not carry adds nothing" '{"labels":[],"authorized_labels":["rigor:deep"]}' '[]'
expect_args "classification and the stored Tier are never gated (ADR 2026-09-30 D3)" \
    '{"owner_type":"User","labels":["risk:high","complexity:m","tier:frontier"]}' '["--risk=high","--complexity=m","--stored-tier=frontier"]'
if printf '%s' '{"labels":[],"authorized_labels":"rigor:deep"}' | node "$helper" --policy "$base_policy" >/dev/null 2>&1; then
    fail "a non-array authorized_labels must exit non-zero"
else
    ok
fi
if printf '%s' '{"labels":[]}' | node "$helper" >/dev/null 2>&1; then
    fail "translating without --policy must be a usage error"
else
    ok
fi
printf 'schema_version = [\n' >"$scratch/broken.toml"
if printf '%s' '{"labels":[]}' | node "$helper" --policy "$scratch/broken.toml" >/dev/null 2>&1; then
    fail "an unparseable --policy must be refused, never treated as absent"
else
    ok
fi

echo "==> devflow-policy.mjs: a provenance flag never swallows a value (challenge round 1, C1-1)"
rc=0
node "$reader" resolve --policy "$base_policy" --json --pinned-tier apex --pin-marker-trusted false --pin-value-trusted \
    >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok; else fail "--pin-marker-trusted false must be a usage error (exit 2), got $rc"; fi
rc=0
node "$reader" resolve --policy "$base_policy" --json --pinned-tier apex --pin-value-trusted true --pin-marker-trusted \
    >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok; else fail "--pin-value-trusted true must be a usage error (exit 2), got $rc"; fi

echo "==> devflow-policy.mjs: an option a command does not name is refused (challenge round 2, C2-2)"
# expect_usage_error NAME ARG... — `resolve --policy <base> --json ARG...` exits 2.
expect_usage_error() {
    local name="$1" rc=0
    shift
    node "$reader" resolve --policy "$base_policy" --json "$@" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 2 ]; then ok; else fail "$name: expected exit 2, got $rc"; fi
}
expect_usage_error "a misspelled tier option with =value" "--tier-lables=implementer=apex"
expect_usage_error "a misspelled tier option with a separate value" --pinned-teir apex
expect_usage_error "a stray positional" stray
expect_usage_error "a value after --json" --json stray
expect_usage_error "a tier option given twice" --risk high --risk low
expect_usage_error "a provenance flag given twice (challenge round 3, C3-1)" \
    --pinned-tier apex --pin-marker-trusted --pin-marker-trusted --pin-value-trusted
rc=0
node "$reader" resolve --policy "$base_policy" --json --json >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]; then ok; else fail "--json stays repeatable (expected 0 or 3), got $rc"; fi
rc=0
node "$reader" detect --policy "$base_policy" --risk high >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok; else fail "detect must refuse a resolve-only option (exit 2), got $rc"; fi

# 36 fixture-policy resolution/disclosure assertions in this block, including
# the named run-profile disclosure cases below.
if need_fixtures 36; then
    echo "==> tier-inputs.mjs + devflow-policy.mjs: end to end over the fixture base policy"
    # e2e NAME INPUT IMPL_TIER IMPL_SOURCE [DISCLOSURE_SUBSTRING...]
    e2e() {
        local name="$1" input="$2" want_tier="$3" want_source="$4"
        shift 4
        local tr="$scratch/$RANDOM-tr.json" res="$scratch/$RANDOM-res.json" lines rc=0
        translate "$input" >"$tr"
        local -a args=()
        while IFS= read -r a; do args+=("$a"); done < <(node -e 'for (const a of JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).args) console.log(a)' "$tr")
        node "$reader" resolve --policy "$base_policy" --json ${args[@]+"${args[@]}"} >"$res" || rc=$?
        if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
            fail "$name: reader exited $rc"
            return 0
        fi
        local got
        got="$(node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(r.roles.implementer.tier+" "+r.roles.implementer.source)' "$res")"
        if [ "$got" != "$want_tier $want_source" ]; then
            fail "$name: implementer resolved $got, expected $want_tier $want_source"
            return 0
        fi
        lines="$(node "$helper" disclose --inputs "$tr" --resolved "$res")"
        local s
        for s in "$@"; do
            grep -qF -- "$s" <<<"$lines" || {
                fail "$name: disclosure lacks \"$s\":"$'\n'"$lines"
                return 0
            }
        done
        ok
    }

    trusted='"pin_provenance":{"marker_trusted":true,"value_trusted":true}'
    e2e "derived Tier sets the implementer" '{"owner_type":"User","labels":["risk:critical","complexity:xl"]}' apex derived \
        "source: derived" "issue Tier: derived apex"
    e2e "pin beats a scoped label, and the label is disclosed as overridden" \
        "{\"labels\":[\"tier:pinned\",\"tier:economy\",\"tier:implementer:frontier\"],\"authorized_labels\":[\"tier:implementer:frontier\"],$trusted}" economy pinned \
        "source: pinned" "pin: honored" "overridden: tier:implementer:frontier"
    e2e "pin-caused invariant break is named" \
        "{\"labels\":[\"tier:pinned\",\"tier:apex\"],$trusted}" apex pinned \
        "pin-caused invariant break: challenger"
    e2e "without the pin, the scoped label beats the derived Tier" \
        '{"owner_type":"User","labels":["tier:implementer:economy","risk:critical","complexity:xl"],"authorized_labels":["tier:implementer:economy"]}' economy label \
        "source: rigor" "issue Tier: derived apex"
    e2e "an unauthorized scoped label leaves the derived Tier in charge, and says so" \
        '{"owner_type":"User","labels":["tier:implementer:economy","risk:critical","complexity:xl"]}' apex derived \
        "source: derived" "warning [policy-label-unauthorized]" "tier:implementer:economy"
    e2e "ambiguous pin resolves through the derived Tier" \
        "{\"owner_type\":\"User\",\"labels\":[\"tier:pinned\",\"tier:apex\",\"tier:local\",\"risk:low\",\"complexity:xs\"],$trusted}" local derived \
        "warning [pin-ambiguous]" "tier:apex" "tier:local" "source: derived"
    e2e "untrusted pin resolves unpinned and says so" \
        '{"owner_type":"User","labels":["tier:pinned","tier:apex","risk:low","complexity:xs"]}' local derived \
        "pin: ignored (untrusted)" "warning [pin-untrusted]"
    e2e "leftover tier:adaptive resolves as absent" '{"labels":["tier:adaptive"]}' standard rigor-profile \
        "source: default" "warning [tier-retired]"
    # harmon-devkit#1328: on an organization issue a stale same-axis label
    # never selects the derived Tier; only the fields do.
    e2e "org: a stale rating label beside an unset field derives no Tier" \
        '{"owner_type":"Organization","labels":["risk:critical","complexity:xl"],"fields":{"risk":null}}' standard rigor-profile \
        "source: default" "warning [risk-label-inert]" "warning [complexity-label-inert]"
    e2e "org: the fields derive the Tier over disagreeing labels" \
        '{"owner_type":"Organization","labels":["risk:low","complexity:xs"],"fields":{"risk":"critical","complexity":"xl"}}' apex derived \
        "source: derived" "issue Tier: derived apex"
    e2e "no classification resolves to the default profile" '{"labels":[]}' standard rigor-profile "source: default"
    e2e "a stale strategy label no longer blocks resolution" \
        '{"labels":["strategy:bogus"],"authorized_labels":["strategy:bogus"]}' standard rigor-profile \
        "warning [strategy-label-unknown]"

    # harmon-devkit#2054: a chosen rigor selects the profile and never
    # displaces the derived Tier, upwards or downwards.
    e2e "an operator rigor leaves the derived Tier in charge" \
        '{"owner_type":"User","labels":["risk:critical","complexity:xl"],"operator":{"rigor":"cursory"}}' apex derived \
        "source: derived; profile economy" "off-profile: implementer tier apex"
    e2e "a rigor label leaves the derived Tier in charge" \
        '{"owner_type":"User","labels":["rigor:forensic","risk:low","complexity:xs"],"authorized_labels":["rigor:forensic"]}' local derived \
        "source: derived; profile frontier" "off-profile: implementer tier local"
    # A classification that yields no Tier: the chosen rigor's profile decides,
    # and the resolution is determinate.
    e2e "a chosen rigor decides where conflicting Risk labels yield no Tier" \
        '{"owner_type":"User","labels":["risk:low","risk:high","complexity:m"],"operator":{"rigor":"deep"}}' frontier rigor-profile \
        "source: rigor" "issue Tier: indeterminate"
    rc=0
    node "$reader" resolve --policy "$base_policy" --registry "$fixture_dir/agent-registry.json" \
        --task-targets "$fixture_dir/task-targets.json" --json --rigor deep --risk=conflict --complexity=m \
        >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then ok; else fail "a chosen rigor over a conflicting classification must exit 0, got $rc"; fi

    echo "==> a record made under the old order still replays"
    # Before harmon-devkit#2054 a chosen rigor's profile set the implementer
    # beside a different derived Tier. Retained run policies hold that shape.
    old_shape="$scratch/old-shape-policy.json"
    node "$reader" resolve --policy "$base_policy" --registry "$fixture_dir/agent-registry.json" \
        --task-targets "$fixture_dir/task-targets.json" --json --rigor deep --risk=high --complexity=s >"$old_shape"
    if node --input-type=module - "$reader" "$old_shape" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const { validateResolvedPolicy } = await import(process.argv[2]);
const record = JSON.parse(readFileSync(process.argv[3], "utf8"));
const implementer = record.roles.implementer;
assert.notEqual(record.issue_tier.tier, implementer.profile_tier, "the case needs a Tier off the profile");
implementer.tier = implementer.profile_tier;
implementer.source = "rigor-profile";
record.disclosures = record.disclosures.filter((entry) => entry.role !== "implementer" && entry.code !== "role-tier-floor");
validateResolvedPolicy(record);
JS
    then ok; else fail "a retained record of the old shape must still validate"; fi

    echo "==> run-profile disclosure reads all axis choices from the reader"
    run_translation="$scratch/run-profile-translation.json"
    run_resolved="$scratch/run-profile-resolved.json"
    printf '%s' \
        '{"labels":["rigor:deep"],"authorized_labels":["rigor:deep"],"operator":{"run":"standardize-repo"}}' |
        node "$helper" --policy "$run_profile_policy" >"$run_translation"
    local_args=()
    while IFS= read -r a; do local_args+=("$a"); done < <(node -e 'for (const a of JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).args) console.log(a)' "$run_translation")
    run_resolve_status=0
    node "$reader" resolve --policy "$run_profile_policy" --json "${local_args[@]}" >"$run_resolved" || run_resolve_status=$?
    if [ "$run_resolve_status" -ne 0 ] && [ "$run_resolve_status" -ne 3 ]; then
        fail "named run translation did not resolve through the reader (exit $run_resolve_status)"
    fi
    run_lines="$(node "$helper" disclose --inputs "$run_translation" --resolved "$run_resolved")"
    for run_text in \
        'Rigor: standard (source: operator)' \
        'Strategy: orchestrate (source: operator)' \
        'Run profile: standardize-repo (source: operator)' \
        'rigor standard (source: operator)' \
        'breadth standard (source: operator)' \
        'strategy orchestrate (source: operator)' \
        'run profile "standardize-repo" overrides rigor "deep" from label with "standard"'; do
        if grep -qF -- "$run_text" <<<"$run_lines"; then ok; else fail "run disclosure lacks \"$run_text\":"$'\n'"$run_lines"; fi
    done

    echo "==> a run profile leaves the issue's derived implementer Tier in charge"
    run_risk_translation="$scratch/run-risk-translation.json"
    run_risk_resolved="$scratch/run-risk-resolved.json"
    run_rigor_translation="$scratch/run-rigor-translation.json"
    run_rigor_resolved="$scratch/run-rigor-resolved.json"
    printf '%s' '{"owner_type":"User","labels":["risk:low","complexity:xs"],"operator":{"run":"standardize-repo"}}' |
        node "$helper" --policy "$run_profile_policy" >"$run_risk_translation"
    printf '%s' '{"operator":{"run":"standardize-repo","rigor":"standard"}}' |
        node "$helper" --policy "$run_profile_policy" >"$run_rigor_translation"
    for pair in "$run_risk_translation:$run_risk_resolved" "$run_rigor_translation:$run_rigor_resolved"; do
        tr="${pair%%:*}" res="${pair#*:}"
        local_args=()
        while IFS= read -r a; do local_args+=("$a"); done < <(node -e 'for (const a of JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).args) console.log(a)' "$tr")
        rc=0
        node "$reader" resolve --policy "$run_profile_policy" --json "${local_args[@]}" >"$res" || rc=$?
        if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then fail "run profile classification comparison exited $rc"; fi
    done
    node - "$run_risk_resolved" "$run_rigor_resolved" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const [risk, standard] = process.argv.slice(2).map((file) => JSON.parse(readFileSync(file, "utf8")));
assert.equal(risk.rigor.chosen_by, "operator");
assert.equal(standard.roles.implementer.tier, "standard");
assert.equal(standard.roles.implementer.source, "rigor-profile");
assert.equal(risk.roles.implementer.tier, "local");
assert.equal(risk.roles.implementer.source, "derived");
assert.equal(risk.roles.implementer.profile_tier, standard.roles.implementer.tier);
JS
    ok

    echo "==> a run profile's tier decides where the issue's Tier cannot be computed"
    run_conflict="$scratch/run-conflict.json"
    rc=0
    node "$reader" resolve --policy "$run_profile_policy" --registry "$fixture_dir/agent-registry.json" \
        --task-targets "$fixture_dir/task-targets.json" --json --run standardize-repo \
        --risk=conflict --complexity=m >"$run_conflict" 2>/dev/null || rc=$?
    if [ "$rc" -eq 0 ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const i = r.roles.implementer;
process.exit(r.issue_tier.status === "indeterminate" && i.tier === "standard" && i.source === "rigor-profile" ? 0 : 1);
' "$run_conflict"; then ok; else fail "a run profile must decide an unknown Tier with exit 0, got $rc: $(head -c 300 "$run_conflict")"; fi

    # The bottom rung's old name, `local`, still serves a `micro` request. The
    # corpus case for it has no eligible family, so it passes without the alias
    # (harmon-devkit#2054, challenge round 1). Here the one model that fits is
    # an eligible family's and carries the old name, for both capability
    # checks: an issue-derived tier and an authored role tier.
    echo "==> an eligible model under the old tier name serves a micro request"
    alias_registry="$scratch/alias-registry.json"
    node -e '
const fs = require("fs");
const registry = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
for (const family of registry.families)
  if (Array.isArray(family.models)) family.models = family.models.filter((m) => m.tier !== "micro" && m.tier !== "local");
registry.families.find((f) => f.slug === "claude").models.push({ slug: "tiny", tier: "local" });
fs.writeFileSync(process.argv[2], JSON.stringify(registry));
' "$fixture_dir/agent-registry.json" "$alias_registry"
    micro_policy="$scratch/micro-policy.toml"
    sed 's/"local"/"micro"/g' "$base_policy" >"$micro_policy"
    micro_authored="$scratch/micro-authored-policy.toml"
    sed 's/^integrator_tier *= *"economy"/integrator_tier = "micro"/' "$micro_policy" >"$micro_authored"
    # alias_case NAME POLICY ROLE ARG... — the role resolves micro with exit 0
    # and no tier-unachievable, and the registry's old name is reported.
    alias_case() {
        local name="$1" policy="$2" role="$3" rc=0
        shift 3
        node "$reader" resolve --policy "$policy" --registry "$alias_registry" \
            --task-targets "$fixture_dir/task-targets.json" --json "$@" >"$scratch/alias.json" 2>"$scratch/alias.err" || rc=$?
        if [ "$rc" -eq 0 ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const w = r.warnings;
process.exit(r.roles[process.argv[2]].tier === "micro" && w.some((x) => x.code === "tier-alias" && x.subject === "registry.claude/tiny") && !w.some((x) => x.code === "tier-unachievable") ? 0 : 1);
' "$scratch/alias.json" "$role"; then ok; else fail "$name: expected a served micro $role (exit $rc): $(head -c 400 "$scratch/alias.json" "$scratch/alias.err")"; fi
    }
    alias_case "an issue-derived micro implementer" "$micro_policy" implementer --risk=trivial --complexity=xs
    alias_case "an authored micro integrator" "$micro_authored" integrator

    echo "==> disclosure lines match what the reader resolved (integration remediation 2)"
    # disclose_lines INPUT — prints the PR-body disclosure lines for INPUT,
    # resolved over the fixture base policy.
    disclose_lines() {
        local tr="$scratch/$RANDOM-dl-tr.json" res="$scratch/$RANDOM-dl-res.json"
        translate "$1" >"$tr"
        local -a args=()
        while IFS= read -r a; do args+=("$a"); done < <(node -e 'for (const a of JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).args) console.log(a)' "$tr")
        node "$reader" resolve --policy "$base_policy" --json ${args[@]+"${args[@]}"} >"$res" 2>/dev/null || true
        node "$helper" disclose --inputs "$tr" --resolved "$res"
    }
    # Thread 4178249117: a REJECTED role label is disclosed once, as rejected,
    # with the reader's reason — never also as "overridden" or as a second warning.
    rejected_lines="$(disclose_lines '{"labels":["tier:reviewer:adaptive"],"authorized_labels":["tier:reviewer:adaptive"]}')"
    if grep -qF "rejected: tier:reviewer:adaptive" <<<"$rejected_lines" &&
        grep -qF "retired" <<<"$rejected_lines" &&
        ! grep -qF "overridden:" <<<"$rejected_lines" &&
        ! grep -qF "warning [tier-retired]" <<<"$rejected_lines"; then
        ok
    else
        fail "a rejected role label must be disclosed once, as rejected, with the reason:"$'\n'"$rejected_lines"
    fi
    # A VALID label that lost to a stronger rung is still "overridden".
    e2e "a valid scoped label beaten by a pin is still disclosed as overridden" \
        "{\"labels\":[\"tier:pinned\",\"tier:economy\",\"tier:implementer:frontier\"],\"authorized_labels\":[\"tier:implementer:frontier\"],$trusted}" \
        economy pinned "overridden: tier:implementer:frontier"
    # Thread 4178249123: an ambiguous pin drops the pin rung only — an authorized
    # scoped label still decides, and no line claims the derived Tier decided.
    e2e "an ambiguous pin plus an authorized scoped label resolves the label" \
        "{\"owner_type\":\"User\",\"labels\":[\"tier:pinned\",\"tier:apex\",\"tier:local\",\"tier:implementer:economy\",\"risk:critical\",\"complexity:xl\"],\"authorized_labels\":[\"tier:implementer:economy\"],$trusted}" \
        economy label "warning [pin-ambiguous]" "the pin rung is dropped" "source: rigor"
    ambiguous_lines="$(disclose_lines "{\"labels\":[\"tier:pinned\",\"tier:apex\",\"tier:local\",\"tier:implementer:economy\"],\"authorized_labels\":[\"tier:implementer:economy\"],$trusted}")"
    if grep -qF "resolves through its derived Tier" <<<"$ambiguous_lines"; then
        fail "the ambiguous-pin disclosure must not claim the derived Tier decided:"$'\n'"$ambiguous_lines"
    else
        ok
    fi

    echo "==> disclose names the selection sources from the translation (thread 4178487553)"
    for case_def in \
        'label|{"labels":["strategy:council"],"authorized_labels":["strategy:council"]}|Strategy: council (source: label)' \
        'operator|{"operator":{"strategy":"council"}}|Strategy: council (source: operator)' \
        'default|{"labels":[]}|Strategy: plan (source: default)' \
        'ambiguous|{"labels":["strategy:plan","strategy:council"],"authorized_labels":["strategy:plan","strategy:council"]}|ambiguous between plan, council'; do
        case_name="${case_def%%|*}"
        rest="${case_def#*|}"
        case_input="${rest%|*}"
        case_want="${rest##*|}"
        case_lines="$(disclose_lines "$case_input")"
        if grep -qF -- "$case_want" <<<"$case_lines"; then ok; else fail "disclose ($case_name) lacks \"$case_want\":"$'\n'"$case_lines"; fi
    done

fi

echo "==> the documented step-0 trigger sees committed, staged, unstaged and untracked edits (thread 4178487547)"
# The trigger command block is EXTRACTED from dev-flow-support/SKILL.md (the
# first ```sh block after "When it applies"), so this tests the documented
# text itself, not a copy that could drift from it.
dfs_md="$asset_dir/../SKILL.md"
trigger_cmd="$(awk '/When it applies:/{seen=1} seen && /```sh/{grab=1; next} grab && /```/{exit} grab{sub(/^[[:space:]]+/, ""); print}' "$dfs_md")"
if [ -z "$trigger_cmd" ]; then
    fail "could not extract the step-0 trigger command from dev-flow-support/SKILL.md"
else
    trig="$scratch/trigger-repo"
    git init -q -b main "$trig"
    git -C "$trig" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m base
    mkdir -p "$trig/ai/skills/universal/dev-flow-support/assets/lib"
    # The caller validates and binds the target remote; the probe consumes
    # that binding and reads only that remote's default branch.
    git -C "$trig" remote add origin https://github.com/Acme/Widget.git
    git -C "$trig" update-ref refs/remotes/origin/main HEAD
    git -C "$trig" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    git -C "$trig" checkout -q -b topic
    trig_remote="origin"
    # run_trigger — defines the extracted step0_probe in $trig, runs the
    # documented call, and prints "rc=<n> <governing files>".
    run_trigger() {
        (cd "$trig" && remote="$trig_remote" && eval "$trigger_cmd" && printf 'rc=%s %s' "$rc" "$(printf '%s' "$governing" | tr '\n' ' ')") 2>/dev/null
    }
    # expect_trigger NAME applies|none|indeterminate [FILE] — the probe's rc is
    # 0, 1 or 2; for "applies", FILE must be among the governing files.
    expect_trigger() {
        local name="$1" want="$2" file="${3:-}" out want_rc
        case "$want" in applies) want_rc=0 ;; none) want_rc=1 ;; *) want_rc=2 ;; esac
        out="$(run_trigger)"
        if [ "${out%% *}" != "rc=$want_rc" ]; then
            fail "step-0 probe ($name): expected $want (rc=$want_rc), got: ${out:-<nothing>}"
        elif [ -n "$file" ] && ! grep -qF -- "$file" <<<"$out"; then
            fail "step-0 probe ($name): expected it to report $file, got: $out"
        else
            ok
        fi
    }
    printf 'x\n' >"$trig/README.md"
    expect_trigger "an untracked non-governing file" none
    printf 'schema_version = 2\n' >"$trig/.devflow.toml"
    expect_trigger "an untracked .devflow.toml" applies .devflow.toml
    git -C "$trig" add .devflow.toml
    expect_trigger "a staged-only .devflow.toml" applies .devflow.toml
    git -C "$trig" -c user.email=t@example.invalid -c user.name=t commit -q -m policy
    # Remediation 4 case 1: a branch editing a governing file, remote named origin.
    expect_trigger "a committed .devflow.toml, remote named origin (thread 4178657188, case 1)" applies .devflow.toml
    # Case 2: the same branch with the remote renamed — still reported.
    git -C "$trig" remote rename origin upstream
    trig_remote="upstream"
    expect_trigger "the same edit with the remote renamed (thread 4178657188, case 2)" applies .devflow.toml
    # A first-listed remote on another host has the same owner/repo path,
    # but its default branch is topic HEAD. Rediscovery by path would miss
    # the committed policy edit; the validated binding must still report it.
    git -C "$trig" remote add aaa-mirror https://mirror.example/Acme/Widget.git
    git -C "$trig" update-ref refs/remotes/aaa-mirror/topic HEAD
    git -C "$trig" symbolic-ref refs/remotes/aaa-mirror/HEAD refs/remotes/aaa-mirror/topic
    if [ "$(git -C "$trig" remote | head -1)" = "aaa-mirror" ]; then ok; else fail "foreign-host mirror must be listed first"; fi
    expect_trigger "first-listed same-path foreign-host mirror does not hide a committed policy" applies .devflow.toml
    # Case 3: no resolvable merge base — the remote's default branch is an
    # unrelated history — stops indeterminate instead of reporting nothing.
    orphan="$(git -C "$trig" -c user.email=t@example.invalid -c user.name=t commit-tree -m unrelated "$(git -C "$trig" mktree </dev/null)")"
    upstream_tip="$(git -C "$trig" rev-parse refs/remotes/upstream/main)"
    git -C "$trig" update-ref refs/remotes/upstream/main "$orphan"
    expect_trigger "no resolvable merge base (thread 4178657188, case 3)" indeterminate
    git -C "$trig" update-ref refs/remotes/upstream/main "$upstream_tip"
    # Every other lookup fails closed the same way.
    trig_remote=""
    expect_trigger "no validated target remote bound" indeterminate
    trig_remote="missing-remote"
    expect_trigger "a nonexistent bound remote" indeterminate
    trig_remote="upstream"
    git -C "$trig" symbolic-ref --delete refs/remotes/upstream/HEAD
    expect_trigger "a remote with no default branch" indeterminate
    git -C "$trig" symbolic-ref refs/remotes/upstream/HEAD refs/remotes/upstream/main
    # The remaining working-tree cases, under the renamed remote.
    git -C "$trig" update-ref refs/remotes/upstream/main HEAD
    expect_trigger "the policy already on the merge base" none
    printf 'schema_version = 3\n' >"$trig/.devflow.toml"
    expect_trigger "an unstaged edit to a tracked .devflow.toml" applies .devflow.toml
    git -C "$trig" checkout -q -- .devflow.toml
    printf '// helper\n' >"$trig/ai/skills/universal/dev-flow-support/assets/tier-inputs.mjs"
    expect_trigger "an untracked tier-inputs.mjs" applies tier-inputs.mjs
fi
# Thread 4178657188: the documented probe names no literal remote.
if grep -qw 'origin' <<<"$trigger_cmd"; then
    fail "the step-0 probe hard-codes a remote name (origin)"
else
    ok
fi

echo "==> the documented resolve recipe exits 0 (integration remediation 1, thread 4176257539)"
# The exact command shape dev-flow-support § "Resolving an issue's Tier" step 3
# documents — helper, the while-read argument loop, then `resolve` with
# --taskfile-dir . run from the repository root — over the fixture policy
# (whose gate and finder targets this repository's Taskfile defines). Without
# --taskfile-dir the gate-target check is indeterminate and resolve exits 3
# whatever the issue says; the control below proves the flag is what clears it.
# Extract the documented recipe rather than maintaining another copy. Only
# policy/registry paths are replaced with source-tree fixtures; the shell control
# flow is run verbatim, with errexit disabled by the checked subshell below.
recipe_cmd="$(awk '/3\. \*\*Translate/{seen=1} seen && /```sh/{grab=1; next} grab && /```/{exit} grab{sub(/^   /, ""); print}' "$dfs_md")"
recipe_cmd="${recipe_cmd//--policy .devflow.toml/--policy \"$base_policy\"}"
recipe_registry="$fixture_dir_recipe/agent-registry.json"
recipe_cmd="${recipe_cmd//--registry agent-registry.json/--registry \"$recipe_registry\"}"
# run_recipe NAME INPUT MODE — mktemp uses the prepared fixture directory.
# node delegates to real package assets and records every resolver call.
# Extraction failure simulates a process that emits an argument then fails.
run_recipe() {
    local name="$1" input="$2" mode="$3" recipe_dir="$scratch/recipe-$1" recipe_rc=0
    mkdir -p "$recipe_dir"
    printf '%s' "$input" >"$recipe_dir/tier-input.json"
    (
        cd "$repo_root" || exit 99
        support_dir="$asset_dir"
        mktemp() { printf '%s\n' "$recipe_dir"; }
        node() {
            if [ "$1" = "$reader" ] && [ "${2:-}" = resolve ]; then
                printf 'resolve\n' >>"$recipe_dir/resolve-called"
            fi
            if [ "$mode" = extraction-failure ] && [ "$1" = -e ]; then
                printf '%s\n' --tier=apex
                return 9
            fi
            command node "$@"
        }
        eval "$recipe_cmd"
    ) >"$recipe_dir/stdout" 2>"$recipe_dir/stderr" || recipe_rc=$?
    if [ "$mode" = success ]; then
        if [ "$recipe_rc" -eq 0 ] && [ -f "$recipe_dir/resolve-called" ] &&
            node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.exit(r.roles.implementer.source === "derived" ? 0 : 1)' "$recipe_dir/resolved.json"; then
            ok
        else
            fail "documented recipe ($name): expected derived resolution, got exit $recipe_rc: $(head -3 "$recipe_dir/stderr")"
        fi
    else
        local message="input translation failed"
        [ "$mode" != extraction-failure ] || message="argument extraction failed"
        if [ "$recipe_rc" -eq 2 ] && [ ! -e "$recipe_dir/resolve-called" ] &&
            grep -qF "$message" "$recipe_dir/stderr"; then
            ok
        else
            fail "documented recipe ($name): must stop before resolve with $message, got exit $recipe_rc: $(head -3 "$recipe_dir/stderr")"
        fi
    fi
}
if [ -z "$recipe_cmd" ]; then
    fail "could not extract the tier-resolution recipe from dev-flow-support/SKILL.md"
else
    if need_fixtures; then run_recipe valid '{"owner_type":"User","labels":["risk:high","complexity:m"]}' success; fi
    run_recipe malformed-operator '{"operator":{"tier":"apex"}}' translation-failure
    run_recipe extraction-fails-after-partial-output '{"owner_type":"User","labels":["risk:high","complexity:m"]}' extraction-failure
fi
if need_fixtures; then
    control_rc=0
    node "$reader" resolve --policy "$base_policy" --registry "$fixture_dir_recipe/agent-registry.json" --json \
        --risk=high --complexity=m >/dev/null 2>&1 || control_rc=$?
    if [ "$control_rc" -eq 3 ]; then ok; else fail "control: without --taskfile-dir resolve must exit 3 (indeterminate targets), got $control_rc"; fi

fi

# Ten fixture-policy/registry/target assertions (4 classification, 5 rung,
# and 1 no-matrix case); the independent recipe failures above still run.
if need_fixtures 10; then
    echo "==> tier-inputs.mjs + devflow-policy.mjs: an ambiguous classification is indeterminate, never absent (review round 1, R1-1)"
    # Resolved WITH the fixture registry and task-target list, so cross-validation
    # is determinate and exit 3 can only come from the derived Tier.
    # expect_indeterminate NAME INPUT — exit 3, issue_tier indeterminate, and the
    # reader's own indeterminate names the derived Tier.
    expect_indeterminate() {
        local name="$1" input="$2" tr="$scratch/$RANDOM-ind-tr.json" res="$scratch/$RANDOM-ind-res.json" rc=0
        translate "$input" >"$tr"
        local -a args=()
        while IFS= read -r a; do args+=("$a"); done < <(node -e 'for (const a of JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).args) console.log(a)' "$tr")
        node "$reader" resolve --policy "$base_policy" --registry "$fixture_dir/agent-registry.json" \
            --task-targets "$fixture_dir/task-targets.json" --json ${args[@]+"${args[@]}"} >"$res" 2>/dev/null || rc=$?
        if [ "$rc" -ne 3 ]; then
            fail "$name: expected exit 3, got $rc"
            return 0
        fi
        if ! node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const ok = r.issue_tier.status === "indeterminate" && r.cross_validation.indeterminate.some((i) => i.includes("derived Tier"));
process.exit(ok ? 0 : 1);
' "$res"; then
            fail "$name: issue_tier is not indeterminate on the derived Tier: $(head -c 400 "$res")"
            return 0
        fi
        ok
    }
    expect_indeterminate "both axes conflicting" '{"owner_type":"User","labels":["risk:high","risk:low","complexity:s","complexity:xl"]}'
    expect_indeterminate "risk conflicting, complexity absent" '{"owner_type":"User","labels":["risk:high","risk:low"]}'
    expect_indeterminate "risk conflicting, complexity clean" '{"owner_type":"User","labels":["risk:high","risk:low","complexity:m"]}'
    expect_indeterminate "a mixed-validity ambiguous pin resolves through the (indeterminate) derived Tier" \
        "{\"owner_type\":\"User\",\"labels\":[\"tier:pinned\",\"tier:apex\",\"tier:APEX\",\"risk:high\",\"risk:low\"],$pin_trust}"

    echo "==> devflow-policy.mjs: with no [tier.matrix], exit 3 only when the derived rung decides (review round 2, R2-2)"
    no_matrix_policy="$scratch/no-matrix-r22.toml"
    awk '/^\[tier\.matrix\]/{skip=1; next} skip && /^\[/{skip=0} !skip' "$base_policy" >"$no_matrix_policy"
    # nm_resolve EXPECTED_RC EXPECTED_SOURCE NAME ARG... — resolve a classified
    # issue with no matrix and check the exit code and the implementer's source.
    nm_resolve() {
        local want_rc="$1" want_source="$2" name="$3" rc=0
        shift 3
        node "$reader" resolve --policy "$no_matrix_policy" --registry "$fixture_dir/agent-registry.json" \
            --task-targets "$fixture_dir/task-targets.json" --json --risk=high --complexity=m "$@" \
            >"$scratch/nm-r22.json" 2>/dev/null || rc=$?
        if [ "$rc" -ne "$want_rc" ]; then
            fail "$name: expected exit $want_rc, got $rc"
            return 0
        fi
        if node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
process.exit(r.issue_tier.status === "indeterminate" && r.roles.implementer.source === process.argv[2] ? 0 : 1);
' "$scratch/nm-r22.json" "$want_source"; then ok; else fail "$name: expected issue_tier indeterminate and implementer source $want_source"; fi
    }
    nm_resolve 3 rigor-profile "the derived rung decides: indeterminate, exit 3"
    nm_resolve 0 pinned "an honored pin decides: exit 0, issue_tier still indeterminate" \
        --pinned-tier frontier --pin-marker-trusted --pin-value-trusted
    nm_resolve 0 label "a scoped implementer label decides: exit 0" --tier-labels implementer=economy
    nm_resolve 0 rigor-profile "a chosen rigor decides: exit 0" --rigor deep --rigor-source label
    # Control: a clean classification under the same inputs resolves determinately.
    rc=0
    node "$reader" resolve --policy "$base_policy" --registry "$fixture_dir/agent-registry.json" \
        --task-targets "$fixture_dir/task-targets.json" --json --risk=high --complexity=m >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then ok; else fail "control: a clean classification must exit 0 with the fixture registry and targets, got $rc"; fi

    echo "==> devflow-policy.mjs: no [tier.matrix] means indeterminate, never a guess"
    no_matrix="$scratch/no-matrix.toml"
    awk '/^\[tier\.matrix\]/{skip=1; next} skip && /^\[/{skip=0} !skip' "$base_policy" >"$no_matrix"
    if grep -q '^\[tier\.matrix\]' "$no_matrix"; then
        fail "could not strip [tier.matrix] from the base policy fixture"
    else
        rc=0
        node "$reader" resolve --policy "$no_matrix" --json --risk=high --complexity=m >"$scratch/nm.json" 2>/dev/null || rc=$?
        if [ "$rc" -ne 3 ]; then
            fail "a classified issue under a policy with no [tier.matrix] must exit 3, got $rc"
        elif ! grep -q 'derived Tier cannot be computed' "$scratch/nm.json"; then
            fail "the indeterminate must name the derived Tier"
        else
            ok
        fi
    fi

fi

# Breadth is an operator-selected envelope, independent of rigor and tiers.
node --input-type=module - "$reader" "$base_policy" "$scratch" "$fixtures_available" <<'NODE'
import assert from 'node:assert/strict'
import { readFileSync, writeFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import { pathToFileURL } from 'node:url'
const [reader, base, scratch, available] = process.argv.slice(2)
const { resolvePolicy, resolveAbsentPolicy, decodeHistoricalPolicy } = await import(pathToFileURL(reader))
const { parseToml } = await import(new URL('./lib/toml-lite.mjs', pathToFileURL(reader)))
assert.equal(resolveAbsentPolicy().breadth.max_in_flight, 9)
assert.throws(() => resolveAbsentPolicy({ breadth: 'fleet' }), /breadth selection is unavailable/)
assert.throws(() => decodeHistoricalPolicy({}, { shape: 'v1' }, { breadth: 'fleet' }), /breadth selection is unavailable/)
if (available === '1') {
  const doc = parseToml(readFileSync(base, 'utf8'))
  const baseline = resolvePolicy(doc)
  assert.equal(baseline.breadth.max_in_flight, baseline.breadth.max_parallel_agents)
  doc.breadth.fleet = { max_agent_runs: 30, max_parallel_agents: 5, max_in_flight: 15 }
  const selected = resolvePolicy(doc, { breadth: 'fleet' })
  assert.equal(selected.rigor.level, baseline.rigor.level)
  assert.deepEqual(selected.breadth, { policy: 'fleet', max_agent_runs: 30, max_parallel_agents: 5, max_in_flight: 15, chosen_by: 'operator' })
  assert.throws(() => resolvePolicy(doc, { breadth: 'missing' }), /breadth.missing/)
  for (const value of [4, -1, 1.5, null, '15']) {
    doc.breadth.fleet.max_in_flight = value
    assert.throws(() => resolvePolicy(doc, { breadth: 'fleet' }), /max_in_flight/)
  }
  const file = `${scratch}/breadth.toml`
  writeFileSync(file, readFileSync(base, 'utf8') + '\n[breadth.fleet]\nmax_agent_runs=30\nmax_parallel_agents=5\nmax_in_flight=15\n')
  const result = spawnSync(process.execPath, [reader, 'resolve', '--policy', file, '--breadth', 'fleet'], { encoding: 'utf8' })
  assert.ok([0, 3].includes(result.status), result.stderr)
  assert.match(result.stdout, /breadth\[fleet\]:.*max_in_flight=15/)
  for (const args of [['--breadth'], ['--breadth='], ['--breadth', 'fleet', '--breadth', 'fleet']]) {
    assert.equal(spawnSync(process.execPath, [reader, 'resolve', '--policy', file, ...args]).status, 2)
  }
}
NODE
ok

echo "==> policySummary reads the policy through the reader, v2 and v3 (harmon-devkit#2268)"
if need_fixtures 3; then
    v3_policy="$fixture_dir/v3/base.toml"
    summary_check() {
        HELPER="$helper" POLICY="$1" node --input-type=module -e "
const { policySummary } = await import(process.env.HELPER);
let s;
try { s = policySummary(process.env.POLICY); } catch (e) { s = { error: e.message }; }
const check = $2;
if (!check(s)) { console.error(JSON.stringify(s)); process.exit(1); }
"
    }
    if summary_check "$run_profile_policy" '(s) => s.schema_version === 2 && s.rigors.includes("standard") && s.runs["standardize-repo"]?.strategy === "orchestrate" && Object.keys(s.profiles).length === 0' 2>"$scratch/summary.err"; then
        ok
    else
        fail "a v2 policy summary lists its levels and [run.*] profiles: $(cat "$scratch/summary.err")"
    fi
    if summary_check "$v3_policy" '(s) => s.schema_version === 3 && s.rigors.includes("standard") && !s.rigors.includes("by_risk") && s.profiles.fleet?.strategy === "orchestrate" && Object.keys(s.runs).length === 0' 2>"$scratch/summary.err"; then
        ok
    else
        fail "a v3 policy summary lists its levels (never by_risk) and [profile.*] profiles: $(cat "$scratch/summary.err")"
    fi
    by_risk_out="$(TRANSLATE_POLICY="$v3_policy" translate '{"labels":["rigor:by_risk"],"authorized_labels":["rigor:by_risk"]}' 2>&1 || true)"
    if printf '%s' "$by_risk_out" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const o=JSON.parse(s);process.exit(!o.args.includes("by_risk")&&o.warnings.some(w=>w.code==="rigor-label-unknown")?0:1)})' 2>/dev/null; then
        ok
    else
        fail "rigor:by_risk must be ignored as no rigor level on the v3 policy: $by_risk_out"
    fi
fi

echo "==> a legacy or v1 merge-base policy still translates, exactly as before (harmon-devkit#2268)"
# Step 0's first-adoption path runs this helper against the merge-base policy,
# which can be legacy or v1. Pinned to the output the pre-#2268 helper gave.
if need_fixtures 2; then
    exit_fixtures="$repo_root/ai/schemas/fixtures/exit"
    older_input='{"labels":["rigor:deep","strategy:plan"],"authorized_labels":["rigor:deep","strategy:plan"]}'
    for row in \
        'legacy|{"args":[],"warnings":[{"code":"rigor-label-unknown","message":"rigor:deep names no rigor level in the governing policy and is ignored"},{"code":"strategy-label-unknown","message":"strategy:plan names no [strategy.plan] in the governing policy and is ignored"}],"inputs":{"rigor":{"value":null,"source":"default"},"strategy":{"value":null,"source":"default"},"classification":{}}}' \
        'v1|{"args":["--rigor","deep","--rigor-source=label"],"warnings":[{"code":"strategy-label-unknown","message":"strategy:plan names no [strategy.plan] in the governing policy and is ignored"}],"inputs":{"rigor":{"value":"deep","source":"label"},"strategy":{"value":null,"source":"default"},"classification":{}}}'; do
        shape="${row%%|*}"
        want="${row#*|}"
        older_status=0
        got="$(TRANSLATE_POLICY="$exit_fixtures/shape-refusal-$shape/policy.toml" translate "$older_input" 2>&1)" || older_status=$?
        compact="$(printf '%s' "$got" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.stringify(JSON.parse(s)))}catch{console.log(s)}})')"
        if [ "$older_status" -eq 0 ] && [ "$compact" = "$want" ]; then
            ok
        else
            fail "a $shape policy must translate as before (exit $older_status): $compact"
        fi
    done
fi

echo "==> a malformed governing rigor level is still named, never downgraded (harmon-devkit#2268)"
if need_fixtures; then
    scalar_policy="$scratch/scalar-deep.toml"
    awk 'BEGIN { skip = 0; done = 0 }
        /^\[rigor\.deep\]/ { skip = 1; next }
        /^\[/ { skip = 0 }
        /^\[rigor\./ && !done { print "[rigor]"; print "deep = \"deep\""; print ""; done = 1 }
        !skip { print }' "$base_policy" >"$scalar_policy"
    scalar_out="$(TRANSLATE_POLICY="$scalar_policy" translate '{"labels":["rigor:deep"],"authorized_labels":["rigor:deep"]}' 2>&1 || true)"
    if printf '%s' "$scalar_out" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const a=JSON.parse(s).args;process.exit(a.includes("deep")&&!a.includes("light")?0:1)})' 2>/dev/null; then
        ok
    else
        fail "an authorized rigor:deep over a scalar [rigor] deep must stay deep, never light: $scalar_out"
    fi
fi

echo "==> tier-inputs.mjs: the schema v3 rigor inputs (harmon-devkit#2262)"
# They are v3-only: refused, with their own names, against any other policy
# (the base policy here is v2, or the built-in fallback in a vendored copy).
expect_usage_error_input "the start Risk against a v2 policy" '{"risk_at_start":{"value":"high"}}'
expect_usage_error_input "a confirmed decrease against a v2 policy" '{"risk_decrease_confirmed":"low"}'
expect_usage_error_input "an accepted Risk against a v2 policy" '{"risk_at_start":{"value":"low"},"risk_accepted":"high"}'
expect_usage_error_input "an orchestration rigor against a v2 policy" '{"operator":{"orchestration_rigor":"deep"}}'
v3_policy="$fixture_dir/v3/base.toml"
# expect_v3_usage_error NAME INPUT — the helper exits 2 on INPUT under the v3 policy.
expect_v3_usage_error() {
    local name="$1" input="$2" rc=0
    printf '%s' "$input" | node "$helper" --policy "$v3_policy" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 2 ]; then ok; else fail "$name: expected exit 2, got $rc"; fi
}
if need_fixtures 18; then
    TRANSLATE_POLICY="$v3_policy" expect_args "the accepted Risk rides beside the start Risk" \
        '{"risk_at_start":{"value":"low"},"risk_accepted":"critical"}' '["--risk-at-start=low","--risk-accepted=critical"]'
    TRANSLATE_POLICY="$v3_policy" expect_args "an Enterprise Managed User login is a start actor" \
        '{"risk_at_start":{"value":"low","actor":"someowner-bot_acme"}}' '["--risk-at-start=low","--risk-at-start-actor=someowner-bot_acme"]'
    TRANSLATE_POLICY="$v3_policy" expect_args "an EMU bot login is a start actor" \
        '{"risk_at_start":{"value":"low","actor":"ci_acme[bot]"}}' '["--risk-at-start=low","--risk-at-start-actor=ci_acme[bot]"]'
    expect_v3_usage_error "a malformed EMU shortcode is not a login" '{"risk_at_start":{"value":"low","actor":"owner__acme"}}'
    expect_v3_usage_error "a login cannot start with the shortcode" '{"risk_at_start":{"value":"low","actor":"_acme"}}'
    expect_v3_usage_error "an accepted Risk needs a start Risk" '{"risk_accepted":"high"}'
    expect_v3_usage_error "an accepted Risk is never unset" '{"risk_at_start":{"value":"low"},"risk_accepted":"none"}'
    TRANSLATE_POLICY="$v3_policy" expect_args "the start Risk with its setter and trust" \
        '{"owner_type":"User","labels":["risk:low"],"risk_at_start":{"value":"critical","actor":"octocat","trusted":true}}' \
        '["--risk=low","--risk-at-start=critical","--risk-at-start-actor=octocat","--risk-at-start-trusted"]'
    TRANSLATE_POLICY="$v3_policy" expect_args "an untrusted start Risk with no setter, and a confirmed decrease" \
        '{"risk_at_start":{"value":"none"},"risk_decrease_confirmed":"none"}' '["--risk-at-start=none","--risk-decrease-confirmed=none"]'
    TRANSLATE_POLICY="$v3_policy" expect_args "organization start values keep their own capitalization" \
        '{"owner_type":"Organization","fields":{"risk":"Low"},"risk_at_start":{"value":"Critical"},"risk_decrease_confirmed":"Low"}' \
        '["--risk=low","--risk-at-start=critical","--risk-decrease-confirmed=low"]'
    TRANSLATE_POLICY="$v3_policy" expect_args "the orchestration rigor rides beside the issue's" \
        '{"operator":{"rigor":"thorough","orchestration_rigor":"deep"}}' '["--rigor","thorough","--rigor-source=operator","--orchestration-rigor=deep"]'
    expect_v3_usage_error "a start Risk off the scale" '{"risk_at_start":{"value":"severe"}}'
    expect_v3_usage_error "a start Risk with an unknown key" '{"risk_at_start":{"value":"low","by":"octocat"}}'
    expect_v3_usage_error "a start actor that is not a login" '{"risk_at_start":{"value":"low","actor":"--rigor"}}'
    expect_v3_usage_error "a start trust that is not a boolean" '{"risk_at_start":{"value":"low","trusted":"yes"}}'
    expect_v3_usage_error "a confirmed decrease off the scale" '{"risk_decrease_confirmed":"lower"}'
    expect_v3_usage_error "a malformed orchestration rigor" '{"operator":{"orchestration_rigor":"Deep"}}'
    # End to end: the translation, fed to the reader, keeps a lowered Risk from
    # lowering the rigor or the effective Risk, and lists the decrease.
    e2e_args="$(TRANSLATE_POLICY="$v3_policy" translate \
        '{"owner_type":"User","labels":["risk:low"],"risk_at_start":{"value":"critical","actor":"octocat","trusted":true}}' |
        node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).args.join("\n")))')"
    e2e=()
    while IFS= read -r a; do e2e+=("$a"); done <<<"$e2e_args"
    e2e_rc=0
    e2e_out="$(node "$reader" resolve --policy "$v3_policy" "${e2e[@]}" --json 2>&1)" || e2e_rc=$?
    if [ "$e2e_rc" -eq 3 ] && printf '%s' "$e2e_out" | node -e '
let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const r=JSON.parse(s);
process.exit(r.run.rigor.value==="forensic"&&r.run.risk.effective.value==="critical"&&r.exceptions.some((e)=>e.code==="risk-decrease-ignored")?0:1)})'; then
        ok
    else
        fail "a translated lowered Risk must resolve forensic with critical governing (exit $e2e_rc): $(printf '%s' "$e2e_out" | head -5)"
    fi
fi

echo "==> the bottom rung's two spellings, micro and its deprecated alias local (harmon-devkit#2518)"
# One definition: tier-inputs.mjs must take the ladder and the alias from the
# reader. A literal ladder or bottom-rung spelling in its source is the
# second definition that could drift, so it fails here.
if grep -nE '"(micro|local)"' "$helper" >"$scratch/ladder-literals.txt"; then
    fail "tier-inputs.mjs spells a tier itself instead of importing the reader's ladder: $(head -3 "$scratch/ladder-literals.txt")"
else
    ok
fi
if need_fixtures 1; then
    alias_rc=0
    ALIAS_SCRATCH="$scratch" node --input-type=module - "$reader" "$helper" "$base_policy" "$fixture_dir/agent-registry.json" \
        "$fixture_dir/task-targets.json" >"$scratch/alias.log" 2>&1 <<'JS' || alias_rc=$?
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { pathToFileURL } from "node:url";
const [readerPath, helperPath, basePath, registryPath, targetsPath] = process.argv.slice(2);
const reader = await import(pathToFileURL(readerPath));
const helper = await import(pathToFileURL(helperPath));
const { parseToml } = await import(pathToFileURL(readerPath.replace(/devflow-policy\.mjs$/, "lib/toml-lite.mjs")));
const registry = JSON.parse(readFileSync(registryPath, "utf8"));
const results = [];
const check = (name, fn) => {
  try { fn(); results.push(`ok ${name}`); } catch (err) { results.push(`FAIL ${name}: ${err.message.split("\n")[0]}`); }
};
const LADDER = ["micro", "economy", "standard", "frontier", "apex"];
const LEGACY = ["local", "economy", "standard", "frontier", "apex"];
const baseText = readFileSync(basePath, "utf8");
const legacy = parseToml(baseText);
// The same policy declaring the canonical ladder: every tier value spelled micro.
const micro = parseToml(baseText.replace(/"local"/g, '"micro"'));
const other = (doc) => (doc.tier_order[0] === "micro" ? "local" : "micro");
const aliasWarnings = (r) => (r.warnings ?? []).filter((w) => w.code === "tier-alias");

check("the reader and tier-inputs share one ladder and alias", () => {
  assert.deepEqual([...reader.BUILTIN_TIER_ORDER], LADDER);
  assert.deepEqual([...reader.LEGACY_TIER_ORDER], LEGACY);
  assert.deepEqual([...helper.TIER_ORDER], [...reader.BUILTIN_TIER_ORDER]);
  assert.deepEqual([...helper.TIER_SPELLINGS], [...reader.BOTTOM_TIER_SPELLINGS]);
  assert.deepEqual([...reader.BOTTOM_TIER_SPELLINGS].sort(), ["local", "micro"]);
});
check("a micro policy resolves with no tier-name warning", () => {
  const r = reader.resolvePolicy(structuredClone(micro));
  assert.deepEqual(r.tier_order, LADDER);
  assert.equal(r.tier_matrix.xs.trivial, "micro");
  assert.deepEqual(aliasWarnings(r), []);
  const spelled = structuredClone(registry);
  for (const f of spelled.families) for (const m of f.models ?? []) if (m.tier === "local") m.tier = "micro";
  assert.deepEqual(reader.registryTierAliasWarnings(r, spelled), []);
});
check("a local policy resolves on its own ladder with no tier-name warning", () => {
  const r = reader.resolvePolicy(structuredClone(legacy));
  assert.deepEqual(r.tier_order, LEGACY);
  assert.equal(r.tier_matrix.xs.trivial, "local");
  assert.deepEqual(aliasWarnings(r), []);
  assert.deepEqual(reader.registryTierAliasWarnings(r, registry), []);
});
for (const [name, order] of [
  ["both spellings", ["micro", "local", "economy", "standard", "frontier", "apex"]],
  ["both spellings in five rungs", ["micro", "local", "standard", "frontier", "apex"]],
  ["local above the bottom", ["economy", "local", "standard", "frontier", "apex"]],
  ["micro above the bottom", ["economy", "standard", "micro", "frontier", "apex"]],
  ["micro on top", ["local", "economy", "standard", "frontier", "micro"]],
]) {
  check(`a tier_order with ${name} is refused naming the canonical ladder`, () => {
    const doc = structuredClone(micro);
    doc.tier_order = order;
    assert.throws(() => reader.resolvePolicy(doc), (err) => err instanceof reader.PolicyError &&
      err.message.includes("[micro, economy, standard, frontier, apex]"));
  });
}
check("a schema v3 [orchestration].tier in the other spelling resolves as the declared rung", () => {
  const v3 = parseToml(readFileSync(basePath.replace(/policy\.toml$/, "v3/base.toml"), "utf8"));
  v3.orchestration.tier = v3.tier_order[0] === "micro" ? "local" : "micro";
  const r = reader.resolveV3(v3);
  assert.equal(r.orchestration.tier.value, v3.tier_order[0]);
  assert.ok(r.warnings.some((w) => w.code === "tier-alias" && w.subject === "[orchestration].tier"));
});
for (const [label, doc] of [["micro", micro], ["local", legacy]]) {
  const bottom = doc.tier_order[0];
  const alias = other(doc);
  const named = (warnings, where) => assert.ok(
    warnings.some((w) => w.code === "tier-alias" && w.message.includes(`"${alias}"`) && w.message.includes(`"${bottom}"`) &&
      w.message.includes("renamed from \"local\" to \"micro\"")),
    `no tier-alias warning naming the rename for ${where}: ${JSON.stringify(warnings)}`);
  check(`${label} policy: a configured role tier spelled ${alias} resolves as ${bottom}`, () => {
    const d = structuredClone(doc);
    d.rigor.standard.integrator_tier = alias;
    const r = reader.resolvePolicy(d);
    assert.equal(r.roles.integrator.tier, bottom);
    named(r.warnings, "the role tier");
  });
  check(`${label} policy: a [tier.matrix] cell spelled ${alias} resolves as ${bottom}`, () => {
    const d = structuredClone(doc);
    d.tier.matrix.m.trivial = alias;
    const r = reader.resolvePolicy(d, { issueTier: { risk: "trivial", complexity: "m" } });
    assert.equal(r.tier_matrix.m.trivial, bottom);
    assert.equal(r.roles.implementer.tier, bottom);
    named(r.warnings, "the matrix cell");
  });
  check(`${label} policy: a registry model tier spelled ${alias} serves ${bottom} and is named`, () => {
    const reg = structuredClone(registry);
    for (const f of reg.families) for (const m of f.models ?? []) if (m.tier === "local" || m.tier === "micro") m.tier = alias;
    const r = reader.resolvePolicy(structuredClone(doc));
    named(reader.registryTierAliasWarnings(r, reg), "the registry model");
    const same = structuredClone(registry);
    for (const f of same.families) for (const m of f.models ?? []) if (m.tier === "local" || m.tier === "micro") m.tier = bottom;
    assert.deepEqual(reader.crossValidate(r, reg, null), reader.crossValidate(r, same, null));
    assert.deepEqual(reader.registryTierAliasWarnings(r, same), []);
  });
  check(`${label} policy: a stored tier:${alias} label is the ${bottom} stored Tier`, () => {
    const r = reader.resolvePolicy(structuredClone(doc), { issueTier: { risk: "trivial", complexity: "xs", tier: alias } });
    assert.equal(r.issue_tier.stored_tier, bottom);
    assert.equal(r.issue_tier.cache, "match");
    named(r.warnings, "the stored Tier");
  });
  check(`${label} policy: a tier:integrator:${alias} label resolves as ${bottom}`, () => {
    const r = reader.resolvePolicy(structuredClone(doc), { tierLabels: { integrator: alias } });
    assert.equal(r.roles.integrator.tier, bottom);
    assert.equal(r.roles.integrator.source, "label");
    assert.ok(!r.warnings.some((w) => w.code === "tier-unknown"));
    named(r.warnings, "the role label");
  });
  check(`${label} policy: an operator tier instruction spelled ${alias} resolves as ${bottom}`, () => {
    const r = reader.resolvePolicy(structuredClone(doc), { tierOverrides: { implementer: alias } });
    assert.equal(r.roles.implementer.tier, bottom);
    assert.equal(r.roles.implementer.source, "operator");
    named(r.warnings, "the operator instruction");
  });
  check(`${label} policy: a pinned tier:${alias} pins ${bottom}`, () => {
    const r = reader.resolvePolicy(structuredClone(doc), { pinnedTier: { tier: alias, markerTrusted: true, valueTrusted: true } });
    assert.equal(r.roles.implementer.tier, bottom);
    assert.equal(r.roles.implementer.source, "pinned");
    named(r.warnings, "the pin");
  });
  check(`${label} policy: the CLI accepts an operator instruction spelled ${alias}`, () => {
    const policyFile = `${process.env.ALIAS_SCRATCH}/${label}-policy.toml`;
    const text = label === "micro" ? baseText.replace(/"local"/g, '"micro"') : baseText;
    execFileSync("sh", ["-c", 'printf "%s" "$1" >"$2"', "sh", text, policyFile]);
    const out = JSON.parse(execFileSync("node", [readerPath, "resolve", "--policy", policyFile, "--registry", registryPath,
      "--task-targets", targetsPath, "--json", `--tier-overrides=implementer=${alias}`], { encoding: "utf8" }));
    assert.equal(out.roles.implementer.tier, bottom);
    named(out.warnings, "the CLI operator instruction");
  });
  const summary = { rigors: ["standard"], strategies: ["plan"], tier_order: [...doc.tier_order] };
  check(`${label} policy: tier:local and tier:micro are one stored Tier`, () => {
    const t = helper.tierInputs({ labels: ["tier:local", "tier:micro"], policy: summary });
    assert.deepEqual(t.args, [`--stored-tier=${bottom}`]);
    assert.ok(!t.warnings.some((w) => w.code === "stored-tier-ambiguous"));
    assert.ok(t.warnings.some((w) => w.code === "tier-alias"));
  });
  check(`${label} policy: a pin over tier:local and tier:micro is not ambiguous`, () => {
    const t = helper.tierInputs({ labels: ["tier:pinned", "tier:local", "tier:micro"], pin_provenance: { marker_trusted: true, value_trusted: true }, policy: summary });
    assert.ok(t.args.includes(`--pinned-tier=${bottom}`));
    assert.ok(!t.warnings.some((w) => w.code === "pin-ambiguous"));
  });
  check(`${label} policy: tier:<role>:local and tier:<role>:micro do not conflict`, () => {
    const labels = ["tier:integrator:local", "tier:integrator:micro"];
    const t = helper.tierInputs({ labels, authorized_labels: labels, policy: summary });
    assert.ok(t.args.includes(`--tier-labels=integrator=${bottom}`));
    assert.ok(!t.warnings.some((w) => w.code === "tier-role-label-conflict"));
  });
  check(`${label} policy: a lone tier:${alias} is read in the policy's spelling`, () => {
    const t = helper.tierInputs({ labels: [`tier:${alias}`], policy: summary });
    assert.deepEqual(t.args, [`--stored-tier=${bottom}`]);
    assert.ok(t.warnings.some((w) => w.code === "tier-alias"));
  });
  check(`${label} policy: a lone tier:${bottom} raises no alias warning`, () => {
    const t = helper.tierInputs({ labels: [`tier:${bottom}`], policy: summary });
    assert.deepEqual(t.args, [`--stored-tier=${bottom}`]);
    assert.deepEqual(t.warnings, []);
  });
  check(`${label} policy: policySummary reports the declared ladder`, () => {
    assert.deepEqual(reader.policyCatalog(doc).tier_order, [...doc.tier_order]);
  });
}
console.log(results.join("\n"));
JS
    # One counted case, so a vendored copy's single skip above keeps the
    # source-tree and vendored totals equal (scripts/test-skills.sh).
    if [ "$alias_rc" -eq 0 ] && grep -q '^ok ' "$scratch/alias.log" && ! grep -q '^FAIL ' "$scratch/alias.log"; then
        ok
    else
        fail "the bottom-rung alias cases failed (exit $alias_rc): $(grep -v '^ok ' "$scratch/alias.log" | head -10)"
    fi
fi

if [ "$skipped" -gt 0 ]; then
    echo "skipped: $skipped case(s) need source-tree fixtures (ai/schemas/fixtures/devflow-conformance), absent in this copy"
fi

if [ "$failures" -ne 0 ]; then
    echo "test-tier-inputs: $failures failure(s), $pass passed" >&2
    exit 1
fi
echo "  ✓ tier-inputs: $pass case(s) passed"
