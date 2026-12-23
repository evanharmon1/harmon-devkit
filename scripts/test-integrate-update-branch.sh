#!/usr/bin/env bash
# Hermetic behavioural tests for the integration stage's guarded server-side
# catch-up (ai/skills/universal/integrate/assets/update-branch.sh,
# harmon-devkit#1360).
#
# gh is stubbed on PATH and every call is logged, so each fixture asserts the
# exit code, what was printed, and what was (or was not) sent to GitHub: the
# helper's whole point is that it sends one PUT, in merge mode, guarded by the
# captured head — and nothing when a precondition fails.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
helper="${repo_root}/ai/skills/universal/integrate/assets/update-branch.sh"
skill_md="${repo_root}/ai/skills/universal/integrate/SKILL.md"
test_tmp="$(mktemp -d -t integrate-update-branch-test-XXXXXX)"
trap 'rm -rf "$test_tmp"' EXIT

bin_dir="${test_tmp}/bin"
fixtures="${test_tmp}/fixtures"
log="${test_tmp}/gh.log"
mkdir -p "$bin_dir"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "FAIL: $*" >&2
    exit 1
}

head_sha=1111111111111111111111111111111111111111
base_oid=2222222222222222222222222222222222222222
new_sha=3333333333333333333333333333333333333333
other_sha=4444444444444444444444444444444444444444
# The PR's baseRefOid, deliberately stale: GitHub keeps it at the base of the
# last head update, so the helper must read the tip from refs/heads/<base>.
stale_base_oid=5555555555555555555555555555555555555555
advanced_sha=6666666666666666666666666666666666666666

# The stub serves `pr view` from pr-<n>.json for the n-th read (falling back to
# the highest-numbered fixture at or below n), the PUT from put-out/put-err/
# put-exit, and the commit GET from commit.json.
cat >"${bin_dir}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$GH_LOG"
if [ "${1:-}" = pr ] && [ "${2:-}" = view ]; then
    [ ! -f "$GH_FIXTURES/pr-view-exit" ] || exit "$(cat "$GH_FIXTURES/pr-view-exit")"
    count=0
    [ ! -f "$GH_FIXTURES/pr-count" ] || count="$(cat "$GH_FIXTURES/pr-count")"
    if [[ " $* " == *"number,state,isDraft,isCrossRepository,headRefName,headRefOid,labels"* ]]; then
        n=$count
        [ "$n" -ge 1 ] || n=1
        while [ "$n" -gt 1 ] && [ ! -f "$GH_FIXTURES/pr-$n.json" ]; do
            n=$((n - 1))
        done
        jq -c '{number:7,isCrossRepository:false,headRefName:"feat",labels:[]} + .' "$GH_FIXTURES/pr-$n.json"
        exit 0
    fi
    count=$((count + 1))
    printf '%s\n' "$count" >"$GH_FIXTURES/pr-count"
    # A slow read after the first: exec, so the helper's timeout signals the
    # sleep itself and no orphan holds the command substitution's pipe open.
    if [ "$count" -ge 2 ] && [ -f "$GH_FIXTURES/pr-slow" ]; then
        exec sleep "$(cat "$GH_FIXTURES/pr-slow")"
    fi
    n=$count
    while [ "$n" -gt 1 ] && [ ! -f "$GH_FIXTURES/pr-$n.json" ]; do
        n=$((n - 1))
    done
    cat "$GH_FIXTURES/pr-$n.json"
    exit 0
fi
if [ "${1:-}" = api ] && [ "${2:-}" = --method ] && [ "${3:-}" = PUT ]; then
    [ ! -f "$GH_FIXTURES/put-out" ] || cat "$GH_FIXTURES/put-out"
    [ ! -f "$GH_FIXTURES/put-err" ] || cat "$GH_FIXTURES/put-err" >&2
    exit "$(cat "$GH_FIXTURES/put-exit" 2>/dev/null || echo 0)"
fi
if [ "${1:-}" = api ] && [ "${2:-}" = --method ] && [ "${3:-}" = GET ]; then
    case "${4:-}" in
    */git/ref/heads/*)
        # ref.json for the first read of the branch tip, ref-2.json (when
        # present) for later ones.
        [ ! -f "$GH_FIXTURES/ref-exit" ] || exit "$(cat "$GH_FIXTURES/ref-exit")"
        reads=0
        [ ! -f "$GH_FIXTURES/ref-count" ] || reads="$(cat "$GH_FIXTURES/ref-count")"
        reads=$((reads + 1))
        printf '%s\n' "$reads" >"$GH_FIXTURES/ref-count"
        if [ "$reads" -ge 2 ] && [ -f "$GH_FIXTURES/ref-2.json" ]; then
            cat "$GH_FIXTURES/ref-2.json"
        else
            cat "$GH_FIXTURES/ref.json"
        fi
        ;;
    */compare/*)
        # compare-<from>...<to>.json; an unscripted comparison fails.
        f="$GH_FIXTURES/compare-${4##*/compare/}.json"
        [ -f "$f" ] || exit 1
        cat "$f"
        ;;
    *)
        [ -f "$GH_FIXTURES/commit.json" ] || exit 1
        cat "$GH_FIXTURES/commit.json"
        ;;
    esac
    exit 0
fi
if [ "${1:-}" = issue ] && [ "${2:-}" = view ]; then
    printf '{"state":"OPEN","labels":[],"assignees":[],"closedByPullRequestsReferences":[]}\n'
    exit 0
fi
if [ "${1:-}" = pr ] && [ "${2:-}" = list ]; then
    printf '[]\n'
    exit 0
fi
if [ "${1:-}" = label ] && [ "${2:-}" = list ]; then
    printf '[{"name":"merge-ready"}]\n'
    exit 0
fi
exit 90
STUB
chmod +x "${bin_dir}/gh"

pr_json() {
    # $1 head, $2 baseRefName, $3 state (default OPEN), $4 isDraft (default true)
    jq -cn --arg h "$1" --arg b "$2" --arg o "$stale_base_oid" --arg s "${3:-OPEN}" \
        --argjson d "${4:-true}" \
        '{state:$s,isDraft:$d,isCrossRepository:false,headRefOid:$h,baseRefName:$b,baseRefOid:$o}'
}

commit_json() {
    # $1 first parent, $2 second parent, $3 committer name, $4 verified
    jq -cn --arg p1 "$1" --arg p2 "$2" --arg n "$3" --argjson v "$4" \
        '{sha:"x",parents:[{sha:$p1},{sha:$p2}],
          commit:{committer:{name:$n,email:"noreply@github.com"},
                  verification:{verified:$v,reason:(if $v then "valid" else "unsigned" end)}}}'
}

reset() {
    rm -rf "$fixtures"
    mkdir -p "$fixtures"
    : >"$log"
    pr_json "$head_sha" main >"${fixtures}/pr-1.json"
    pr_json "$new_sha" main >"${fixtures}/pr-2.json"
    printf '%s\n' '{"message":"Updating pull request branch.","url":"https://github.com/o/r/pull/7"}' >"${fixtures}/put-out"
    commit_json "$head_sha" "$base_oid" GitHub true >"${fixtures}/commit.json"
    ref_json "$base_oid" >"${fixtures}/ref.json"
}

ref_json() {
    jq -cn --arg s "$1" '{ref:"refs/heads/main",object:{sha:$s,type:"commit"}}'
}

compare_json() {
    # $1 from, $2 to, $3 status
    jq -cn --arg s "$3" '{status:$s}' >"${fixtures}/compare-${1}...${2}.json"
}

run_helper() {
    rc=0
    out="$(PATH="${bin_dir}:$PATH" GH_LOG="$log" GH_FIXTURES="$fixtures" \
        "$helper" "$@" 2>"${test_tmp}/stderr")" || rc=$?
    err="$(cat "${test_tmp}/stderr")"
}

run_default() {
    # Success-path fixtures need enough budget for the recording gh process
    # under parallel suite load. Explicit zero-wait coverage stays below.
    run_helper --repo o/r --pr 7 --head "$head_sha" --base main --wait 30 --interval 0 "$@"
}

expect() {
    # $1 label, $2 expected rc, $3 stderr substring (or "")
    [ "$rc" -eq "$2" ] || fail "$1: expected rc $2, got $rc (stdout: $out; stderr: $err)"
    [ -z "$3" ] || case "$err" in
    *"$3"*) ;;
    *) fail "$1: stderr lacks '$3': $err" ;;
    esac
    return 0
}

no_put() {
    ! grep -q -- '--method PUT' "$log" || fail "$1: a PUT was sent: $(cat "$log")"
}

checker_json() {
    jq -cn --arg h "$head_sha" --argjson verdict "$1" \
        '{version:2,repo:"o/r",pr:7,head:$h,phase:"attached",
          last_reviewed_head:$h,last_reviewed_verdict:$verdict}'
}

echo "==> an unsettled cycle refuses catch-up before any GitHub call"
for verdict in null '"findings"' '"pending"'; do
    reset
    checker_json "$verdict" >"${fixtures}/state.json"
    run_default --state "${fixtures}/state.json"
    expect "unsettled ($verdict)" 17 "run a final checker check first"
    [ -z "$out" ] || fail "unsettled cycle printed a head"
    [ ! -s "$log" ] || fail "unsettled cycle reached gh: $(cat "$log")"
done

echo "==> final check recording clean permits the same catch-up"
reset
checker_json '"findings"' >"${fixtures}/state.json"
run_default --state "${fixtures}/state.json"
expect "before final check" 17 "unsettled-cycle"
checker_json '"clean"' >"${fixtures}/state.json"
run_default --state "${fixtures}/state.json"
expect "after final check" 0 ""
[ "$out" = "$new_sha" ] || fail "settled cycle printed '$out'"
[ "$(grep -c -- '--method PUT' "$log")" -eq 1 ] || fail "settled cycle did not send exactly one PUT"

echo "==> absent state permits catch-up with no open cycle"
reset
run_default --state "${fixtures}/absent.json"
expect "no open cycle" 0 "guard found no cycle state"
[ "$out" = "$new_sha" ] || fail "no open cycle printed '$out'"

echo "==> superseded cycle state does not block reconciliation of a new head"
for verdict in '"clean"' '"findings"' null; do
    reset
    checker_json "$verdict" | jq -c --arg old "$other_sha" \
        '.head = $old | .last_reviewed_head = $old' >"${fixtures}/state.json"
    run_default --state "${fixtures}/state.json"
    expect "superseded cycle ($verdict)" 0 ""
    [ "$out" = "$new_sha" ] || fail "superseded cycle printed '$out'"
done

echo "==> invalid, foreign, reserved and stale verdict markers fail closed"
for filter in \
    '.repo = "other/repo"' '.pr = 8' \
    '.phase = "reserved"' '.phase = null' \
    '.last_reviewed_head = "'"$other_sha"'"' \
    'del(.last_reviewed_head)' \
    '.version = 99' '.version = "2"' 'del(.version)' \
    'null' '{}'; do
    reset
    checker_json '"clean"' | jq -c "$filter" >"${fixtures}/state.json"
    run_default --state "${fixtures}/state.json"
    expect "invalid state ($filter)" 17 "unsettled-cycle"
    [ ! -s "$log" ] || fail "invalid state reached gh: $(cat "$log")"
done
for content in '' '{broken' '{"repo":"o/r"} {"repo":"o/r"}'; do
    reset
    printf '%s\n' "$content" >"${fixtures}/state.json"
    run_default --state "${fixtures}/state.json"
    expect "unreadable state ($content)" 17 "unsettled-cycle"
    [ ! -s "$log" ] || fail "unreadable state reached gh: $(cat "$log")"
done
reset
ln -s "${fixtures}/missing.json" "${fixtures}/state.json"
run_default --state "${fixtures}/state.json"
expect "dangling state symlink" 17 "unsettled-cycle"
no_put "dangling state symlink"

echo "==> a clean carried cycle permits another catch-up on its attested head"
reset
checker_json '"clean"' | jq -c --arg old "$other_sha" --arg current "$head_sha" \
    '.head = $old | .last_reviewed_head = $old | .carry = {attests_head:$current}' \
    >"${fixtures}/state.json"
run_default --state "${fixtures}/state.json"
expect "clean carried cycle" 0 ""
[ "$out" = "$new_sha" ] || fail "clean carried cycle printed '$out'"

echo "==> a terminal cycle without a receipt refuses catch-up before any write"
reset
checker_json '"clean"' | jq '.run_id="run-test" | .charged_cycles=1 | .exempt_cycles=0 | .attempt=1 | .trigger_comment_id="200"' >"${fixtures}/state.json"
record_dir="${fixtures}/record"
mkdir -p "$record_dir/passes"
printf '%s\n' '{"run_id":"run-test","pr_bindings":[{"number":7,"url":"https://github.com/o/r/pull/7"}],"receipts":[]}' >"$record_dir/run.json"
run_default --state "${fixtures}/state.json" --record "$record_dir"
expect "terminal unreceipted cycle" 17 "integration-receipt-required"
no_put "terminal unreceipted cycle"
# A clean admitted observation supplies the missing cycle. Each component
# of its identity must match the current cycle.
jq -n --arg h "$head_sha" '{run:{run_id:"run-test"},role:"integrator",status:"completed",head:$h,
  payload:{verdict:"clean",codex_cycle:{head:$h,cycle:1,attempt:1,trigger_comment_id:"200",exit_code:0}}}' >"${fixtures}/clean-pass.json"
jq '.receipts=[{kind:"pass",file:"integration-r1-integrator"}]' "$record_dir/run.json" >"$record_dir/run.next"
mv "$record_dir/run.next" "$record_dir/run.json"
for filter in \
    '.payload.verdict = "findings"' '.payload.codex_cycle.exit_code = 10' \
    '.payload.codex_cycle.cycle = 2' '.payload.codex_cycle.attempt = 2' \
    '.payload.codex_cycle.trigger_comment_id = "201"' '.payload.codex_cycle.head = $other'; do
    jq --arg other "$other_sha" "$filter" "${fixtures}/clean-pass.json" >"$record_dir/passes/integration-r1-integrator.json"
    run_default --state "${fixtures}/state.json" --record "$record_dir"
    case "$filter" in
    *verdict* | *exit_code*) reason=integration-clean-receipt-required ;;
    *) reason=integration-receipt-required ;;
    esac
    expect "receipt mismatch ($filter)" 17 "update-branch: $reason:"
    [ ! -s "$log" ] || fail "receipt mismatch ($filter) reached GitHub"
done
cp "${fixtures}/clean-pass.json" "$record_dir/passes/integration-r1-integrator.json"
run_default --state "${fixtures}/state.json" --record "$record_dir"
expect "terminal receipted cycle" 0 ""

echo "==> a foreign-run Codex state requires a strictly valid previous owner record"
reset
checker_json '"clean"' | jq '.run_id="run-previous" | .charged_cycles=1 | .exempt_cycles=0 | .attempt=1 | .trigger_comment_id="200"' >"${fixtures}/state.json"
foreign_runs="${fixtures}/foreign-common/dev-flow-v2/runs"
record_dir="$foreign_runs/run-current"
mkdir -p "$record_dir" "$foreign_runs/run-previous"
printf '%s\n' '{"run_id":"run-current","pr_bindings":[{"number":7,"url":"https://github.com/o/r/pull/7"}],"receipts":[]}' >"$record_dir/run.json"
printf '%s\n' '{}' >"$foreign_runs/run-previous/run.json"
run_default --state "${fixtures}/state.json" --record "$record_dir"
expect "foreign-run invalid owner record" 17 "previous run record failed strict validation"
no_put "foreign-run invalid owner record"

echo "==> an unsettled carry for the captured head refuses catch-up"
reset
checker_json '"findings"' | jq -c --arg old "$other_sha" --arg current "$head_sha" \
    '.head = $old | .last_reviewed_head = $old | .carry = {attests_head:$current}' \
    >"${fixtures}/state.json"
run_default --state "${fixtures}/state.json"
expect "unsettled carried cycle" 17 "unsettled-cycle"
no_put "unsettled carried cycle"

echo "==> every repeated state is guarded, regardless of argument order"
for order in first last; do
    reset
    checker_json '"clean"' >"${fixtures}/clean.json"
    checker_json '"findings"' >"${fixtures}/unsettled.json"
    if [ "$order" = first ]; then
        run_default --state "${fixtures}/unsettled.json" --state "${fixtures}/clean.json"
    else
        run_default --state "${fixtures}/clean.json" --state "${fixtures}/unsettled.json"
    fi
    expect "repeated states ($order)" 17 "unsettled-cycle"
    [ ! -s "$log" ] || fail "repeated states reached gh: $(cat "$log")"
done
reset
checker_json '"clean"' >"${fixtures}/clean.json"
checker_json '"clean"' >"${fixtures}/another-clean.json"
run_default --state "${fixtures}/clean.json" --state "${fixtures}/another-clean.json"
expect "two clean finder states" 0 ""
[ "$out" = "$new_sha" ] || fail "two clean finder states printed '$out'"

echo "==> checker-supported versions and quota metadata remain allowed"
for version in 1 2; do
    reset
    checker_json '"clean"' | jq -c --argjson version "$version" \
        '.version = $version | .quota_exhausted_at = "2026-10-13T01:00:00Z"' \
        >"${fixtures}/state.json"
    run_default --state "${fixtures}/state.json"
    expect "supported version $version, quota metadata" 0 ""
    [ "$out" = "$new_sha" ] || fail "supported version printed '$out'"
done
reset
checker_json '"findings"' | jq -c --arg old "$other_sha" \
    '.head = $old | .last_reviewed_head = $old | .version = 99' >"${fixtures}/state.json"
run_default --state "${fixtures}/state.json"
expect "unsupported superseded state" 17 "unsettled-cycle"
no_put "unsupported superseded state"

# ---- required vs advisory finders (harmon-devkit#1887) ----------------------
# The run record's resolved policy, never the caller or a candidate branch,
# decides which states gate. These fixtures reproduce harmon-init#1946: a
# clean required Codex cycle beside incomplete non-gating reviewers.
policy_json() {
    # $1 integration cap (default 6); $2 extra jq filter (default identity)
    jq -cn --argjson cap "${1:-6}" '{rounds:{integration:$cap},
      stages:{integration:{finders:["codex-cloud","claude","greptile"],
        finder:[{id:"codex-cloud",gates:true,carry:"identity"},
                {id:"claude",budget:2,gates:false,carry:"identity"},
                {id:"greptile",budget:1,gates:false,carry:"identity"}]}}}' |
        jq -c "${2:-.}"
}

finder_record() {
    # $1 integration cap; $2 policy filter; $3 run.json filter; $4 Codex pass payload
    record_dir="${fixtures}/record"
    mkdir -p "$record_dir/passes"
    jq -cn '{run_id:"run-test",pr_bindings:[{number:7,url:"https://github.com/o/r/pull/7"}],receipts:[]}' |
        jq -c "${3:-.}" >"$record_dir/run.json"
    policy_json "${1:-6}" "${2:-.}" >"$record_dir/policy.json"
    # The required Codex cycle is terminal at the captured head, so the
    # receipt guard owes it an admitted integrator pass.
    local pass_payload=${4:-'{"verdict":"clean","codex_cycle":{"head":$h,"cycle":1,"attempt":1,"trigger_comment_id":"200","exit_code":0}}'}
    receipt_pass 1 "$pass_payload"
}

receipt_pass() {
    # $1 integration round, $2 jq payload (with $h the captured head)
    jq -n --arg h "$head_sha" "{run:{run_id:\"run-test\"},role:\"integrator\",status:\"completed\",head:\$h,
      payload:$2}" >"$record_dir/passes/integration-r$1-integrator.json"
    jq --arg f "integration-r$1-integrator" '.receipts += [{kind:"pass",file:$f}]' "$record_dir/run.json" >"$record_dir/run.next"
    mv "$record_dir/run.next" "$record_dir/run.json"
}

run_owned='.run_id = "run-test" | .charged_cycles = (.charged_cycles // 1) | .exempt_cycles = 0 | .attempt = (.attempt // 1) | .trigger_comment_id = (.trigger_comment_id // "200")'

echo "==> receipt scope follows the captured head in record mode"
reset
finder_record 6 . . '{verdict:"findings",codex_cycle:{head:$h,cycle:1,attempt:1,trigger_comment_id:"200",exit_code:10}}'
jq --arg old "$other_sha" '.head = $old | .payload.codex_cycle.head = $old' \
    "$record_dir/passes/integration-r1-integrator.json" >"${fixtures}/origin-pass.json"
mv "${fixtures}/origin-pass.json" "$record_dir/passes/integration-r1-integrator.json"
checker_json '"findings"' | jq -c --arg old "$other_sha" \
    "$run_owned | .head = \$old | .last_reviewed_head = \$old" >"${fixtures}/codex.json"
run_default --state "${fixtures}/codex.json" --record "$record_dir"
expect "remediation head before its first cycle" 0 ""
[ "$out" = "$new_sha" ] && [ "$(grep -c -- '--method PUT' "$log")" -eq 1 ] ||
    fail "the old findings receipt did not permit the remediation head's catch-up"

# A second catch-up needs clean evidence for the captured head. Exercise both
# ways the checker state can name it, including a carry left over from a
# previously attested head while the captured head is again the origin.
for captured in attested origin; do
    reset
    finder_record
    run_state_filter='.carry = {attests_head:$other}'
    if [ "$captured" = attested ]; then
        run_state_filter='.head = $other | .last_reviewed_head = $other | .carry = {attests_head:$h}'
    fi
    checker_json '"clean"' |
        jq -c --arg other "$other_sha" --arg h "$head_sha" "$run_owned | $run_state_filter" >"${fixtures}/codex.json"
    jq --arg other "$other_sha" '.head = $other | .payload.codex_cycle.head = $other' \
        "$record_dir/passes/integration-r1-integrator.json" >"${fixtures}/other-pass.json"
    mv "${fixtures}/other-pass.json" "$record_dir/passes/integration-r1-integrator.json"
    run_default --state "${fixtures}/codex.json" --record "$record_dir"
    expect "$captured head with only other-head receipt" 17 "integration-receipt-required"
    [ ! -s "$log" ] || fail "other-head receipt for $captured let catch-up contact GitHub"
    receipt_pass 2 '{verdict:"findings",codex_cycle:{head:$h,cycle:1,attempt:1,trigger_comment_id:"200",exit_code:10}}'
    run_default --state "${fixtures}/codex.json" --record "$record_dir"
    expect "$captured head with only findings receipt" 17 "integration-clean-receipt-required"
    [ ! -s "$log" ] || fail "findings receipt for $captured let catch-up contact GitHub"
    receipt_pass 3 '{verdict:"clean",codex_cycle:{head:$h,cycle:1,attempt:1,trigger_comment_id:"200",exit_code:0}}'
    run_default --state "${fixtures}/codex.json" --record "$record_dir"
    expect "$captured head with clean receipt" 0 ""
    [ "$out" = "$new_sha" ] && [ "$(grep -c -- '--method PUT' "$log")" -eq 1 ] ||
        fail "the exact receipt did not permit the $captured head's catch-up"
done

finder_state() {
    # $1 slug, $2 verdict JSON, $3 phase (default attached), $4 extra filter
    checker_json "$2" | jq -c --arg s "$1" --arg p "${3:-attached}" \
        '.finder = {slug:$s} | .phase = $p' | jq -c "${4:-.}" | jq -c "$run_owned"
}

mixed_states() {
    # Clean required Codex (legacy finder-null form) beside two advisory
    # cycles in the one leavable shape a non-Codex finder can hold: a
    # usage-limit answer with no verdict, which the checker reserves afresh
    # without a cycle receipt. A released state is used only for Codex (the
    # integration cap 0 and end-to-end cases): the checker's `release` accepts
    # only an untriggered Codex reservation, so a released Greptile or Claude
    # state cannot exist. A cycle with findings for its own head is not
    # leavable (harmon-devkit#1944) and is exercised as a refusal below.
    checker_json '"clean"' | jq -c "$run_owned" >"${fixtures}/codex.json"
    finder_state claude null attached \
        '.quota_exhausted_at = "2026-11-04T01:00:00Z" | .charged_cycles = 1' >"${fixtures}/claude.json"
    finder_state greptile null attached \
        '.quota_exhausted_at = "2026-11-04T02:00:00Z" | .charged_cycles = 1' >"${fixtures}/greptile.json"
}

refusal_names_only_supported_commands() {
    # $1 label. The advisory-cycle-open refusal for a non-Codex finder states
    # the invariant only: it names no checker subcommand, since the recovery
    # commands (`release` in particular) exist for Codex alone. The state path
    # is stripped first so a temp-dir name cannot match.
    refusal="$(grep -F 'advisory-cycle-open' <<<"$err")" ||
        fail "$1: no advisory-cycle-open refusal: $err"
    refusal="${refusal//"$fixtures"/}"
    case "$refusal" in
    *"advisory-cycle-open: codex-cloud "*) fail "$1: expected a non-Codex refusal: $refusal" ;;
    esac
    ! grep -Eqw 'check|release|attach|reserve|settle|carry' <<<"$refusal" ||
        fail "$1: refusal for a non-Codex finder names a checker subcommand: $refusal"
    case "$refusal" in
    *"reached its own finder's terminal completion signal"*"settled through that finder's documented path"*) ;;
    *) fail "$1: refusal does not state the catch-up invariant: $refusal" ;;
    esac
}

open_states() {
    # harmon-init#1946 as observed: claude reserved again after a quota
    # refusal, greptile reserved with its one budgeted request spent. Neither
    # is terminal, so a head move would strand both.
    checker_json '"clean"' | jq -c "$run_owned" >"${fixtures}/codex.json"
    finder_state claude null reserved \
        '.quota_exhausted_at = "2026-11-04T01:00:00Z" | .charged_cycles = 1' >"${fixtures}/claude.json"
    finder_state greptile null reserved '.charged_cycles = 1 | .attempt = 2' >"${fixtures}/greptile.json"
}

state_sums() {
    cksum "${fixtures}/codex.json" "${fixtures}/claude.json" "${fixtures}/greptile.json"
}

mixed_args=()
set_mixed_args() {
    mixed_args=(--state "${fixtures}/codex.json" --state "${fixtures}/claude.json"
        --state "${fixtures}/greptile.json")
}

echo "==> a terminal advisory cycle beside a clean required one permits catch-up"
reset
finder_record
mixed_states
set_mixed_args
before_sums="$(state_sums)"
run_default "${mixed_args[@]}" --record "$record_dir"
expect "mixed required/advisory" 0 "advisory-unsettled: claude"
expect "mixed required/advisory" 0 "usage limit answered"
expect "mixed required/advisory" 0 "advisory-unsettled: greptile"
expect "mixed required/advisory" 0 "not a completed clean review"
expect "mixed required/advisory" 0 "stops at head-changed"
case "$err" in
*"stay observed"*) fail "the relaxation still claims the cycle stays observed: $err" ;;
esac
[ "$out" = "$new_sha" ] || fail "mixed required/advisory printed '$out'"
[ "$(grep -c -- '--method PUT' "$log")" -eq 1 ] || fail "mixed required/advisory did not send exactly one PUT"
grep -q -- "expected_head_sha=${head_sha}" "$log" || fail "mixed catch-up lost expected_head_sha: $(cat "$log")"
# Nothing about an advisory cycle is rewritten: request history, budget
# spend, quota marker and phase stay exactly as the checker left them.
[ "$(state_sums)" = "$before_sums" ] || fail "the helper rewrote a checker state"

echo "==> a terminal advisory findings cycle refuses catch-up with no GitHub write"
# The checker's reserve owes a terminal cycle with a verdict for its own head
# a receipt before reserving the finder afresh, and the integrator keeps
# non-gating activity out of finder_cycles and codex_cycle, so the head move
# would strand it until a non-gating cycle can be receipted (#1944).
reset
finder_record
mixed_states
finder_state greptile '"findings"' attached '.charged_cycles = 1' >"${fixtures}/greptile.json"
set_mixed_args
before_sums="$(state_sums)"
run_default "${mixed_args[@]}" --record "$record_dir"
expect "advisory findings" 17 "advisory-cycle-open: greptile"
expect "advisory findings" 17 "until a non-gating cycle can be receipted (harmon-devkit#1944)"
refusal_names_only_supported_commands "advisory findings"
[ -z "$out" ] || fail "advisory findings printed a head"
[ ! -s "$log" ] || fail "advisory findings reached gh: $(cat "$log")"
[ "$(state_sums)" = "$before_sums" ] || fail "advisory findings rewrote a checker state"

echo "==> a required finder's terminal cycle without a receipt still refuses"
reset
mixed_states
finder_record
jq '.receipts = []' "$record_dir/run.json" >"$record_dir/run.next"
mv "$record_dir/run.next" "$record_dir/run.json"
set_mixed_args
run_default "${mixed_args[@]}" --record "$record_dir"
expect "unreceipted required cycle" 17 "integration-receipt-required"
expect "unreceipted required cycle" 17 "codex-cloud cycle 1"
[ -z "$out" ] || fail "unreceipted required cycle printed a head"
[ ! -s "$log" ] || fail "unreceipted required cycle reached gh: $(cat "$log")"

echo "==> a non-terminal advisory cycle refuses catch-up with no GitHub write"
# challenge-r1-codex-adversarial-1: after a head move the checker's check
# stops at head-changed before reading evidence, attach refuses the moved
# head, and a reserved state blocks the finder's next reservation. A pending
# or reserved advisory cycle would be stranded, so the catch-up waits for it.
for case_name in observed reserved reserved-quota awaiting-answer stale-verdict; do
    reset
    finder_record
    # Each case is the terminal mixed set with one advisory cycle reopened,
    # except `observed`, which is harmon-init#1946's two reserved cycles.
    case "$case_name" in
    observed) open_states ;;
    reserved)
        mixed_states
        finder_state greptile null reserved >"${fixtures}/greptile.json"
        ;;
    reserved-quota)
        mixed_states
        finder_state claude null reserved '.quota_exhausted_at = "2026-11-04T01:00:00Z"' >"${fixtures}/claude.json"
        ;;
    awaiting-answer)
        mixed_states
        finder_state greptile null attached >"${fixtures}/greptile.json"
        ;;
    stale-verdict)
        mixed_states
        finder_state greptile '"findings"' attached \
            ".last_reviewed_head = \"${other_sha}\"" >"${fixtures}/greptile.json"
        ;;
    esac
    set_mixed_args
    before_sums="$(state_sums)"
    run_default "${mixed_args[@]}" --record "$record_dir"
    expect "open advisory ($case_name)" 17 "advisory-cycle-open"
    expect "open advisory ($case_name)" 17 "No GitHub write was made"
    # challenge-r2-codex-adversarial-1: every refusal here is for claude or
    # greptile, for which the checker has no `release`; the recovery is the
    # invariant, never a Codex-only command.
    refusal_names_only_supported_commands "open advisory ($case_name)"
    [ -z "$out" ] || fail "open advisory ($case_name) printed a head"
    [ ! -s "$log" ] || fail "open advisory ($case_name) reached gh: $(cat "$log")"
    [ "$(state_sums)" = "$before_sums" ] || fail "open advisory ($case_name) rewrote a checker state"
done

echo "==> a required finder's guard is unchanged by the advisory refusal"
# A reserved or unanswered required cycle still refuses as unsettled-cycle,
# never as an advisory refusal, and before any GitHub call.
for phase in reserved attached; do
    reset
    finder_record
    mixed_states
    finder_state codex-cloud null "$phase" >"${fixtures}/codex.json"
    set_mixed_args
    run_default "${mixed_args[@]}" --record "$record_dir"
    expect "required $phase" 17 "unsettled-cycle"
    case "$err" in
    *advisory-cycle-open*) fail "required $phase was reported as advisory: $err" ;;
    esac
    [ ! -s "$log" ] || fail "required $phase reached gh: $(cat "$log")"
done

echo "==> after a permitted catch-up the checker accepts the left-behind advisory state for a fresh reservation"
# End to end against the real checker: it proves only that the terminal
# advisory state a relaxed catch-up leaves behind is one `reserve` accepts
# for a fresh reservation on the new head, or the relaxation would strand the
# finder after all. The reservation itself is the legacy Codex-shaped one
# (no `--finder`); it does not exercise per-finder registry plumbing. The
# checker runs from a seeded fixture
# checkout (its asset-freshness probe needs a full, non-shallow history whose
# HEAD is the PR base) with a stub gh answering only what reserve reads.
checker_src="${repo_root}/ai/skills/universal/integrate/assets"
checker_repo="${test_tmp}/checker-repo"
checker_assets="${checker_repo}/ai/skills/universal/integrate/assets"
checker_support="${checker_repo}/ai/skills/universal/dev-flow-support/assets"
checker_orchestrate="${checker_repo}/ai/skills/universal/orchestrate/assets"
mkdir -p "$checker_assets" "$(dirname "$checker_support")" "$(dirname "$checker_orchestrate")"
for asset in update-branch.sh check-codex-cloud-review.sh asset-freshness.sh gh-write-broker.sh trusted-registry.sh; do
    cp "${checker_src}/${asset}" "${checker_assets}/${asset}"
done
# The public writer and its activation monitor check asset freshness from
# their own checkout. Run the copied production assets against the fixture base.
cp -R "${repo_root}/ai/skills/universal/dev-flow-support/assets" "$checker_support"
cp -R "${repo_root}/ai/skills/universal/orchestrate/assets" "$checker_orchestrate"
git init -q "$checker_repo"
git -C "$checker_repo" config user.name "Update Branch Test"
git -C "$checker_repo" config user.email "update-branch-test@example.invalid"
jq '.trusted_orchestrator_actor_ids = [42]' "$repo_root/agent-registry.json" >"$checker_repo/agent-registry.json"
git -C "$checker_repo" add ai agent-registry.json
git -C "$checker_repo" -c commit.gpgsign=false -c core.hooksPath=/dev/null \
    commit -q -m "test: seed checker assets"
checker_base="$(git -C "$checker_repo" rev-parse HEAD)"
checker_bin="${test_tmp}/checker-bin"
mkdir -p "$checker_bin"
cat >"${checker_bin}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$CHECKER_GH_LOG"
case "$*" in
*"--json baseRefOid"*) printf '%s\n' "$CHECKER_BASE" ;;
*"--json headRefOid,state"* | *"--json state,isDraft,headRefOid"*)
    jq -cn --arg h "$CHECKER_HEAD" --arg s "${CHECKER_PR_STATE:-OPEN}" '{state:$s,isDraft:true,headRefOid:$h}' ;;
"api repos/o/r/pulls/7")
    jq -cn --arg b "$CHECKER_BASE" --arg h "$CHECKER_HEAD" '{base:{sha:$b},head:{sha:$h},user:{id:42}}' ;;
"api user") printf '%s\n' '{"id":42}' ;;
"issue view "*) printf '%s\n' '{"state":"OPEN","labels":[],"closedByPullRequestsReferences":[]}' ;;
"pr list "* | "label list "*) printf '%s\n' '[]' ;;
*"contents/agent-registry.json?ref="*) cat "$(dirname "$0")/registry.b64" ;;
*"commits/"*"/check-suites?"*) printf '%s\n' '[{"check_suites":[]}]' ;;
"api repos/o/r/commits/"*)
    jq -cn --arg sha "${2##*/}" --arg date '2026-10-01T00:00:00Z' '{sha:$sha,commit:{author:{date:$date},committer:{date:$date}}}' ;;
*"users/chatgpt-codex-connector[bot]"*)
    printf '%s\n' '{"id":199175422,"login":"chatgpt-codex-connector[bot]","type":"Bot"}' ;;
*"issues/comments/200/reactions?"*|*"issues/7/comments?"*|*"issues/7/timeline?"*)
    printf '%s\n' '[[]]' ;;
*"issues/comments/200"*)
    printf '%s\n' '{"id":200,"body":"@codex review","created_at":"2026-10-01T00:01:00Z","issue_url":"https://api.github.com/repos/o/r/issues/7","user":{"id":42}}' ;;
*"pulls/7/reviews?"*) jq -cs '[.]' "$GH_FIXTURES/review.json" ;;
*"pulls/7/reviews/201"*) cat "$GH_FIXTURES/review.json" ;;
*"pulls/7/comments?"*) jq -cs '[.]' "$GH_FIXTURES/inline.json" ;;
*) exit 1 ;;
esac
STUB
chmod +x "${checker_bin}/gh"
base64 <"$checker_repo/agent-registry.json" >"${checker_bin}/registry.b64"

echo "==> a settled findings cycle requires its clean replay receipt before catch-up and carry"
(
    # Use a real feature diff and two-parent base catch-up for the carry proof.
    printf '%s\n' 'reviewed feature' >"$checker_repo/feature.txt"
    git -C "$checker_repo" add feature.txt
    feature_tree="$(git -C "$checker_repo" write-tree)"
    base_tree="$(git -C "$checker_repo" rev-parse "$checker_base^{tree}")"
    head_sha="$(git -C "$checker_repo" commit-tree "$feature_tree" -p "$checker_base" -m 'fixture feature')"
    base_oid="$(git -C "$checker_repo" commit-tree "$base_tree" -p "$checker_base" -m 'fixture base advance')"
    new_sha="$(git -C "$checker_repo" commit-tree "$feature_tree" -p "$head_sha" -p "$base_oid" -m 'fixture catch-up')"
    git -C "$checker_repo" remote add origin https://github.com/o/r
    git -C "$checker_repo" update-ref refs/remotes/origin/main "$checker_base"
    git -C "$checker_repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    writer="$checker_support/run-record.mjs"
    node "$checker_support/devflow-policy.mjs" resolve --policy "$repo_root/.devflow.toml" \
        --registry "$repo_root/agent-registry.json" --taskfile-dir "$repo_root" --json >"${test_tmp}/writer-policy.json"
    # Inner checker calls from the public writer have no --now option. Give
    # them the fixture clock too, so the fetch budget never depends on load.
    cat >"${checker_bin}/date" <<'STUB'
#!/usr/bin/env bash
case "$*" in
'-u +%s') jq -nr --arg clock "$CHECKER_NOW" '$clock | fromdateiso8601' ;;
'-u +%Y-%m-%dT%H:%M:%SZ') printf '%s\n' "$CHECKER_NOW" ;;
*) exec /bin/date "$@" ;;
esac
STUB
    chmod +x "${checker_bin}/date"
    with_checker_gh() (
        cd "$checker_repo"
        PATH="${checker_bin}:$PATH" GH_FIXTURES="$fixtures" CHECKER_GH_LOG="${test_tmp}/checker-gh.log" \
            CHECKER_BASE="$checker_live_base" CHECKER_HEAD="$checker_live_head" CHECKER_NOW="$checker_now" "$@"
    )
    record_write() {
        RUN_RECORD_OWNER_TOKEN="$owner_token" with_checker_gh node "$writer" "$@" \
            --session fixture --slate "$slate" --run-id "$run_id"
    }
    checker_call() {
        rc=0
        out="$(with_checker_gh "${checker_assets}/check-codex-cloud-review.sh" "$@" --state "$cycle_state" \
            --repo-dir "$checker_repo" 2>"${test_tmp}/stderr")" || rc=$?
        err="$(cat "${test_tmp}/stderr")"
    }

    # open_run ISSUE NAME — a run at integration, bound to pull request 7, on a
    # new branch at $head_sha.
    open_run() {
        reset
        checker_live_head="$head_sha"
        checker_live_base="$checker_base"
        checker_now=2026-10-01T00:00:00Z
        issue="$1"
        run_id="run-$issue-$2"
        slate="solo-$run_id"
        fixture_branch="fixture-$2"
        record_dir="$checker_repo/.git/dev-flow-v2/runs/$run_id"
        cycle_state="$checker_repo/.git/integrate-codex/o/r/7.json"
        rm -f "$cycle_state" "${cycle_state%.json}.spend.json"
        git -C "$checker_repo" branch "$fixture_branch" "$head_sha"
        owner_token="$(with_checker_gh node "$writer" lock acquire --slate "$slate" --session fixture --issues "$issue")"
        record_write solo-init --issue "$issue" --title 'Settled findings fixture' --url "https://github.com/o/r/issues/$issue" \
            --branch "$fixture_branch" --base "$checker_base" --policy "${test_tmp}/writer-policy.json" \
            --actor-id 42 --strategy-source default_strategy --at 2026-10-01T00:00:00Z >/dev/null
        record_write transition --stage claim --at 2026-10-01T00:00:00Z >/dev/null
        for transition in implement verify challenge security integration; do
            # Leaving challenge is a bound stage advance (harmon-devkit#958).
            binding=()
            [ "$transition" != security ] || binding=(--from-stage challenge --generation 1 --record-digest
                "sha256:$(node -e 'process.stdout.write(require("crypto").createHash("sha256").update(require("fs").readFileSync(process.argv[1])).digest("hex"))' "$record_dir/run.json")")
            record_write transition --stage "$transition" --exit fixture --at 2026-10-01T00:00:00Z ${binding[@]+"${binding[@]}"} >/dev/null
        done
        record_write bind-pr --number 7 --url https://github.com/o/r/pull/7 --at 2026-10-01T00:00:00Z >/dev/null
    }

    issue=1946
    for surface in inline review; do
        open_run $((issue + 1)) "$surface"
        jq -cn --arg head "$head_sha" --arg surface "$surface" '
          {id:201,commit_id:$head,submitted_at:"2026-10-01T00:02:00Z",
           user:{id:199175422,login:"chatgpt-codex-connector[bot]",type:"Bot"},
           body:("### Codex Review\n\n" +
             (if $surface == "review" then "**P2** Fixture finding"
              else "Here are some automated review suggestions for this pull request." end) +
             "\n\n**Reviewed commit:** `" + $head + "`")}' >"${fixtures}/review.json"
        : >"${fixtures}/inline.json"
        if [ "$surface" = inline ]; then
            jq -cn --arg head "$head_sha" '
              {id:202,body:"**P2** Fixture inline finding",commit_id:$head,original_commit_id:$head,
               pull_request_review_id:201,created_at:"2026-10-01T00:02:00Z",
               user:{id:199175422,login:"chatgpt-codex-connector[bot]",type:"Bot"}}' >"${fixtures}/inline.json"
        fi
        checker_call reserve --repo o/r --pr 7 --head "$head_sha" --attempt 1 --run-id "$run_id" \
            --finder codex-cloud --timeout-min 15
        expect "$surface reservation" 0 ""
        record_write integration-review-capture --state "$cycle_state" --authority-kind reserve --at 2026-10-01T00:00:00Z >/dev/null
        checker_now=2026-10-01T00:05:00Z
        checker_call attach --trigger-id 200
        expect "$surface attachment" 0 ""
        record_write integration-review-capture --state "$cycle_state" --authority-kind attach --at 2026-10-01T00:05:00Z >/dev/null
        checker_call check --actor-id 199175422 --run-id "$run_id"
        expect "unsettled $surface check" 10 ""
        evidence="${fixtures}/review.json"
        [ "$surface" = review ] || evidence="${fixtures}/inline.json"
        jq --arg run "$run_id" --arg head "$head_sha" --argjson checked "$out" --slurpfile finding "$evidence" '
          .run.run_id = $run | .head = $head | .produced_at = "2026-10-01T00:05:00Z" |
          .payload.settled_at = .produced_at | .payload.verdict = "findings" |
          .payload.codex_cycle = {head:$head,cycle:1,charged:1,exempt:0,attempt:1,trigger_comment_id:"200",exit_code:10,accepted:$checked.accepted} |
          .payload.findings = [{id:"integration-r1-codex-cloud-1",source_id:($finding[0].id|tostring),body:$finding[0].body}] |
          del(.payload.applied_dispositions)
        ' "$repo_root/ai/schemas/fixtures/result.integrator.schema/valid/verdict-clean.json" >"${fixtures}/findings-pass.json"
        record_write receipt --pass "${fixtures}/findings-pass.json" --codex-state "$cycle_state" --codex-repo-dir "$checker_repo" >/dev/null
        checker_call carry --head "$new_sha" --run-id "$run_id"
        expect "unsettled $surface carry" 17 ""
        jq -e '.detail | contains("no clean verdict is recorded")' <<<"$out" >/dev/null ||
            fail "unsettled $surface carry refused for the wrong reason: $out"

        run_default --state "$cycle_state" --record "$record_dir"
        expect "unsettled $surface catch-up" 17 "unsettled-cycle"
        [ ! -s "$log" ] || fail "unsettled $surface catch-up contacted GitHub"
        jq -n --arg run "$run_id" --arg head "$head_sha" '{schema:2,run_id:$run,stage:"integration",round:1,reviewed_head:$head,
          adjudications:[{finding_id:"integration-r1-codex-cloud-1",reviewer_priority:null,adjudicated_priority:"P2",
            disposition:"decline",reason:"Fixture finding declined",evidence:"Exact live finding body retained",override:null}]}' >"${fixtures}/adjudication.json"
        record_write adjudicate --file "${fixtures}/adjudication.json" --at 2026-10-01T00:05:00Z >/dev/null
        if [ "$surface" = inline ]; then
            printf '%s\n' '{"id":203,"in_reply_to_id":202,"body":"Declined with fixture evidence",
              "created_at":"2026-10-01T00:03:00Z","author_association":"OWNER","user":{"id":42}}' >>"${fixtures}/inline.json"
        else
            checker_call settle --surface review --id 201 --actor-id 199175422 --disposition declined --note 'fixture adjudication'
            expect "review body settlement" 0 ""
        fi
        checker_call check --actor-id 199175422 --run-id "$run_id"
        expect "settled $surface check" 0 ""
        jq --argjson checked "$out" '
          .payload.integration_round = 2 | .payload.verdict = "clean" |
          .payload.findings = [] | .payload.applied_dispositions = [] |
          .payload.codex_cycle.exit_code = 0 | .payload.codex_cycle.accepted = $checked.accepted
        ' "${fixtures}/findings-pass.json" >"${fixtures}/clean-replay.json"

        run_default --state "$cycle_state" --record "$record_dir"
        expect "settled $surface with only findings receipt" 17 "update-branch: integration-clean-receipt-required:"
        case "${err##*$'\n'}" in
        *'admit a clean replay receipt while this head is still current; no GitHub write was made') ;;
        *) fail "the $surface refusal's final line did not name clean replay: $err" ;;
        esac
        [ ! -s "$log" ] || fail "findings receipt for $surface let catch-up contact GitHub"

        record_write receipt --pass "${fixtures}/clean-replay.json" --codex-state "$cycle_state" --codex-repo-dir "$checker_repo" >/dev/null
        run_default --state "$cycle_state" --record "$record_dir"
        expect "settled $surface with clean receipt" 0 ""
        [ "$out" = "$new_sha" ] || fail "catch-up after $surface clean receipt printed '$out'"
        [ "$(grep -c -- '--method PUT' "$log")" -eq 1 ] || fail "catch-up did not send exactly one PUT for $surface"

        checker_live_head="$new_sha"
        checker_live_base="$base_oid"
        git -C "$checker_repo" update-ref "refs/heads/$fixture_branch" "$new_sha" "$head_sha"
        checker_call carry --head "$new_sha" --run-id "$run_id"
        expect "settled $surface carry" 0 ""
        jq -e --arg head "$new_sha" '.status == "carried" and .carried.attests_head == $head' <<<"$out" >/dev/null ||
            fail "carry did not attest the caught-up head for $surface: $out"
        record_write integration-review-capture --state "$cycle_state" --authority-kind carry \
            --repo-dir "$checker_repo" --at 2026-10-01T00:05:00Z >/dev/null
        jq -e '.interventions[-1].note | startswith("integration-review-authority v1 carry sha256=")' "$record_dir/run.json" >/dev/null ||
            fail "owner record did not admit the $surface carry"
    done

    # ---- harmon-devkit#2580: a promoted pull request, caught up repeatedly ---
    # The row numbers are those of the table in the issue's claim comment. The
    # helper runs from the fixture checkout with the real checker and record
    # writer; one gh answers for both stubs, so each call sees one GitHub.
    promoted_bin="${test_tmp}/promoted-bin"
    other_states="${test_tmp}/other-states"
    mkdir -p "$promoted_bin" "$other_states"
    printf '%s\n' '#!/usr/bin/env bash' \
        '[ ! -e "$GH_FIXTURES/checker-down" ] || [[ "$*" != *"$(cat "$GH_FIXTURES/checker-down")"* ]] || exit 1' \
        'case "$*" in' \
        "*'state,isDraft,isCrossRepository'* | 'api --method '*) exec \"$bin_dir/gh\" \"\$@\" ;;" \
        "*) exec \"$checker_bin/gh\" \"\$@\" ;;" 'esac' >"$promoted_bin/gh"
    chmod +x "$promoted_bin/gh"
    # The label change is the helper's first write; this stub only logs it.
    mkdir -p "$checker_repo/ai/skills/universal/track-work/assets"
    printf '%s\n' '#!/usr/bin/env bash' 'printf "label %s\n" "$1" >>"$GH_LOG"' \
        >"$checker_repo/ai/skills/universal/track-work/assets/lifecycle-labels.sh"
    chmod +x "$checker_repo/ai/skills/universal/track-work/assets/lifecycle-labels.sh"
    printf '%s\n' 'the merge changed the feature' >"$checker_repo/feature.txt"
    git -C "$checker_repo" add feature.txt
    changed_tree="$(git -C "$checker_repo" write-tree)"
    reviewed_head="$head_sha"

    # receipt_clean ROUND CARRIED — the integrator pass for the live head.
    receipt_clean() {
        jq --arg run "$run_id" --arg head "$checker_live_head" --argjson checked "$checked" --argjson round "$1" --argjson carried "$2" '
          .run.run_id = $run | .head = $head | .produced_at = "2026-10-01T00:05:00Z" |
          .payload.settled_at = .produced_at | .payload.integration_round = $round |
          .payload.codex_cycle = ({head:$head,cycle:1,charged:1,exempt:0,attempt:1,trigger_comment_id:"200",exit_code:0,accepted:$checked.accepted} +
            (if $carried == null then {} else {carried:$carried} end))
        ' "$repo_root/ai/schemas/fixtures/result.integrator.schema/valid/verdict-clean.json" >"${test_tmp}/pass.json"
        record_write receipt --pass "${test_tmp}/pass.json" --codex-state "$cycle_state" --codex-repo-dir "$checker_repo" >/dev/null
    }
    # reviewed_run ISSUE NAME — an open run with a clean, receipted cycle 1.
    reviewed_run() {
        head_sha="$reviewed_head"
        open_run "$1" "$2"
        jq -cn --arg head "$head_sha" '
          {id:201,commit_id:$head,submitted_at:"2026-10-01T00:02:00Z",
           user:{id:199175422,login:"chatgpt-codex-connector[bot]",type:"Bot"},
           body:("Codex Review: Didn'"'"'t find any major issues.\n\n**Reviewed commit:** `" + $head + "`")}' >"${fixtures}/review.json"
        : >"${fixtures}/inline.json"
        checker_call reserve --repo o/r --pr 7 --head "$head_sha" --attempt 1 --run-id "$run_id" --finder codex-cloud --timeout-min 15
        expect "$2 reservation" 0 ""
        record_write integration-review-capture --state "$cycle_state" --authority-kind reserve --at 2026-10-01T00:00:00Z >/dev/null
        checker_now=2026-10-01T00:05:00Z
        checker_call attach --trigger-id 200
        expect "$2 attachment" 0 ""
        checker_call check --actor-id 199175422 --run-id "$run_id"
        expect "$2 check" 0 ""
        checked="$out"
        record_write integration-review-capture --state "$cycle_state" --authority-kind attach --at 2026-10-01T00:05:00Z >/dev/null
        receipt_clean 1 null
    }
    promote_run() {
        jq -cn --arg h "$checker_live_head" '{status:"pass",condition:"ready",head:$h,fingerprint:"fp"}' >"${test_tmp}/gate.json"
        record_write promote --head "$checker_live_head" --fingerprint fp --gate "${test_tmp}/gate.json" --at 2026-10-01T00:06:00Z >/dev/null
        [ "$(jq -r .outcome "$record_dir/run.json")" = ready-for-review ] || fail "the fixture run was not promoted"
    }
    guard_bytes() {
        (cd "$checker_repo/.git" && find dev-flow-v2 integrate-codex "$other_states" -type f -exec sha256sum {} + | sort)
    }
    # catch_up LABEL TREE RC TOKEN [ARGS...] — ask the helper to move the live
    # head onto a new base, and require that neither the record nor the checker
    # state changed and that only an accepted call sent the request. A case can
    # set what the helper is told first: omit_state, helper_cwd, reported_base,
    # pr_now ("HEAD BASE STATE" of its own read), pr_then (a jq filter on its
    # second read, after the proof) and checker_now_sees ("HEAD STATE" of the
    # checker's read).
    omit_state='' helper_cwd='' reported_base='' pr_now='' pr_then=. checker_now_sees=''
    catch_up() {
        local label="$1" tree="$2" want="$3" token="$4" bytes puts states=() seen
        shift 4
        [ -n "$omit_state" ] || states=(--state "$cycle_state")
        head_sha="$checker_live_head"
        base_oid="$(git -C "$checker_repo" commit-tree "$base_tree" -p "$checker_live_base" -m "base for $label")"
        new_sha="$(git -C "$checker_repo" commit-tree "$tree" -p "$head_sha" -p "$base_oid" -m "$label")"
        rm -f "${fixtures}"/{pr-count,ref-count}
        : >"$log"
        read -r -a seen <<<"${pr_now:-$head_sha main OPEN}"
        pr_json "${seen[@]}" "${draft:-false}" >"${fixtures}/pr-1.json"
        jq -c "$pr_then" "${fixtures}/pr-1.json" >"${fixtures}/pr-2.json"
        pr_json "$new_sha" main OPEN "${draft:-false}" >"${fixtures}/pr-3.json"
        commit_json "$head_sha" "$base_oid" GitHub true >"${fixtures}/commit.json"
        ref_json "$base_oid" >"${fixtures}/ref.json"
        read -r -a seen <<<"${checker_now_sees:-$head_sha OPEN}"
        bytes="$(guard_bytes)"
        rc=0
        out="$(cd "${helper_cwd:-$checker_repo}" && PATH="$promoted_bin:$checker_bin:$PATH" GH_LOG="$log" GH_FIXTURES="$fixtures" \
            CHECKER_GH_LOG="${test_tmp}/checker-gh.log" CHECKER_BASE="${reported_base:-$checker_live_base}" CHECKER_HEAD="${seen[0]}" CHECKER_PR_STATE="${seen[1]}" \
            CHECKER_NOW="$checker_now" "$checker_assets/update-branch.sh" --repo o/r --pr 7 --head "$head_sha" --base main \
            --wait 30 --interval 0 --issue "$issue" --queue-head-upkeep fixture --record "$record_dir" \
            ${states[@]+"${states[@]}"} "$@" 2>"${test_tmp}/stderr")" || rc=$?
        err="$(cat "${test_tmp}/stderr")"
        expect "$label" "$want" "$token"
        [ "$(guard_bytes)" = "$bytes" ] || fail "$label changed the run record or the checker state"
        puts="$(grep -Ec -- '--method PUT|^label ' "$log" || true)"
        if [ "$want" -eq 0 ]; then
            # A promoted pull request loses merge-ready before the request.
            [ "$out" = "$new_sha" ] && [ "$puts" -eq "$([ "${draft:-false}" = true ] && echo 1 || echo 2)" ] ||
                fail "$label printed '$out' after $puts writes"
        else
            [ -z "$out" ] && [ "$puts" -eq 0 ] || fail "$label printed '$out' and made $puts writes"
        fi
    }
    # says_nothing_of LABEL WORD... — the last refusal does not mention WORD.
    says_nothing_of() {
        local label="$1" word
        shift
        for word in "$@"; do
            [[ "$err" != *"$word"* ]] || fail "$label: the refusal speaks of '$word': $err"
        done
    }
    # land — GitHub made the catch-up; carry_on also carries the verdict to it.
    land() {
        checker_live_head="$new_sha"
        checker_live_base="$base_oid"
        git -C "$checker_repo" update-ref "refs/heads/$fixture_branch" "$new_sha"
    }
    carry_on() {
        land
        checker_call carry --head "$checker_live_head" --run-id "$run_id"
        expect "carry to $checker_live_head" 0 ""
    }
    late_finding() {
        jq -cn --arg head "$reviewed_head" '
          {id:202,body:"**P1** late finding",commit_id:$head,original_commit_id:$head,
           pull_request_review_id:201,created_at:"2026-10-01T00:05:00Z",
           user:{id:199175422,login:"chatgpt-codex-connector[bot]",type:"Bot"}}' >"${fixtures}/inline.json"
    }
    settle_finding() {
        printf '%s\n' '{"id":203,"in_reply_to_id":202,"body":"Declined with fixture evidence",
          "created_at":"2026-10-01T00:05:30Z","author_association":"OWNER","user":{"id":42}}' >>"${fixtures}/inline.json"
    }

    echo "==> rows 1, 3 and 4: a promoted pull request is caught up a first, second and third time"
    reviewed_run 2580 promoted
    promote_run
    catch_up "row 1, first catch-up" "$feature_tree" 0 ""
    # The base may move again while CI still runs on the first catch-up, so
    # carry must not depend on it: it reads no check at all.
    : >"${test_tmp}/checker-gh.log"
    carry_on
    ! grep -Eq 'check-runs|check-suites|pr checks|statusCheckRollup|commits/[^ ]*/status' "${test_tmp}/checker-gh.log" ||
        fail "carry read CI: $(cat "${test_tmp}/checker-gh.log")"
    catch_up "row 3, second catch-up" "$feature_tree" 0 ""
    carry_on
    catch_up "row 4, third catch-up" "$feature_tree" 0 ""

    echo "==> rows 9 to 13: a stored carry is never trusted, and other reviewers keep their rules"
    # The accepted third call above is the control: every case below starts
    # from that same proven state and changes one thing.
    cp "$cycle_state" "${test_tmp}/proven.json"
    cp "$record_dir/policy.json" "${test_tmp}/policy.keep"
    jq '.carry.change_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' "${test_tmp}/proven.json" >"$cycle_state"
    catch_up "row 9, edited change identity" "$feature_tree" 17 "update-branch: promoted-review-unproven:"
    expect "row 9 next step" 17 "return the pull request to draft and get a fresh review under a follow-up run"
    sibling="$(git -C "$checker_repo" commit-tree "$feature_tree" -p "$checker_base" -m 'rewritten history')"
    jq --arg h "$sibling" '.carry.from_head = $h' "${test_tmp}/proven.json" >"$cycle_state"
    catch_up "row 9, rewritten history" "$feature_tree" 17 "update-branch: promoted-review-unproven:"
    expect "row 9 rewritten history" 17 "is no longer an ancestor of"
    cp "${test_tmp}/proven.json" "$cycle_state"
    git init -q "${test_tmp}/bare-checkout"
    helper_cwd="${test_tmp}/bare-checkout"
    catch_up "row 9, commits not in the checkout" "$feature_tree" 17 "update-branch: promoted-commits-missing:"
    expect "row 9 fetch" 17 'git fetch <remote of o/r> main refs/pull/7/head'
    # Outside a checkout no fetch can help, whatever the lane's worktree holds.
    mkdir "${test_tmp}/no-checkout"
    helper_cwd="${test_tmp}/no-checkout"
    catch_up "started outside a checkout" "$feature_tree" 17 "update-branch: promoted-commits-missing:"
    expect "started outside a checkout" 17 "start it again from the checkout that holds the commits (the lane's worktree)"
    says_nothing_of "started outside a checkout" 'git fetch'
    helper_cwd=
    reported_base="$other_sha"
    catch_up "row 9, the base GitHub reports is not in the checkout" "$feature_tree" 17 "update-branch: promoted-checkout-outdated:"
    expect "row 9 missing base" 17 'run `git fetch <remote of o/r> main refs/pull/7/head`'
    # Finding 9 of challenge round 1: outdated checker files (exit 19) ask for
    # an update of the checkout, and a held state lock for a repeated call.
    newer_asset="$(printf 'newer\n' | git -C "$checker_repo" hash-object -w --stdin)"
    newer_index="${test_tmp}/newer-index"
    GIT_INDEX_FILE="$newer_index" git -C "$checker_repo" read-tree "$base_tree"
    GIT_INDEX_FILE="$newer_index" git -C "$checker_repo" update-index --cacheinfo \
        "100755,$newer_asset,ai/skills/universal/integrate/assets/update-branch.sh"
    reported_base="$(git -C "$checker_repo" commit-tree "$(GIT_INDEX_FILE="$newer_index" git -C "$checker_repo" write-tree)" \
        -p "$checker_live_base" -m 'newer checker files')"
    catch_up "outdated checker files" "$feature_tree" 17 "update-branch: promoted-checkout-outdated:"
    expect "outdated checker files" 17 "(exit 19)"
    expect "outdated checker files" 17 'merge --ff-only <remote>/main'
    # Finding 10 of challenge round 3: an answer names only the remedy that
    # fits, and an unfit checkout is no reason to return to draft.
    says_nothing_of "outdated checker files" unshallow grafts draft
    reported_base=
    git clone -q --depth 1 "file://$checker_repo" "${test_tmp}/shallow"
    git -C "${test_tmp}/shallow" fetch -q --depth 1 origin "$reviewed_head" "$checker_live_head" \
        "$(jq -r .carry.from_head "$cycle_state")" "$(jq -r .last_reviewed_base_sha "$cycle_state")"
    helper_cwd="${test_tmp}/shallow"
    catch_up "a shallow checkout" "$feature_tree" 17 "update-branch: promoted-checkout-outdated:"
    expect "a shallow checkout" 17 'complete it with `git fetch --unshallow`'
    says_nothing_of "a shallow checkout" grafts ff-only draft
    git clone -q "file://$checker_repo" "${test_tmp}/grafted"
    printf '%s\n' "$checker_base" >"${test_tmp}/grafted/.git/info/grafts"
    helper_cwd="${test_tmp}/grafted"
    catch_up "a checkout with a grafts file" "$feature_tree" 17 "update-branch: promoted-checkout-outdated:"
    expect "a checkout with a grafts file" 17 "use a clean checkout or remove that info/grafts file"
    says_nothing_of "a checkout with a grafts file" unshallow ff-only draft
    helper_cwd=
    printf '%s\n' "$checker_base" >"$checker_repo/.git/info/grafts"
    catch_up "a grafts file beside the helper" "$feature_tree" 17 "use a clean checkout or remove that info/grafts file"
    rm "$checker_repo/.git/info/grafts"
    mkdir "$cycle_state.lock"
    catch_up "a held state lock" "$feature_tree" 17 "update-branch: promoted-check-unread:"
    expect "a held state lock" 17 "repeat the call when it has finished, or, if no checker runs any more, run a checker check"
    rmdir "$cycle_state.lock"
    for unread in 'pulls/7/reviews?' '--json baseRefOid'; do
        printf '%s\n' "$unread" >"${fixtures}/checker-down"
        catch_up "a failed live read ($unread)" "$feature_tree" 17 "update-branch: promoted-check-unread:"
        # Finding 9 of challenge round 4: a read can also fail for good.
        expect "a failed live read ($unread)" 17 "repeat the call, and if it fails the same way again, stop for owner recovery"
    done
    rm "${fixtures}/checker-down"
    # The refusal is named by the module, never by what node printed last.
    for last_words in 'Node.js v24.0.0' ''; do
        printf '%s\n' '#!/usr/bin/env bash' \
            "case \"\$*\" in *require-promoted-catch-up*) printf '%s' '$last_words' >&2; exit 134 ;; esac" \
            "exec \"$(command -v node)\" \"\$@\"" >"$promoted_bin/node"
        chmod +x "$promoted_bin/node"
        catch_up "node dies with '$last_words'" "$feature_tree" 17 "update-branch: promoted-check-unread: the record check stopped without an answer"
        rm "$promoted_bin/node"
    done
    printf '%s\n' '#!/usr/bin/env bash' 'case "$*" in *check-codex-cloud-review.sh*) exit 124 ;; esac' \
        "exec \"$(command -v timeout || command -v gtimeout)\" \"\$@\"" >"$promoted_bin/timeout"
    chmod +x "$promoted_bin/timeout"
    catch_up "a live check that times out" "$feature_tree" 17 "update-branch: promoted-check-unread:"
    rm "$promoted_bin/timeout"

    jq '.run_id = "run-9999-other"' "${test_tmp}/proven.json" >"$cycle_state"
    catch_up "row 10, another run's state" "$feature_tree" 17 "update-branch: promoted-record-mismatch:"
    expect "row 10" 17 "pass the record and the state of the same run"
    cp "${test_tmp}/proven.json" "$cycle_state"

    jq '(.stages.integration.finder[] | select(.id == "codex-cloud")).carry = "fresh"' "${test_tmp}/policy.keep" >"$record_dir/policy.json"
    catch_up "row 11, Codex must review afresh" "$feature_tree" 17 "update-branch: promoted-review-owed: the run's policy asks for"
    cp "${test_tmp}/policy.keep" "$record_dir/policy.json"

    jq '.finder = {slug:"claude"} | del(.carry) | .last_reviewed_verdict = null | .quota_exhausted_at = "2026-10-01T00:04:00Z"' \
        "${test_tmp}/proven.json" >"${other_states}/claude.json"
    catch_up "row 12, a non-gating reviewer out of quota" "$feature_tree" 0 "" --state "${other_states}/claude.json"
    jq '.finder = {slug:"claude"} | .last_reviewed_verdict = "findings"' "${test_tmp}/proven.json" >"${other_states}/claude.json"
    catch_up "row 13, a non-gating verdict without a receipt" "$feature_tree" 17 "update-branch: advisory-cycle-open:" \
        --state "${other_states}/claude.json"
    rm "${other_states}/claude.json"

    echo "==> challenge round 1: every required state, the trusted profile, one copy, a readable policy"
    # Finding 1: a mistyped path, a forgotten state or an unreadable one is no
    # way around the proof.
    omit_state=1
    catch_up "no state at all" "$feature_tree" 17 "update-branch: required-state-missing:"
    expect "no state at all" 17 "the promoted run requires codex-cloud"
    catch_up "a mistyped state path" "$feature_tree" 17 "update-branch: required-state-missing:" --state "${test_tmp}/mistyped.json"
    printf '{"repo":"o/r"' >"${other_states}/cut.json"
    catch_up "a state cut short" "$feature_tree" 17 "is not a readable checker state" --state "${other_states}/cut.json"
    rm "${other_states}/cut.json"
    omit_state=
    jq '(.stages.integration.finder[] | select(.id == "claude")) |= (.gates = true | .budget = 2)' \
        "${test_tmp}/policy.keep" >"$record_dir/policy.json"
    catch_up "a second required reviewer without a state" "$feature_tree" 17 "the promoted run requires claude"
    # Finding 5: only what the decision reads has to be in the policy.
    head -c 400 "${test_tmp}/policy.keep" >"$record_dir/policy.json"
    catch_up "a policy cut short" "$feature_tree" 17 "update-branch: promoted-policy-unreadable:"
    expect "a policy cut short" 17 "return the pull request to draft and use a follow-up run"
    for damage in 'del(.stages.integration)' '(.stages.integration.finder[] | select(.id == "codex-cloud")).carry = "freshly"' \
        '(.stages.integration.finder[] | select(.id == "claude")).budget = "two"'; do
        jq "$damage" "${test_tmp}/policy.keep" >"$record_dir/policy.json"
        catch_up "a damaged policy ($damage)" "$feature_tree" 17 "update-branch: promoted-policy-unreadable:"
    done
    rm "$record_dir/policy.json"
    catch_up "no policy" "$feature_tree" 17 "update-branch: promoted-policy-unreadable:"
    jq 'del(.rounds.integration_exempt) | .stages.integration = {finders:["codex-cloud"]}' "${test_tmp}/policy.keep" >"$record_dir/policy.json"
    catch_up "a policy resolved by an older version" "$feature_tree" 0 ""
    cp "${test_tmp}/policy.keep" "$record_dir/policy.json"

    echo "==> challenge round 2: the call's own pull request, a readable record, one last read"
    # Finding 1: record and state agree with each other, but the call is for
    # another pull request at the same head.
    catch_up "another pull request at the same head" "$feature_tree" 17 "update-branch: promoted-record-mismatch:" --pr 8
    expect "another pull request at the same head" 17 "bound to https://github.com/o/r/pull/7, not to o/r#8 of this call"
    catch_up "the same number in another repository" "$feature_tree" 17 "not to o/other#7 of this call" --repo o/other
    # Finding 2: a record that was named and cannot be read never passes for
    # an open run, here with no state beside it, which alone is only a notice.
    omit_state=1
    mkdir "${test_tmp}/bad-record"
    for bad in none 'not json' '{"outcome":null}' '{"run_id":""}' '{"run_id":"a"}{"run_id":"b"}'; do
        [ "$bad" = none ] || printf '%s\n' "$bad" >"${test_tmp}/bad-record/run.json"
        catch_up "an unreadable record ($bad)" "$feature_tree" 17 "update-branch: record-unreadable:" --record "${test_tmp}/bad-record"
        [ ! -s "$log" ] || fail "an unreadable record ($bad) was not refused before every read: $(cat "$log")"
    done
    catch_up "an empty record argument" "$feature_tree" 2 "--record requires a run directory" --record ''
    omit_state=
    # Finding 7: the pull request changes while the proof runs. The expected
    # head of the request does not guard the base, and the label is a write.
    pr_then='.baseRefName = "release"'
    catch_up "a base changed during the proof" "$feature_tree" 14 "update-branch: retarget:"
    pr_then=".headRefOid = \"$other_sha\""
    catch_up "a push during the proof" "$feature_tree" 12 "update-branch: stale-head:"
    pr_then='.state = "MERGED"'
    catch_up "merged during the proof" "$feature_tree" 16 "update-branch: refused:"
    # Finding 6 of challenge round 3: a draft status that changes may mean that
    # another run owns the pull request now.
    pr_then='.isDraft = true'
    catch_up "returned to draft during the proof" "$feature_tree" 12 "update-branch: draft-changed:"
    draft=true
    pr_then='.isDraft = false'
    catch_up "promoted during the proof" "$feature_tree" 12 "update-branch: draft-changed:"
    draft=false
    for gap in .baseRefName .isDraft; do
        pr_then="del($gap)"
        catch_up "a last read without $gap" "$feature_tree" 13 "update-branch: indeterminate:"
        expect "a last read without $gap" 13 "no GitHub write was made; repeat the call, and if it fails the same way again, stop for owner recovery"
    done
    pr_then=.

    echo "==> row 8: a finding that arrives after the carry refuses until it is settled"
    late_finding
    catch_up "row 8, unsettled finding" "$feature_tree" 17 "update-branch: promoted-findings-unsettled:"
    expect "row 8" 17 "settle it, or return the pull request to draft if it needs a change"
    # Finding 2: a state whose profile leaves out the inline comments would
    # hide that same finding from the live check.
    jq '.finder.surfaces -= ["inline"]' "${test_tmp}/proven.json" >"$cycle_state"
    catch_up "a state with an edited reviewer profile" "$feature_tree" 17 "update-branch: promoted-record-mismatch:"
    expect "a state with an edited reviewer profile" 17 "does not carry the reviewer's trusted profile"
    # Finding 4: the file is replaced between the two halves. The live check
    # still reads the copy the record's half judged, under the record's run id.
    kept_state="$cycle_state"
    cycle_state="${test_tmp}/swapped.json"
    cp "${test_tmp}/proven.json" "$cycle_state"
    jq '.finder.surfaces -= ["inline"] | .run_id = "run-9999-other"' "${test_tmp}/proven.json" >"${test_tmp}/swap-in.json"
    printf '%s\n' '#!/usr/bin/env bash' 'rc=0' "\"$(command -v node)\" \"\$@\" || rc=\$?" \
        "case \"\$*\" in *require-promoted-catch-up*) cp '${test_tmp}/swap-in.json' '$cycle_state' ;; esac" 'exit "$rc"' >"$promoted_bin/node"
    chmod +x "$promoted_bin/node"
    catch_up "a state replaced between the two halves" "$feature_tree" 17 "update-branch: promoted-findings-unsettled:"
    cmp -s "$cycle_state" "${test_tmp}/swap-in.json" || fail "the state was not replaced, so the case proves nothing"
    rm "$promoted_bin/node"
    cycle_state="$kept_state"
    cp "${test_tmp}/proven.json" "$cycle_state"

    # Finding 8: a closed pull request, a newer push and a changed base say
    # nothing about the review and keep their exits, also under a finding.
    pr_now="$other_sha main OPEN"
    checker_now_sees="$other_sha OPEN"
    catch_up "a newer push" "$feature_tree" 12 "update-branch: stale-head:"
    pr_now="$checker_live_head main MERGED"
    checker_now_sees="$checker_live_head MERGED"
    catch_up "a merged pull request" "$feature_tree" 16 "update-branch: refused:"
    omit_state=1
    catch_up "a merged pull request whose state was swept" "$feature_tree" 16 "update-branch: refused:"
    omit_state=
    pr_now="$checker_live_head release OPEN"
    checker_now_sees=
    catch_up "a changed base" "$feature_tree" 14 "update-branch: retarget:"
    pr_now=
    checker_now_sees="$checker_live_head CLOSED"
    catch_up "closed during the live check" "$feature_tree" 16 "closed while its review was checked"
    checker_now_sees="$other_sha OPEN"
    catch_up "a push during the live check" "$feature_tree" 12 "moved while its review was checked"
    checker_now_sees=
    settle_finding
    catch_up "row 8, settled finding" "$feature_tree" 0 ""

    echo "==> rows 2, 6 and 7: what the helper used to let through"
    reviewed_run 2581 changed
    promote_run
    late_finding
    catch_up "row 2, first catch-up with an unsettled finding" "$feature_tree" 17 "update-branch: promoted-findings-unsettled:"
    settle_finding
    catch_up "row 2, settled" "$changed_tree" 0 ""
    land
    checker_call carry --head "$checker_live_head" --run-id "$run_id"
    expect "row 6, carry over a changed diff" 17 ""
    catch_up "row 6, the diff changed" "$changed_tree" 17 "update-branch: promoted-carry-required:"
    expect "row 6" 17 "return the pull request to draft and get a fresh review under a follow-up run"
    reviewed_run 2582 uncarried
    promote_run
    catch_up "row 7, first catch-up" "$feature_tree" 0 ""
    land
    catch_up "row 7, carry never ran" "$feature_tree" 17 "update-branch: promoted-carry-required:"
    expect "row 7" 17 "run the checker's carry for this head, which need not wait for CI"
    # Finding 11 of challenge round 2: where no carry can help, the refusal
    # names the fresh review at once and does not ask for a carry first.
    cp "$record_dir/policy.json" "${test_tmp}/policy.keep"
    jq '(.stages.integration.finder[] | select(.id == "codex-cloud")).carry = "fresh"' "${test_tmp}/policy.keep" >"$record_dir/policy.json"
    catch_up "row 11, a fresh review owed before any carry" "$feature_tree" 17 "update-branch: promoted-review-owed:"
    cp "${test_tmp}/policy.keep" "$record_dir/policy.json"
    checker_call carry --head "$checker_live_head" --run-id "$run_id"
    expect "row 7, carry" 0 ""
    catch_up "row 7, after carry" "$feature_tree" 0 ""

    echo "==> review round 1: the base alone changes the diff before the first catch-up"
    # A stacked branch, whose lower commit another pull request merges with its
    # SHA kept. Head and findings stay as they were, so the first call accepts:
    # without a carry the live check derives no diff identity. The carry after
    # it refuses the new head, and the next call sends the pull request back.
    single_head="$reviewed_head"
    plain_base_tree="$base_tree"
    stack_index="${test_tmp}/stack-index"
    lower_file="$(printf 'lower commit\n' | git -C "$checker_repo" hash-object -w --stdin)"
    for stacked in "$base_tree" "$feature_tree"; do
        GIT_INDEX_FILE="$stack_index" git -C "$checker_repo" read-tree "$stacked"
        GIT_INDEX_FILE="$stack_index" git -C "$checker_repo" update-index --add --cacheinfo "100644,$lower_file,lower.txt"
        stacked_tree="$(GIT_INDEX_FILE="$stack_index" git -C "$checker_repo" write-tree)"
        [ "$stacked" != "$base_tree" ] || lower_tree="$stacked_tree"
    done
    lower_commit="$(git -C "$checker_repo" commit-tree "$lower_tree" -p "$checker_base" -m 'lower commit')"
    reviewed_head="$(git -C "$checker_repo" commit-tree "$stacked_tree" -p "$lower_commit" -m 'upper commit')"
    reviewed_run 2584 stacked
    promote_run
    checker_live_base="$(git -C "$checker_repo" commit-tree "$lower_tree" -p "$checker_base" -p "$lower_commit" -m 'the lower commit is merged')"
    base_tree="$lower_tree"
    [ "$(git -C "$checker_repo" diff --name-only "$checker_base...$reviewed_head" | tr '\n' ' ')" = 'feature.txt lower.txt ' ] &&
        [ "$(git -C "$checker_repo" diff --name-only "$checker_live_base...$reviewed_head")" = feature.txt ] ||
        fail "the base move did not change the diff, so the case proves nothing"
    catch_up "a diff changed by the base alone, first catch-up" "$stacked_tree" 0 ""
    land
    checker_call carry --head "$checker_live_head" --run-id "$run_id"
    expect "a diff changed by the base alone, carry" 17 ""
    [[ "$(jq -r .detail <<<"$out")" == "the change moved"* ]] || fail "carry refused for another reason: $out"
    catch_up "a diff changed by the base alone, second catch-up" "$stacked_tree" 17 "update-branch: promoted-carry-required:"
    expect "a diff changed by the base alone, second catch-up" 17 "return the pull request to draft and get a fresh review under a follow-up run"
    base_tree="$plain_base_tree"
    reviewed_head="$single_head"

    echo "==> rows 5 and 14: an open run keeps its receipt rule, and a promotion on a carried head counts"
    reviewed_run 2583 carried
    draft=true
    catch_up "draft catch-up" "$feature_tree" 0 ""
    carry_on
    catch_up "row 14, open run without the receipt" "$feature_tree" 17 "update-branch: integration-receipt-required:"
    draft=false
    jq -n --arg run "$run_id" --arg head "$reviewed_head" '{schema:2,run_id:$run,stage:"integration",round:1,
      reviewed_head:$head,adjudications:[]}' >"${fixtures}/adjudication.json"
    record_write adjudicate --file "${fixtures}/adjudication.json" --at 2026-10-01T00:05:00Z >/dev/null
    record_write integration-review-capture --state "$cycle_state" --authority-kind carry \
        --repo-dir "$checker_repo" --at 2026-10-01T00:05:00Z >/dev/null
    receipt_clean 2 "$(jq -c '.carry + {origin_head:.head}' "$cycle_state")"
    # Posting round 1's evidence comment is not under test, and an ended run
    # requires it for every adjudication it holds.
    rm -r "$record_dir/adjudications"
    promote_run
    # Finding 6 of challenge round 1: Claude gates here too, with one review,
    # and round 1 spent it on the head before the promoted one. As in the
    # readiness gate it owes nothing on a later head, with its state or without.
    jq '(.stages.integration.finder[] | select(.id == "claude")) |= (.gates = true | .budget = 1)' \
        "$record_dir/policy.json" >"${test_tmp}/spent-policy.json"
    cp "${test_tmp}/spent-policy.json" "$record_dir/policy.json"
    jq '.payload.codex_cycle as $codex | .payload.finder_cycles = [$codex + {finder:"codex-cloud"},
      $codex + {finder:"claude",trigger_comment_id:"300"} | .accepted.id = (if .finder == "claude" then "301" else .accepted.id end)]' \
        "$record_dir/passes/integration-r1-integrator.json" >"${test_tmp}/spent-pass.json"
    cp "${test_tmp}/spent-pass.json" "$record_dir/passes/integration-r1-integrator.json"
    jq --arg h "$reviewed_head" '.finder = {slug:"claude"} | .head = $h | .last_reviewed_head = $h | .trigger_comment_id = 300 | del(.carry)' \
        "$cycle_state" >"${other_states}/claude.json"
    for with_claude in '' 1; do
        catch_up "row 5, first catch-up from a carried promotion${with_claude:+, spent reviewer named}" "$feature_tree" 0 "" \
            ${with_claude:+--state "${other_states}/claude.json"}
    done
    carry_on
    for with_claude in '' 1; do
        catch_up "row 5, second catch-up from a carried promotion${with_claude:+, spent reviewer named}" "$feature_tree" 0 "" \
            ${with_claude:+--state "${other_states}/claude.json"}
    done
    # Finding 7 of challenge round 4: it owes no review, but a file that is
    # given for it still has to be one of this pull request.
    cp "${other_states}/claude.json" "${test_tmp}/spent-state.json"
    jq '.pr = 8' "${test_tmp}/spent-state.json" >"${other_states}/claude.json"
    catch_up "a spent reviewer's state of another pull request" "$feature_tree" 17 "update-branch: promoted-record-mismatch:" \
        --state "${other_states}/claude.json"
    expect "a spent reviewer's state of another pull request" 17 "is for o/r#8, not for o/r#7 of this call"
    jq '.version = 99' "${test_tmp}/spent-state.json" >"${other_states}/claude.json"
    catch_up "a spent reviewer's state of an unknown version" "$feature_tree" 17 "is not a readable checker state" \
        --state "${other_states}/claude.json"
    jq '(.stages.integration.finder[] | select(.id == "claude")).budget = 2' "${test_tmp}/spent-policy.json" >"$record_dir/policy.json"
    catch_up "the same reviewer with a review left" "$feature_tree" 17 "the promoted run requires claude"
    rm -f "${checker_bin}/date"
)

checker_reserve() {
    # $1 state file; reserves attempt 1 on the caught-up head as this run.
    rc=0
    out="$(cd "$checker_repo" && PATH="${checker_bin}:$PATH" CHECKER_GH_LOG="${test_tmp}/checker-gh.log" \
        CHECKER_BASE="$checker_base" CHECKER_HEAD="$new_sha" \
        CODEX_RESERVE_HEAD_WAIT_SEC=0 CODEX_RESERVE_HEAD_POLL_SEC=0 \
        "${checker_assets}/check-codex-cloud-review.sh" reserve --state "$1" --repo o/r --pr 7 \
        --head "$new_sha" --attempt 1 --run-id run-test --timeout-min 15 \
        --record "$record_dir" 2>"${test_tmp}/stderr")" || rc=$?
    err="$(cat "${test_tmp}/stderr")"
}
# Only the shapes the helper relaxes are reachable here: a usage limit for
# claude, and a release only for Codex (non-gating here under integration cap
# 0), since `release` accepts nothing but an untriggered Codex reservation. A
# findings cycle is refused before catch-up (harmon-devkit#1944).
for terminal in claude-quota codex-released; do
    reset
    if [ "$terminal" = codex-released ]; then
        finder_record 0
    else
        finder_record
    fi
    mixed_states
    case "$terminal" in
    claude-quota) advisory_state="${fixtures}/claude.json" ;;
    codex-released)
        advisory_state="${fixtures}/codex.json"
        checker_json null | jq -c "$run_owned" |
            jq -c '.phase = "released" | .trigger_comment_id = null' >"$advisory_state"
        ;;
    esac
    set_mixed_args
    run_default "${mixed_args[@]}" --record "$record_dir"
    expect "catch-up before reserve ($terminal)" 0 "advisory-unsettled"
    [ "$out" = "$new_sha" ] || fail "catch-up before reserve ($terminal) printed '$out'"
    checker_reserve "$advisory_state"
    [ "$rc" -eq 0 ] || fail "checker refused a fresh reservation after catch-up ($terminal): rc $rc: $err"
    jq -e --arg h "$new_sha" '.phase == "reserved" and .head == $h and .attempt == 1 and
        .run_id == "run-test"' "$advisory_state" >/dev/null ||
        fail "checker did not reserve the new head ($terminal): $(cat "$advisory_state")"
done
# The control: the reserved state the helper now refuses to leave behind is
# exactly one the checker cannot replace on the new head.
reset
finder_record
open_states
checker_reserve "${fixtures}/greptile.json"
[ "$rc" -ne 0 ] || fail "checker replaced an unresolved advisory reservation"
case "$err" in
*"an unresolved reservation must be reconciled"*) ;;
*) fail "checker control refused for another reason: $err" ;;
esac

echo "==> without the trusted record every state is guarded as required"
reset
mixed_states
run_default --state "${fixtures}/greptile.json" --state "${fixtures}/claude.json" --state "${fixtures}/codex.json"
expect "no record" 17 "unsettled-cycle"
[ ! -s "$log" ] || fail "no record reached gh: $(cat "$log")"

echo "==> a required finder still blocks: unsettled, late findings or reserved"
for verdict in null '"findings"' '"pending"'; do
    reset
    finder_record
    mixed_states
    checker_json "$verdict" | jq -c "$run_owned" >"${fixtures}/codex.json"
    set_mixed_args
    run_default "${mixed_args[@]}" --record "$record_dir"
    expect "required unsettled ($verdict)" 17 "unsettled-cycle"
    [ ! -s "$log" ] || fail "required unsettled reached gh: $(cat "$log")"
done
reset
finder_record
mixed_states
finder_state codex-cloud '"findings"' attached >"${fixtures}/codex.json"
set_mixed_args
run_default "${mixed_args[@]}" --record "$record_dir"
expect "named Codex late findings" 17 "unsettled-cycle"
no_put "named Codex late findings"

echo "==> omitting a required state cannot earn an advisory relaxation"
reset
finder_record
mixed_states
run_default --state "${fixtures}/claude.json" --state "${fixtures}/greptile.json" --record "$record_dir"
expect "required omitted" 17 "required-state-missing"
expect "required omitted" 17 "codex-cloud"
no_put "required omitted"
reset
finder_record
mixed_states
run_default --state "${fixtures}/absent-codex.json" --state "${fixtures}/greptile.json" --record "$record_dir"
expect "required state absent" 17 "required-state-missing"
no_put "required state absent"

echo "==> a finder the policy makes required by budget or gates stays required"
# gates omitted (legacy default) and an ambiguous duplicate profile both gate.
for filter in \
    '.stages.integration.finder |= map(if .id == "greptile" then del(.gates) else . end)' \
    '.stages.integration.finder += [{id:"greptile",gates:false,budget:1}]'; do
    reset
    finder_record 6 "$filter"
    mixed_states
    set_mixed_args
    run_default "${mixed_args[@]}" --record "$record_dir"
    expect "greptile required ($filter)" 17 "unsettled-cycle"
    no_put "greptile required ($filter)"
done
# budget 0 opts a finder out, as integration cap 0 opts every finder out.
reset
finder_record 6 '.stages.integration.finder |= map(if .id == "greptile" then .gates = true | .budget = 0 else . end)'
mixed_states
set_mixed_args
run_default "${mixed_args[@]}" --record "$record_dir"
expect "greptile budget 0" 0 "advisory-unsettled: greptile"
reset
finder_record 0
mixed_states
# Under cap 0 Codex is non-gating: a released reservation relaxes, findings for
# its own head refuse until a non-gating cycle can be receipted (#1944), and an
# unanswered cycle is still not terminal, so it refuses.
checker_json null | jq -c "$run_owned" |
    jq -c '.phase = "released" | .trigger_comment_id = null' >"${fixtures}/codex.json"
set_mixed_args
run_default "${mixed_args[@]}" --record "$record_dir"
expect "integration cap 0" 0 "advisory-unsettled: codex-cloud"
checker_json '"findings"' | jq -c "$run_owned" >"${fixtures}/codex.json"
: >"$log"
run_default "${mixed_args[@]}" --record "$record_dir"
expect "integration cap 0, findings" 17 "advisory-cycle-open: codex-cloud"
expect "integration cap 0, findings" 17 "harmon-devkit#1944"
[ ! -s "$log" ] || fail "integration cap 0, findings reached gh: $(cat "$log")"
checker_json null | jq -c "$run_owned" >"${fixtures}/codex.json"
: >"$log"
run_default "${mixed_args[@]}" --record "$record_dir"
expect "integration cap 0, unanswered" 17 "advisory-cycle-open"
[ ! -s "$log" ] || fail "integration cap 0, unanswered reached gh: $(cat "$log")"
# Only a Codex cycle's refusal names the checker commands, because only
# there do they apply.
expect "integration cap 0, unanswered" 17 "reached its own finder's terminal completion signal"
expect "integration cap 0, unanswered" 17 "For this Codex cycle that means a checker check"
expect "integration cap 0, unanswered" 17 "a checker release of an untriggered reservation"

echo "==> a missing, unreadable, unbound or unknown-slug policy fails closed"
for case_name in missing-policy broken-policy bad-cap unbound-record unknown-slug no-finders; do
    reset
    finder_record
    mixed_states
    case "$case_name" in
    missing-policy) rm -f "$record_dir/policy.json" ;;
    broken-policy) printf '{broken\n' >"$record_dir/policy.json" ;;
    bad-cap) policy_json 6 '.rounds.integration = "6"' >"$record_dir/policy.json" ;;
    unbound-record) finder_record 6 . '.pr_bindings = [{number:8,url:"https://github.com/o/r/pull/8"}]' ;;
    unknown-slug) finder_state copilot-cloud null reserved >"${fixtures}/greptile.json" ;;
    no-finders) policy_json 6 'del(.stages.integration.finders)' >"$record_dir/policy.json" ;;
    esac
    set_mixed_args
    run_default "${mixed_args[@]}" --record "$record_dir"
    expect "fail closed ($case_name)" 17 "finder-policy-indeterminate"
    # An unbound record is refused by the receipt guard too, whichever runs first.
    [ "$case_name" = unbound-record ] || expect "fail closed ($case_name)" 17 "unsettled-cycle"
    no_put "fail closed ($case_name)"
done

echo "==> a candidate branch's policy and the caller cannot reclassify a finder"
# The helper reads only the record. A working tree whose .devflow.toml marks
# Codex non-gating changes nothing, and there is no caller-side class flag.
reset
finder_record
mixed_states
checker_json null | jq -c "$run_owned" >"${fixtures}/codex.json"
candidate="${fixtures}/candidate"
mkdir -p "$candidate"
printf '%s\n' '[[stage.integration.finder]]' 'id = "codex-cloud"' 'gates = false' >"$candidate/.devflow.toml"
set_mixed_args
rc=0
out="$(cd "$candidate" && PATH="${bin_dir}:$PATH" GH_LOG="$log" GH_FIXTURES="$fixtures" \
    "$helper" --repo o/r --pr 7 --head "$head_sha" --base main --wait 30 --interval 0 \
    "${mixed_args[@]}" --record "$record_dir" 2>"${test_tmp}/stderr")" || rc=$?
err="$(cat "${test_tmp}/stderr")"
expect "candidate policy" 17 "unsettled-cycle"
no_put "candidate policy"
for flag in --advisory --finder-class --gates; do
    reset
    run_default "$flag" codex-cloud
    expect "caller class flag $flag" 2 "unrecognised argument"
    [ ! -s "$log" ] || fail "caller class flag $flag reached gh"
done

echo "==> an advisory state is still structurally guarded"
for filter in '.repo = "other/repo"' '.pr = 8' '.version = 99' '.head = "nope"'; do
    reset
    finder_record
    mixed_states
    jq -c "$filter" "${fixtures}/greptile.json" >"${fixtures}/greptile.next"
    mv "${fixtures}/greptile.next" "${fixtures}/greptile.json"
    set_mixed_args
    run_default "${mixed_args[@]}" --record "$record_dir"
    expect "advisory structure ($filter)" 17 "unsettled-cycle"
    no_put "advisory structure ($filter)"
done

echo "==> a foreign-run advisory state keeps the receipt guard"
reset
finder_record
mixed_states
jq -c '.run_id = "run-other"' "${fixtures}/greptile.json" >"${fixtures}/greptile.next"
mv "${fixtures}/greptile.next" "${fixtures}/greptile.json"
set_mixed_args
run_default "${mixed_args[@]}" --record "$record_dir"
expect "foreign-run advisory" 17 "integration-receipt-required"
no_put "foreign-run advisory"

echo "==> a mixed catch-up keeps retarget, concurrent-push and provenance refusals"
reset
finder_record
mixed_states
set_mixed_args
pr_json "$head_sha" release >"${fixtures}/pr-1.json"
run_default "${mixed_args[@]}" --record "$record_dir"
expect "mixed retarget" 14 "base-retargeted"
no_put "mixed retarget"
reset
finder_record
mixed_states
set_mixed_args
pr_json "$other_sha" main >"${fixtures}/pr-1.json"
run_default "${mixed_args[@]}" --record "$record_dir"
expect "mixed concurrent push" 12 "a newer push"
no_put "mixed concurrent push"
reset
finder_record
mixed_states
set_mixed_args
pr_json "$other_sha" main >"${fixtures}/pr-2.json"
commit_json "$base_oid" "$head_sha" GitHub true >"${fixtures}/commit.json"
run_default "${mixed_args[@]}" --record "$record_dir"
expect "mixed push during request" 12 "not this catch-up"
reset
finder_record
mixed_states
set_mixed_args
commit_json "$head_sha" "$base_oid" GitHub false >"${fixtures}/commit.json"
run_default "${mixed_args[@]}" --record "$record_dir"
expect "mixed unsigned merge" 12 "GitHub did not make it"

echo "==> the projection extends configuration with the run's finder selection"
reset
finder_record 6 . '.finder_selection = [{stage:"integration",effective:[{finder:"gemini"}]}]'
projection="$(node "${repo_root}/ai/skills/universal/dev-flow-support/assets/lib/integration-finder-requirements.mjs" \
    classify --record "$record_dir" --repo o/r --pr 7 gemini greptile codex-cloud)" ||
    fail "classify refused a selected finder"
[ "$(jq -c . <<<"$projection")" = '{"classes":{"gemini":"required","greptile":"advisory","codex-cloud":"required"},"required":["codex-cloud","gemini"]}' ] ||
    fail "unexpected projection: $projection"
if node "${repo_root}/ai/skills/universal/dev-flow-support/assets/lib/integration-finder-requirements.mjs" \
    classify --record "$record_dir" --repo o/other --pr 7 greptile >/dev/null 2>&1; then
    fail "classify accepted a record bound to another repository"
fi
finder_record 6 . '.pr_bindings = [{number:7,url:"not a url"}]'
rc=0
err="$(node "${repo_root}/ai/skills/universal/dev-flow-support/assets/lib/integration-finder-requirements.mjs" \
    classify --record "$record_dir" --repo o/r --pr 7 greptile 2>&1 >/dev/null)" || rc=$?
[ "$rc" -eq 1 ] || fail "classify accepted a malformed bound URL (rc $rc)"
[ "$err" = "the run record is not bound to o/r#7" ] || fail "malformed bound URL reported: $err"

echo "==> a clean catch-up prints GitHub's merge head"
reset
run_default
expect "clean catch-up" 0 ""
[ "$out" = "$new_sha" ] || fail "clean catch-up printed '$out', not $new_sha"
grep -qxF "api --method PUT repos/o/r/pulls/7/update-branch -f expected_head_sha=${head_sha}" "$log" ||
    fail "the PUT was not guarded by the captured head: $(cat "$log")"
[ "$(grep -c -- '--method PUT' "$log")" -eq 1 ] || fail "more than one PUT: $(cat "$log")"
! grep -Eqi 'rebase|update_method|updateMethod|graphql' "$log" ||
    fail "the request carried a rebase mode or GraphQL: $(cat "$log")"
grep -qxF "api --method GET repos/o/r/commits/${new_sha}" "$log" ||
    fail "the new head's provenance was not read: $(cat "$log")"

echo "==> every rebase spelling is refused before any gh call"
for flag in --rebase "--update-method rebase" --update-method=rebase "--method rebase" --method=REBASE; do
    reset
    # shellcheck disable=SC2086 # the flag and its value are split on purpose
    run_default $flag
    expect "rebase ($flag)" 2 "merge mode only"
    [ ! -s "$log" ] || fail "rebase ($flag) reached gh: $(cat "$log")"
done

echo "==> usage errors and unknown flags are refused"
reset
run_helper
expect "no arguments" 2 "Usage"
run_helper --repo o/r --pr 7 --head short --base main
expect "malformed head" 2 "40-hex"
run_helper --repo o/r --pr 7 --head "$head_sha"
expect "missing base" 2 "--base is required"
run_default --force
expect "unknown flag" 2 "unrecognised argument"
run_default --state
expect "missing state value" 2 "Usage"
run_default --state ''
expect "empty state value" 2 "--state requires"
[ ! -s "$log" ] || fail "a refused invocation reached gh: $(cat "$log")"

echo "==> a retarget before the request stops without a PUT"
reset
pr_json "$head_sha" release >"${fixtures}/pr-1.json"
run_default
expect "retarget before" 14 "base-retargeted"
no_put "retarget before"

echo "==> a head that moved before the request is stale, without a PUT"
reset
pr_json "$other_sha" main >"${fixtures}/pr-1.json"
run_default
expect "moved before" 12 "newer push"
no_put "moved before"

echo "==> a PR that is not open is refused, without a PUT"
reset
pr_json "$head_sha" main CLOSED >"${fixtures}/pr-1.json"
run_default
expect "closed PR" 16 "not open"
no_put "closed PR"

echo "==> a PR that is ready for review is refused unless the maintainer asked"
# Challenge round 2: a promoted PR is caught up only on the maintainer's
# request, so the default refuses it before any write.
reset
pr_json "$head_sha" main OPEN false >"${fixtures}/pr-1.json"
run_default
expect "non-draft without the flag" 15 "catch-up requires"
no_put "non-draft without the flag"
reset
pr_json "$head_sha" main OPEN false >"${fixtures}/pr-1.json"
pr_json "$new_sha" main OPEN false >"${fixtures}/pr-2.json"
run_default --issue 42 --maintainer-requested
expect "non-draft with the flag" 0 ""
[ "$out" = "$new_sha" ] || fail "non-draft with the flag printed '$out'"
grep -qF -- '--method PUT' "$log" || fail "non-draft with the flag sent no PUT: $(cat "$log")"
reset
pr_json "$head_sha" main OPEN false >"${fixtures}/pr-1.json"
pr_json "$new_sha" main OPEN false >"${fixtures}/pr-2.json"
run_default --issue 42 --queue-head-upkeep "queue head authorized under ruling 53"
expect "orchestrator queue-head upkeep" 0 "queue head authorized under ruling 53"
[ "$out" = "$new_sha" ] || fail "queue-head upkeep printed '$out'"
grep -qF -- '--method PUT' "$log" || fail "queue-head upkeep sent no PUT"
for missing_reason in missing blank flag; do
    reset
    case "$missing_reason" in
    missing) run_default --queue-head-upkeep ;;
    blank) run_default --queue-head-upkeep "   " ;;
    flag) run_default --queue-head-upkeep --maintainer-requested ;;
    esac
    expect "queue-head upkeep $missing_reason reason" 2 "requires a reason"
    no_put "queue-head upkeep $missing_reason reason"
done
reset
jq -c 'del(.isDraft)' "${fixtures}/pr-1.json" >"${fixtures}/p" && mv "${fixtures}/p" "${fixtures}/pr-1.json"
run_default
expect "missing isDraft" 13 "isDraft"
no_put "missing isDraft"

echo "==> an unreadable PR is indeterminate, without a PUT"
reset
printf '1\n' >"${fixtures}/pr-view-exit"
run_default
expect "unreadable PR" 13 "cannot read"
no_put "unreadable PR"

echo "==> the API's answers are classified"
classify() {
    # $1 label, $2 gh stderr, $3 expected rc, $4 stderr token
    reset
    rm -f "${fixtures}/put-out"
    printf '%s\n' "$2" >"${fixtures}/put-err"
    printf '1\n' >"${fixtures}/put-exit"
    run_default
    expect "$1" "$3" "$4"
    [ "$(grep -c 'pr view' "$log")" -eq 1 ] || fail "$1: the head was polled after a failed request: $(cat "$log")"
}
classify "expected-head refusal" "gh: expected head sha didn't match current head ref. (HTTP 422)" 12 "stale-head"
classify "merge conflict" "gh: merge conflict between base and head (HTTP 422)" 11 "conflict"
# Only a recognized merge refusal falls back (10, 11); every other 4xx is 16.
classify "ruleset refusal" "gh: Repository rule violations found (HTTP 422)" 10 "ruleset"
# A merge-commit ban (linear history) rejects a local merge too: no fallback.
classify "merge-commit ban" "gh: This branch must not contain merge commits. (HTTP 422)" 16 "no fallback"
classify "linear-history ruleset" "gh: Repository rule violations found: This branch must not contain merge commits. (HTTP 422)" 16 "no fallback"
classify "permission refusal" "gh: Resource not accessible by integration (HTTP 403)" 16 "no fallback"
classify "rate limit" "gh: API rate limit exceeded for user ID 1. (HTTP 403)" 16 "no fallback"
classify "authentication failure" "gh: Bad credentials (HTTP 401)" 16 "no fallback"
classify "unknown 422" "gh: Validation Failed (HTTP 422)" 16 "no fallback"
classify "server error" "gh: Server Error (HTTP 502)" 13 "indeterminate"
classify "transport error" "error connecting to api.github.com" 13 "do not request again"

echo "==> a PR GitHub reports already level prints the captured head"
reset
rm -f "${fixtures}/put-out"
printf '%s\n' "gh: There are no new commits on the base branch. (HTTP 422)" >"${fixtures}/put-err"
printf '1\n' >"${fixtures}/put-exit"
run_default
expect "already level" 0 "level"
[ "$out" = "$head_sha" ] || fail "already level printed '$out'"

echo "==> a head still unmoved when the wait ends is indeterminate"
reset
rm -f "${fixtures}/pr-2.json"
run_helper --repo o/r --pr 7 --head "$head_sha" --base main --wait 0 --interval 0
expect "unmoved head" 13 "do not request again"
[ -z "$out" ] || fail "unmoved head printed '$out'"

echo "==> a head that moves within the wait is accepted"
reset
pr_json "$head_sha" main >"${fixtures}/pr-2.json"
pr_json "$new_sha" main >"${fixtures}/pr-3.json"
run_helper --repo o/r --pr 7 --head "$head_sha" --base main --wait 5 --interval 0
expect "late move" 0 ""
[ "$out" = "$new_sha" ] || fail "late move printed '$out'"

echo "==> the wait is bounded by wall clock even when a read is slow"
# P2 of challenge round 1: the wait used to be a sum of sleeps, so one read
# that hung added its whole duration on top. The second read hangs for 30s and
# would then report the moved head; a deadline that holds cuts it short at the
# time left and reports indeterminate well before that.
reset
printf '30\n' >"${fixtures}/pr-slow"
started=$(date +%s)
run_helper --repo o/r --pr 7 --head "$head_sha" --base main --wait 2 --interval 0
elapsed=$(($(date +%s) - started))
expect "slow read" 13 "do not request again"
[ "$elapsed" -lt 15 ] || fail "slow read: the wait ran ${elapsed}s past a 2s deadline"

echo "==> a promotion while the merge ran is reported"
# Challenge round 3: the draft check repeats after the request.
reset
pr_json "$new_sha" main OPEN false >"${fixtures}/pr-2.json"
run_default
expect "promoted mid-call" 15 "promoted while update-branch ran"
[ -z "$out" ] || fail "promoted mid-call printed '$out'"
reset
pr_json "$new_sha" main OPEN false >"${fixtures}/pr-2.json"
run_default --maintainer-requested
expect "promoted mid-call, maintainer-requested" 0 ""

echo "==> no timeout tool on PATH fails closed before any GitHub call"
# Challenge round 3: without timeout/gtimeout a read cannot be cut short, so
# the helper refuses to run rather than wait without a bound. The PATH holds
# only the tools the helper needs before that check, plus the gh stub.
reset
nt_bin="${test_tmp}/no-timeout-bin"
mkdir -p "$nt_bin"
ln -sf "${bin_dir}/gh" "${nt_bin}/gh"
for tool in bash jq grep cat tr date sleep mktemp rm head; do
    ln -sf "$(command -v "$tool")" "${nt_bin}/${tool}"
done
rc=0
out="$(PATH="$nt_bin" GH_LOG="$log" GH_FIXTURES="$fixtures" \
    "$(command -v bash)" "$helper" --repo o/r --pr 7 --head "$head_sha" --base main \
    --wait 0 --interval 0 2>"${test_tmp}/stderr")" || rc=$?
err="$(cat "${test_tmp}/stderr")"
expect "no timeout tool" 13 "neither timeout nor gtimeout"
[ ! -s "$log" ] || fail "no timeout tool reached gh: $(cat "$log")"

echo "==> a retarget while the merge ran stops"
reset
pr_json "$new_sha" release >"${fixtures}/pr-2.json"
run_default
expect "retarget during" 14 "base-retargeted"

echo "==> the base tip comes from the branch, not the PR's stale baseRefOid"
# Integration cycle 1 (P1, observed on PR #1377): baseRefOid stays at the base
# of the last head update. Every fixture's PR carries a stale baseRefOid; this
# one asserts the merge against the branch tip is accepted and the tip was read
# from refs/heads/<base> before the PUT.
reset
run_default
expect "stale baseRefOid" 0 ""
[ "$out" = "$new_sha" ] || fail "stale baseRefOid printed '$out'"
ref_line="$(grep -n 'git/ref/heads/main' "$log" | head -n 1 | cut -d: -f1)"
put_line="$(grep -n -- '--method PUT' "$log" | head -n 1 | cut -d: -f1)"
[ -n "$ref_line" ] && [ -n "$put_line" ] && [ "$ref_line" -lt "$put_line" ] ||
    fail "the base tip was not read from refs/heads/main before the PUT: $(cat "$log")"

echo "==> a base that advanced during the request is accepted"
reset
commit_json "$head_sha" "$advanced_sha" GitHub true >"${fixtures}/commit.json"
compare_json "$base_oid" "$advanced_sha" ahead
ref_json "$advanced_sha" >"${fixtures}/ref-2.json"
compare_json "$advanced_sha" "$advanced_sha" identical
run_default
expect "base advanced during the request" 0 ""
[ "$out" = "$new_sha" ] || fail "base advanced during the request printed '$out'"

echo "==> an unreadable base tip is indeterminate, without a PUT"
reset
printf '1\n' >"${fixtures}/ref-exit"
run_default
expect "unreadable base tip" 13 "cannot read the tip of main"
no_put "unreadable base tip"

echo "==> a head that is not GitHub's catch-up is a newer push"
reset
commit_json "$other_sha" "$base_oid" GitHub true >"${fixtures}/commit.json"
run_default
expect "wrong first parent" 12 "not this catch-up"
reset
commit_json "$head_sha" "$other_sha" GitHub true >"${fixtures}/commit.json"
compare_json "$base_oid" "$other_sha" diverged
run_default
expect "second parent unrelated to the base" 12 "does not descend"
reset
commit_json "$head_sha" "$advanced_sha" GitHub true >"${fixtures}/commit.json"
compare_json "$base_oid" "$advanced_sha" ahead
ref_json "$base_oid" >"${fixtures}/ref-2.json"
compare_json "$advanced_sha" "$base_oid" behind
run_default
expect "descendant no longer on the base" 12 "is not on main"
reset
commit_json "$head_sha" "$other_sha" GitHub true >"${fixtures}/commit.json"
run_default
expect "uncomparable second parent" 13 "cannot compare"
reset
jq -c '.parents = [{sha:"'"$head_sha"'"}]' "${fixtures}/commit.json" >"${fixtures}/c" && mv "${fixtures}/c" "${fixtures}/commit.json"
run_default
expect "single parent" 12 "not this catch-up"
reset
commit_json "$head_sha" "$base_oid" "Some Writer" true >"${fixtures}/commit.json"
run_default
expect "foreign committer" 12 "GitHub did not make it"
reset
commit_json "$head_sha" "$base_oid" GitHub false >"${fixtures}/commit.json"
run_default
expect "unsigned merge" 12 "GitHub did not make it"
reset
rm -f "${fixtures}/commit.json"
run_default
expect "unreadable commit" 13 "provenance"

echo "==> the skill wires the helper in"
skill_flat="$(tr '\n' ' ' <"$skill_md" | tr -s ' ')"
# A GitHub write is never pre-approved: the helper stays behind the prompt.
case "$skill_flat" in
*'assets/update-branch.sh:*)'*) fail "SKILL.md pre-approves update-branch.sh in allowed-tools" ;;
esac
for needle in \
    'Use the same helper with `--maintainer-requested`' \
    '(`assets/update-branch.sh`, a GitHub write that moves the head)' \
    'assets/update-branch.sh --repo <repo> --pr <n>' \
    '**Settle before catching up.** When a required finder'"'"'s cycle or carry attests the current head' \
    'require its clean result before the catch-up moves the head' \
    'git rev-parse --path-format=absolute --git-path' \
    'integrate-codex/<owner>/<repo>/<pr>.json' \
    'Pass one `--state` per configured PR-side finder' \
    'Pass `--state` only once this run has reserved its own cycle' \
    'At integration cap 0 or before this run' \
    'state left by an earlier run must not block reconciliation' \
    'A cycle for a superseded head does not block reconciliation' \
    '--state "$state_file"' \
    '17 unsettled cycle' \
    'against the run record'"'"'s own resolved policy' \
    'prints `advisory-unsettled` and does not block' \
    'refuses with `advisory-cycle-open` (17)' \
    'stops at `head-changed` and reads no further evidence' \
    'Catch-up waits until every advisory cycle has reached its own finder'"'"'s terminal completion signal, or has been settled through that finder'"'"'s documented path.' \
    '(`release` accepts only a Codex reservation)' \
    'The caller cannot choose the class.' \
    'every state is guarded as required' \
    '`required-state-missing` (17) unless a present, readable `--state` names every required finder.' \
    'such a cycle blocks catch-up until a non-gating cycle can be receipted (harmon-devkit#1944)' \
    'independently of cycle receipts' \
    '**Standing routine catch-up authorization.**' \
    'The live handoff check still runs on the new head' \
    'A server-side catch-up spends no remediation round.' \
    'neither of them the run record' \
    'through any number of catch-ups' \
    'A promoted PR'"'"'s catch-up passes both `--record` and `--state`.' \
    'it proves the review again on **every** call, the first included' \
    '`carry` may run before CI has finished' \
    'A run that ended by promotion takes no receipt' \
    'So `merge-ready` comes off before the call, or at once after a refusal' \
    'that spent its budget on an earlier head owes nothing' \
    'and once more directly before the first write' \
    'A diff that the base alone changed is caught by the `carry` after that catch-up, on the first call and on later ones.' \
    'The receipt on the current head is for an open run only. A run that ended by promotion takes no receipt' \
    'A draft status that changes in between ends with 12 (`draft-changed`)' \
    'Only where the answer says that no GitHub write was made can the call be repeated.' \
    'the record, the checker state and the call name the same PR' \
    'It does not detect a checker state that somebody edited by hand, and neither does the readiness gate.' \
    'A given `--record` that holds no readable `run.json` refuses every call' \
    '| `promoted-carry-required` | run `carry` for this head;' \
    '`- Base catch-up: <captured head> → <new head> (update-branch)`'; do
    case "$skill_flat" in
    *"$needle"*) ;;
    *) fail "SKILL.md lost: $needle" ;;
    esac
done
# Every refusal of a promoted catch-up has its row, with a next step.
refusals="$(grep -Eoh '(finish |`)promoted-[a-z-]+' "$helper" \
    "${repo_root}/ai/skills/universal/dev-flow-support/assets/lib/integrator-review-authority.mjs" | grep -Eo 'promoted-[a-z-]+' | sort -u)"
[ "$(wc -l <<<"$refusals")" -ge 10 ] || fail "the promoted refusals were not found: $refusals"
for refusal in required-state-missing unsettled-cycle $refusals; do
    grep -Eq "^\| .*\`$refusal\`.* \| .+ \|$" "$skill_md" || fail "SKILL.md names no next step for $refusal"
done

echo "==> #1952: catching up a promoted PR fires unpromote (clearing merge-ready on issue and PR)"
(
    ub_assets="${test_tmp}/ub-repo/ai/skills/universal/integrate/assets"
    ub_tw="${test_tmp}/ub-repo/ai/skills/universal/track-work/assets"
    ub_bin="${test_tmp}/ub-bin"
    ub_state="${test_tmp}/ub-state.json"
    mkdir -p "$ub_assets" "$ub_tw" "$ub_bin"
    cp "${repo_root}/ai/skills/universal/integrate/assets/update-branch.sh" "$ub_assets/"
    cp "${repo_root}/ai/skills/universal/track-work/assets/lifecycle-labels.sh" \
        "${repo_root}/ai/skills/universal/track-work/assets/clear-stage-integration.sh" \
        "${repo_root}/ai/skills/universal/track-work/assets/release-claim.sh" \
        "$ub_tw/"
    chmod +x "$ub_assets/"*.sh "$ub_tw/"*.sh
    cat >"$ub_bin/gh" <<'PYGH'
#!/usr/bin/env python3
import json, os, sys
st_path = os.environ["UB_STATE"]
argv = sys.argv[1:]
with open(st_path, "r", encoding="utf-8") as fh:
    st = json.load(fh)
def flag_vals(args, name):
    return [args[i + 1] for i, t in enumerate(args) if t == name and i + 1 < len(args)]
if argv[:2] == ["pr", "view"]:
    num = argv[2]
    if num == "7":
        st["pr_views"] += 1
        with open(st_path, "w", encoding="utf-8") as fh: json.dump(st, fh)
        view = st["pr7_after"] if (st["pr_views"] >= 2 and st.get("moved", True)) else st["pr7_before"]
        print(json.dumps(view))
    else:
        print(json.dumps(st["pr8"]))
elif argv[:2] == ["pr", "list"]:
    print(json.dumps([{"number": 7, "headRefName": "42-feat", "isCrossRepository": False}]))
elif argv[:2] == ["pr", "edit"]:
    num = argv[2]
    target = st["pr7_after"] if num == "7" else st["pr8"]
    for l in flag_vals(argv, "--remove-label"):
        target["labels"] = [x for x in target["labels"] if x["name"].lower() != l.lower()]
    st["pr7_before"]["labels"] = st["pr7_after"]["labels"]
    with open(st_path, "w", encoding="utf-8") as fh: json.dump(st, fh)
elif argv[:2] == ["issue", "view"]:
    print(json.dumps(st["issue"]))
elif argv[:2] == ["issue", "edit"]:
    if st.get("fail_issue_edit"):
        sys.exit(1)
    for l in flag_vals(argv, "--remove-label"):
        st["issue"]["labels"] = [x for x in st["issue"]["labels"] if x["name"].lower() != l.lower()]
    with open(st_path, "w", encoding="utf-8") as fh: json.dump(st, fh)
elif argv[:2] == ["label", "list"]:
    print(json.dumps([{"name": "merge-ready"}, {"name": "parked"}]))
elif argv[0] == "api" and "--method" in argv:
    m_idx = argv.index("--method")
    method = argv[m_idx + 1]
    endpoint = next((a for a in argv[m_idx + 2:] if not a.startswith("-")), "")
    if method == "PUT":
        st["puts"] = st.get("puts", 0) + 1
        with open(st_path, "w", encoding="utf-8") as fh: json.dump(st, fh)
        if st.get("fail_put"):
            sys.exit(1)
        if st.get("no_new_commits"):
            sys.stderr.write("gh: There are no new commits between base branch 'main' and head branch '42-feat'. (HTTP 422)\n")
            sys.exit(1)
        print('{"message":"Updating pull request branch."}')
    elif "git/ref/heads/" in endpoint:
        print(json.dumps({"ref": "refs/heads/main", "object": {"sha": st["base_oid"]}}))
    elif "/commits/" in endpoint:
        if st.get("fail_commit"):
            sys.exit(1)
        print(json.dumps(st["commit"]))
    else:
        sys.exit(1)
else:
    sys.exit(1)
PYGH
    chmod +x "$ub_bin/gh"
    write_ub_state() {
        local draft="$1" moved="$2" no_new="$3"
        cat >"$ub_state" <<JSON
{"pr_views":0,"moved":$moved,"no_new_commits":$no_new,"base_oid":"$base_oid","issue":{"state":"OPEN","labels":[{"name":"merge-ready"}],"assignees":[],"closedByPullRequestsReferences":[{"number":7,"repository":{"owner":{"login":"o"},"name":"r"}},{"number":8,"repository":{"owner":{"login":"o"},"name":"r"}}]},"pr7_before":{"number":7,"state":"OPEN","isDraft":$draft,"isCrossRepository":false,"headRefName":"42-feat","headRefOid":"$head_sha","baseRefName":"main","baseRefOid":"$stale_base_oid","labels":[{"name":"merge-ready"}]},"pr7_after":{"number":7,"state":"OPEN","isDraft":$draft,"isCrossRepository":false,"headRefName":"42-feat","headRefOid":"$new_sha","baseRefName":"main","baseRefOid":"$stale_base_oid","labels":[{"name":"merge-ready"}]},"pr8":{"number":8,"state":"OPEN","isDraft":false,"isCrossRepository":false,"headRefName":"42-other","headRefOid":"$head_sha","labels":[{"name":"merge-ready"}]},"commit":{"sha":"$new_sha","parents":[{"sha":"$head_sha"},{"sha":"$base_oid"}],"commit":{"committer":{"name":"GitHub","email":"noreply@github.com"},"verification":{"verified":true}}}}
JSON
    }
    # 1. Promoted catch-up fires unpromote on issue #42 and PR #7 only (preserving sibling PR #8).
    write_ub_state false true false
    out_ub="$(PATH="$ub_bin:$PATH" UB_STATE="$ub_state" "$ub_assets/update-branch.sh" \
        --repo o/r --pr 7 --issue 42 --head "$head_sha" --base main --queue-head-upkeep "queue head upkeep" --wait 5 --interval 0 2>"${test_tmp}/ub.err")"
    [ "$out_ub" = "$new_sha" ] || fail "promoted catch-up printed '$out_ub'"
    jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.pr7_after.labels[]; .name != "merge-ready") and any(.pr8.labels[]; .name == "merge-ready")' "$ub_state" >/dev/null ||
        fail "promoted catch-up did not unpromote #42/#7 while preserving sibling #8: $(cat "$ub_state")"
    # 2. H3 precondition: unpromote runs before PUT, so even no-new-commits on promoted PR withdraws merge-ready.
    write_ub_state false false true
    out_ub="$(PATH="$ub_bin:$PATH" UB_STATE="$ub_state" "$ub_assets/update-branch.sh" \
        --repo o/r --pr 7 --issue 42 --head "$head_sha" --base main --queue-head-upkeep "queue head upkeep" --wait 5 --interval 0 2>"${test_tmp}/ub.err")"
    [ "$out_ub" = "$head_sha" ] || fail "no-new-commits printed '$out_ub'"
    jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.pr7_after.labels[]; .name != "merge-ready")' "$ub_state" >/dev/null ||
        fail "H3 precondition must withdraw merge-ready before PUT even on no-new-commits"
    # 3. Draft catch-up does not run unpromote.
    write_ub_state true true false
    out_ub="$(PATH="$ub_bin:$PATH" UB_STATE="$ub_state" "$ub_assets/update-branch.sh" \
        --repo o/r --pr 7 --issue 42 --head "$head_sha" --base main --wait 5 --interval 0 2>"${test_tmp}/ub.err")"
    [ "$out_ub" = "$new_sha" ] || fail "draft catch-up printed '$out_ub'"
    jq -e 'any(.issue.labels[]; .name == "merge-ready") and any(.pr7_after.labels[]; .name == "merge-ready")' "$ub_state" >/dev/null ||
        fail "draft catch-up must not run unpromote"
    # 4. F5: canonical <common>/dev-flow-v2/runs/<unprefixed-run-id> with Refs-only PR resolves issue from <common>/dev-flow-v2/slates/<slate>/plan.json.
    f5_repo="${test_tmp}/ub-f5-repo"
    git init -q -b main "$f5_repo"
    f5_common="$(git -C "$f5_repo" rev-parse --path-format=absolute --git-common-dir)"
    f5_rec="${f5_common}/dev-flow-v2/runs/custom-unprefixed-id"
    f5_slate_dir="${f5_common}/dev-flow-v2/slates/s-ub"
    mkdir -p "$f5_rec" "$f5_slate_dir"
    printf '{"run_id":"custom-unprefixed-id"}\n' >"$f5_rec/run.json"
    printf 's-ub\n' >"$f5_rec/owner-slate"
    jq -n '{"schema":1,"slate_id":"s-ub","revisions":[{"seq":0,"plan":{"lanes":[{"lane":"l42","issue":42,"branch":"42-feat","run_id":"custom-unprefixed-id"}]}}]}' \
        >"$f5_slate_dir/plan.json"
    write_ub_state false true false
    jq '.issue.closedByPullRequestsReferences = [] | .pr7_before.closingIssuesReferences = [] | .pr7_after.closingIssuesReferences = []' \
        "$ub_state" >"${ub_state}.f5" && mv "${ub_state}.f5" "$ub_state"
    out_f5="$(cd "$f5_repo" && PATH="$ub_bin:$PATH" UB_STATE="$ub_state" "$ub_assets/update-branch.sh" \
        --repo o/r --pr 7 --record "$f5_rec" --head "$head_sha" --base main --queue-head-upkeep "queue head upkeep" --wait 5 --interval 0 2>"${test_tmp}/ub-f5.err")"
    [ "$out_f5" = "$new_sha" ] || fail "F5 Refs-only canonical-record catch-up printed '$out_f5'"
    jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.pr7_after.labels[]; .name != "merge-ready")' "$ub_state" >/dev/null ||
        fail "F5 canonical-record catch-up did not resolve issue from plan.json and remove merge-ready: $(cat "$ub_state") (stderr: $(cat "${test_tmp}/ub-f5.err"))"

    # 5. G1a: promoted PR with unresolvable issue refuses with exit 13 and sends NO update PUT.
    write_ub_state false true false
    jq '.issue.closedByPullRequestsReferences = [] | .pr7_before.closingIssuesReferences = [] | .pr7_after.closingIssuesReferences = []' \
        "$ub_state" >"${ub_state}.g1a" && mv "${ub_state}.g1a" "$ub_state"
    g1a_rc=0
    g1a_out="$(PATH="$ub_bin:$PATH" UB_STATE="$ub_state" "$ub_assets/update-branch.sh" \
        --repo o/r --pr 7 --head "$head_sha" --base main --queue-head-upkeep "queue head upkeep" --wait 5 --interval 0 2>"${test_tmp}/ub-g1a.err")" || g1a_rc=$?
    [ "$g1a_rc" -eq 13 ] || fail "G1a unresolvable-issue promoted PR must exit 13 (got $g1a_rc): $(cat "${test_tmp}/ub-g1a.err")"
    [ "$(jq -r '.puts // 0' "$ub_state")" -eq 0 ] || fail "G1a unresolvable-issue promoted PR must send zero PUT requests"
    jq -e 'any(.issue.labels[]; .name == "merge-ready") and any(.pr7_after.labels[]; .name == "merge-ready")' "$ub_state" >/dev/null ||
        fail "G1a unresolvable-issue refusal should not touch labels"

    # 6. H3/G1b: promoted catch-up where commit read fails -> exit 13 AND merge-ready already removed.
    write_ub_state false true false
    jq '.fail_commit = true' "$ub_state" >"${ub_state}.g1b" && mv "${ub_state}.g1b" "$ub_state"
    g1b_rc=0
    g1b_out="$(PATH="$ub_bin:$PATH" UB_STATE="$ub_state" "$ub_assets/update-branch.sh" \
        --repo o/r --pr 7 --issue 42 --head "$head_sha" --base main --queue-head-upkeep "queue head upkeep" --wait 5 --interval 0 2>"${test_tmp}/ub-g1b.err")" || g1b_rc=$?
    [ "$g1b_rc" -eq 13 ] || fail "G1b commit-read-failed catch-up must exit 13 (got $g1b_rc): $(cat "${test_tmp}/ub-g1b.err")"
    jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.pr7_after.labels[]; .name != "merge-ready")' "$ub_state" >/dev/null ||
        fail "G1b commit-read failure left merge-ready attached: $(cat "$ub_state")"

    # 7. H3 retarget (exit 14) on promoted PR -> merge-ready already removed before PUT.
    write_ub_state false true false
    jq '.pr7_after.baseRefName = "release"' "$ub_state" >"${ub_state}.h3ret" && mv "${ub_state}.h3ret" "$ub_state"
    h3ret_rc=0
    PATH="$ub_bin:$PATH" UB_STATE="$ub_state" "$ub_assets/update-branch.sh" \
        --repo o/r --pr 7 --issue 42 --head "$head_sha" --base main --queue-head-upkeep "queue head upkeep" --wait 5 --interval 0 >/dev/null 2>"${test_tmp}/ub-h3ret.err" || h3ret_rc=$?
    [ "$h3ret_rc" -eq 14 ] || fail "H3 retarget on promoted PR must exit 14 (got $h3ret_rc): $(cat "${test_tmp}/ub-h3ret.err")"
    jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.pr7_after.labels[]; .name != "merge-ready")' "$ub_state" >/dev/null ||
        fail "H3 retarget left merge-ready attached: $(cat "$ub_state")"

    # 8. H3 lost-PUT/timeout (exit 13) on promoted PR -> merge-ready already removed before PUT.
    write_ub_state false false false
    jq '.fail_put = true' "$ub_state" >"${ub_state}.h3put" && mv "${ub_state}.h3put" "$ub_state"
    h3put_rc=0
    PATH="$ub_bin:$PATH" UB_STATE="$ub_state" "$ub_assets/update-branch.sh" \
        --repo o/r --pr 7 --issue 42 --head "$head_sha" --base main --queue-head-upkeep "queue head upkeep" --wait 0 --interval 0 >/dev/null 2>"${test_tmp}/ub-h3put.err" || h3put_rc=$?
    [ "$h3put_rc" -eq 13 ] || fail "H3 lost-PUT on promoted PR must exit 13 (got $h3put_rc): $(cat "${test_tmp}/ub-h3put.err")"
    jq -e 'all(.issue.labels[]; .name != "merge-ready") and all(.pr7_after.labels[]; .name != "merge-ready")' "$ub_state" >/dev/null ||
        fail "H3 lost-PUT left merge-ready attached: $(cat "$ub_state")"

    # 9. H3 unpromote failure on promoted PR -> exit 13 AND zero PUT requests sent.
    write_ub_state false true false
    jq '.fail_issue_edit = true' "$ub_state" >"${ub_state}.h3unp" && mv "${ub_state}.h3unp" "$ub_state"
    h3unp_rc=0
    PATH="$ub_bin:$PATH" UB_STATE="$ub_state" "$ub_assets/update-branch.sh" \
        --repo o/r --pr 7 --issue 42 --head "$head_sha" --base main --queue-head-upkeep "queue head upkeep" --wait 5 --interval 0 >/dev/null 2>"${test_tmp}/ub-h3unp.err" || h3unp_rc=$?
    [ "$h3unp_rc" -eq 13 ] || fail "H3 unpromote-failed promoted PR must exit 13 (got $h3unp_rc): $(cat "${test_tmp}/ub-h3unp.err")"
    [ "$(jq -r '.puts // 0' "$ub_state")" -eq 0 ] || fail "H3 unpromote-failed promoted PR must send zero PUT requests"

    # 10. J1/K1: promoted cross-repository PR with empty closingIssuesReferences and no --issue/--record
    # skips the promoted-PR label block, emits NOTE, and still reaches PUT (exit 0), while G1a above
    # confirms same-repository promoted PR with unresolved issue still refuses exit 13 with zero PUTs.
    write_ub_state false true false
    jq '.issue.closedByPullRequestsReferences = [] | .pr7_before.closingIssuesReferences = [] | .pr7_after.closingIssuesReferences = [] | .pr7_before.isCrossRepository = true | .pr7_after.isCrossRepository = true' \
        "$ub_state" >"${ub_state}.j1" && mv "${ub_state}.j1" "$ub_state"
    j1_ub_out="$(PATH="$ub_bin:$PATH" UB_STATE="$ub_state" "$ub_assets/update-branch.sh" \
        --repo o/r --pr 7 --head "$head_sha" --base main --maintainer-requested --wait 5 --interval 0 2>"${test_tmp}/ub-j1.err")"
    [ "$j1_ub_out" = "$new_sha" ] || fail "K1 promoted cross-repository PR catch-up printed '$j1_ub_out': $(cat "${test_tmp}/ub-j1.err")"
    [ "$(jq -r '.puts // 0' "$ub_state")" -eq 1 ] || fail "K1 promoted cross-repository PR must reach PUT once"
    grep -Fq "NOTE:" "${test_tmp}/ub-j1.err" || fail "K1 promoted cross-repository PR must log NOTE on stderr: $(cat "${test_tmp}/ub-j1.err")"
    jq -e 'any(.issue.labels[]; .name == "merge-ready") and any(.pr7_after.labels[]; .name == "merge-ready")' "$ub_state" >/dev/null ||
        fail "K1 promoted cross-repository PR must not mutate same-repo labels: $(cat "$ub_state")"
)

echo "PASS: update-branch.sh"
