#!/usr/bin/env bash
# test-groom-skill.sh — unit-test the groom skill's contract scripts. Fully
# offline: every `gh` call goes to a PATH-stubbed gh driven by fixture files,
# and the wrapper's model run goes to a PATH-stubbed claude.
#
# What this keeps honest (issue #1015's [CI] criteria):
#   - audit mode writes nothing to GitHub (dry-run never calls a stubbed gh
#     write); apply mode is refused without --execute AND GROOM_EXECUTE=1,
#     and every applied write is logged with its exact command
#   - the verdict vocabulary rejects a CLOSE-* row with empty evidence, an
#     unknown verdict, and a NEEDS-DECISION row with no question
#   - the report renders every required section, in order, and shows number
#     AND title for every close candidate
#   - the decision helper posts the dated comment, closes named siblings with
#     a pointer, and adds blocked-by edges
#   - bot-authored issues are refused for close/retitle/relabel
#
# Run via `task test:groom-skill`.
set -euo pipefail
cd "$(dirname "$0")/.."
exec </dev/null

verdicts="./ai/skills/universal/groom/assets/groom-verdicts.sh"
report="./ai/skills/universal/groom/assets/groom-report.sh"
apply="./ai/skills/universal/groom/assets/groom-apply.sh"
decide="./ai/skills/universal/groom/assets/groom-decide.sh"
wrapper="./ai/skills/universal/groom/assets/groom.sh"
repo="testowner/testrepo"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}

# Same sha256 fallback groom-decide.sh's own sha256_stream uses — reads a
# stream on stdin and prints only the hex digest, for tests that verify a
# logged body-sha256 suffix against the actual posted body.
test_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    else
        shasum -a 256 | awk '{print $1}'
    fi
}

# Resolve symlinks (macOS /var -> /private/var): the wrapper names its
# physical skill path, so expectations built under $tmp must match it.
tmp="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT
stub_dir="$tmp/fixtures"
mkdir -p "$tmp/bin" "$stub_dir"

cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${GH_STUB_LOG:?}"
case "${1:-} ${2:-}" in
"issue close")
    [ "${GH_STUB_FAIL_CLOSE:-0}" = 0 ] || exit 1
    ;;
"issue comment")
    [ -t 0 ] || cat >/dev/null
    ;;
"issue edit")
    if grep -qx 'issue edit --help' <<<"$*"; then
        printf '%s\n' '  --type string   Set the issue type by name'
        exit 0
    fi
    if [ "${GH_STUB_FAIL_BODY_EDIT:-0}" != 0 ] && grep -q -- '--body-file' <<<"$*"; then
        exit 1
    fi
    if [ ! -t 0 ]; then
        if grep -q -- '--body-file -' <<<"$*"; then
            cat >>"${GH_STUB_BODY_LOG:-/dev/null}"
        else
            cat >/dev/null
        fi
    fi
    ;;
"issue view")
    n="$3"
    # Simulates a concurrent edit landing between two live re-reads of the
    # SAME issue within one apply-plan invocation (pass 1's validation and
    # pass 2's write-adjacent re-check — challenge round 2 finding 4). Scoped
    # to --json title reads of one designated issue so it never perturbs the
    # bot-ownership (--json author) reads every other test relies on.
    if [ -n "${GH_STUB_RACE_ISSUE:-}" ] && [ "$n" = "${GH_STUB_RACE_ISSUE}" ] &&
        grep -q -- '--json title' <<<"$*"; then
        count_file="${GH_STUB_RACE_COUNTER:?}"
        count=0
        [ -f "$count_file" ] && count="$(cat "$count_file")"
        count=$((count + 1))
        printf '%s' "$count" >"$count_file"
        if [ "$count" -ge 2 ]; then
            cat "${GH_STUB_DIR:?}/issue-$n-race.json"
        else
            cat "${GH_STUB_DIR:?}/issue-$n.json"
        fi
    elif [ -f "${GH_STUB_DIR:?}/issue-$n.json" ]; then
        cat "${GH_STUB_DIR:?}/issue-$n.json"
    else
        echo '{"labels":[],"author":{"login":"someone","type":"User","is_bot":false}}'
    fi
    ;;
"label list")
    # Honor -q when given (triage-apply.sh reads names this way); a call
    # without it still gets the fixture verbatim.
    q=""
    prev=""
    for a in "$@"; do
        [ "$prev" != "-q" ] || q="$a"
        prev="$a"
    done
    if [ -n "$q" ]; then
        jq -r "$q" "${GH_STUB_DIR:?}/labels.json"
    else
        cat "${GH_STUB_DIR:?}/labels.json"
    fi
    ;;
"repo view") printf '%s\n' "${GH_STUB_REPO:?}" ;;
"project list") exit 1 ;;
"issue list") cat "${GH_STUB_DIR:?}/open-issues.json" ;;
api\ repos/*/milestones)
    [ "${GH_STUB_FAIL_MILESTONES:-0}" = 0 ] || exit 1
    cat "${GH_STUB_DIR:?}/milestones.json"
    ;;
api\ repos/*/issues/*/dependencies/blocked_by)
    # Simulates a host/repository that does not expose the issue-dependencies
    # endpoint at all (groom-decide.sh's probe, Codex review on PR #1032,
    # comment 4012885483) — both the probe (GET, no -F) and the real write
    # (-F issue_id=...) hit this same case arm and fail alike.
    [ "${GH_STUB_FAIL_DEPENDENCIES:-0}" = 0 ] || exit 1
    ;;
api\ repos/*/issues/*/sub_issues) ;;
api\ repos/*/issues/*)
    n="${2##*/}"
    # Simulates an inaccessible/deleted issue whose numeric id cannot be
    # resolved (groom-apply.sh's sub-issue-link preflight, challenge/Codex
    # finding 4011648563) without touching every other id-resolution call.
    if [ -n "${GH_STUB_UNRESOLVABLE_ISSUE:-}" ] && [ "$n" = "${GH_STUB_UNRESOLVABLE_ISSUE}" ]; then
        exit 1
    fi
    printf '{"id": %s}\n' "$((n * 1000))"
    ;;
api\ repos/*)
    printf '%s\n' "${GH_STUB_OWNER_TYPE:-User}"
    ;;
*)
    echo "gh stub: unexpected call: $*" >&2
    exit 97
    ;;
esac
STUB
chmod +x "$tmp/bin/gh"

cat >"$tmp/bin/claude" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "--help" ]; then
    echo "  --setting-sources <sources>"
    exit 0
fi
printf '%s\n' "ARGS: $*" >>"${GH_STUB_LOG:?}"
prev=""
saw_settings=false
for arg in "$@"; do
    case "$arg" in
    --allowedTools | --allowedTools=* | --allowed-tools | --allowed-tools=*)
        echo "claude stub: --allowedTools is forbidden (splits spaced/comma paths): $arg" >&2
        exit 96
        ;;
    esac
    if [ "$prev" = "--settings" ]; then
        saw_settings=true
        printf 'SETTINGS_JSON=%s\n' "$arg" >>"${GH_STUB_LOG:?}"
        jq -er '.permissions.allow[] | "GRANT:" + .' <<<"$arg" >>"${GH_STUB_LOG:?}" || {
            echo "claude stub: invalid --settings JSON: $arg" >&2
            exit 95
        }
    fi
    prev="$arg"
done
if [ "$saw_settings" != true ]; then
    echo "claude stub: missing --settings" >&2
    exit 94
fi
printf '%s\n' "GROOM_EXECUTE=${GROOM_EXECUTE:-unset}" >>"${GH_STUB_LOG:?}"
printf '%s\n' "GROOM_REPO=${GROOM_REPO:-unset}" >>"${GH_STUB_LOG:?}"
printf '%s\n' "GROOM_SCRATCH=${GROOM_SCRATCH:-unset}" >>"${GH_STUB_LOG:?}"
printf '%s\n' "TRIAGE_REPO=${TRIAGE_REPO:-unset}" >>"${GH_STUB_LOG:?}"
printf '%s\n' "TRIAGE_SCRATCH=${TRIAGE_SCRATCH:-unset}" >>"${GH_STUB_LOG:?}"
# Simulate the model reaching Step 4/6 and writing the report into the
# directory the wrapper named — the wrapper test asserts these survive the
# wrapper process (issue #1015 finding 1).
if [ -n "${GROOM_SCRATCH:-}" ] && [ -d "$GROOM_SCRATCH" ]; then
    printf '<html>stub report</html>\n' >"$GROOM_SCRATCH/report.html"
    printf '# stub report\n' >"$GROOM_SCRATCH/report.md"
fi
STUB
chmod +x "$tmp/bin/claude"

export GH_STUB_DIR="$stub_dir"
export GH_STUB_LOG="$tmp/gh.log"
export GH_STUB_OWNER_TYPE="User"
: >"$GH_STUB_LOG"

run() {
    _rc=0
    PATH="$tmp/bin:$PATH" "$@" >"$tmp/out" 2>"$tmp/err" || _rc=$?
    echo "$_rc"
}

# pty_exec CMD... — run CMD under a pseudo-terminal, so it sees a TTY on
# stdin and stdout. Needed to get past the wrapper's own --execute
# interactivity gate and exercise the confirmed exec path. Two allocators,
# in preference order (the same pattern as scripts/test-setup-gh-scopes.sh):
# python3's pty.spawn calls openpty directly and works in a sandbox/CI shell
# with no controlling terminal, where `script` fails outright; `script` is
# the fallback for a host with no python3, and its BSD (macOS) / util-linux
# (Linux) argument orders differ.
pty_exec() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import os,pty,sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' "$@" 2>&1
    elif [ "$(uname -s)" = "Darwin" ]; then
        script -q /dev/null "$@" 2>&1
    else
        script -qec "$*" /dev/null 2>&1
    fi
}

# Whether a pty can be allocated at all. Skipped with a note (never silently
# dropped) when it cannot — the same treatment test-status.sh gives a missing
# `timeout` binary.
PTY_OK=false
if [ "$(pty_exec printf PTYPROBE 2>/dev/null | tr -dc 'A-Z')" = "PTYPROBE" ]; then
    PTY_OK=true
fi

cat >"$stub_dir/labels.json" <<'JSON'
[{"name":"needs-triage","description":""}]
JSON

# ── groom-verdicts.sh: vocabulary contract ─────────────────────────────────
echo "==> validate: a well-formed cluster file passes"
good="$tmp/good.jsonl"
cat >"$good" <<'JSONL'
{"number":1,"verdict":"CLOSE-done","priority":"high","reason":"merged in PR","evidence":"PR #9","group":"ci"}
{"number":2,"verdict":"KEEP","priority":"low","reason":"still relevant","evidence":"","group":"infra"}
{"number":3,"verdict":"NEEDS-DECISION","priority":"medium","reason":"pick an approach","evidence":"","group":"design","question":"Ship A or B?","recommendation":"Ship option A with rollout flag"}
{"number":4,"verdict":"CLOSE-dup-of-#2","priority":"low","reason":"same as #2","evidence":"identical repro","group":"infra"}
{"number":5,"verdict":"CLOSE-wrong-repo (evanharmon1/other-repo)","priority":"low","reason":"belongs elsewhere","evidence":"targets other-repo","group":"misc"}
JSONL
[ "$(run "$verdicts" validate "$good")" = 0 ] || fail "well-formed file should validate: $(cat "$tmp/out" "$tmp/err")"

echo "==> validate: a CLOSE-* row with no evidence is refused"
bad_close="$tmp/bad-close.jsonl"
printf '%s\n' '{"number":9,"verdict":"CLOSE-done","priority":"high","reason":"x","evidence":"","group":"ci"}' >"$bad_close"
[ "$(run "$verdicts" validate "$bad_close")" = 1 ] || fail "empty-evidence CLOSE must exit 1"
grep -q "#9" "$tmp/err" || fail "refusal must name the issue number"

echo "==> validate: an unknown verdict is refused"
bad_verdict="$tmp/bad-verdict.jsonl"
printf '%s\n' '{"number":10,"verdict":"MAYBE","priority":"low","reason":"x","evidence":"y","group":"ci"}' >"$bad_verdict"
[ "$(run "$verdicts" validate "$bad_verdict")" = 1 ] || fail "unknown verdict must exit 1"
grep -q "#10" "$tmp/err" || fail "refusal must name the issue number"

echo "==> validate: NEEDS-DECISION with no question is refused"
bad_question="$tmp/bad-question.jsonl"
printf '%s\n' '{"number":11,"verdict":"NEEDS-DECISION","priority":"medium","reason":"x","evidence":"","group":"ci","recommendation":"rec"}' >"$bad_question"
[ "$(run "$verdicts" validate "$bad_question")" = 1 ] || fail "missing question must exit 1"

echo "==> validate: NEEDS-DECISION with a whitespace-only question is refused (Codex 4012885444)"
ws_question="$tmp/ws-question.jsonl"
printf '%s\n' '{"number":25,"verdict":"NEEDS-DECISION","priority":"medium","reason":"x","evidence":"","group":"ci","question":"   ","recommendation":"rec"}' >"$ws_question"
[ "$(run "$verdicts" validate "$ws_question")" = 1 ] || fail "whitespace-only question must be refused"

echo "==> validate: a non-string question value ([] or a number) is refused (Codex 4012885444)"
array_question="$tmp/array-question.jsonl"
printf '%s\n' '{"number":26,"verdict":"NEEDS-DECISION","priority":"medium","reason":"x","evidence":"","group":"ci","question":[],"recommendation":"rec"}' >"$array_question"
[ "$(run "$verdicts" validate "$array_question")" = 1 ] || fail "an array question value must be refused"
number_question="$tmp/number-question.jsonl"
printf '%s\n' '{"number":27,"verdict":"NEEDS-DECISION","priority":"medium","reason":"x","evidence":"","group":"ci","question":123,"recommendation":"rec"}' >"$number_question"
[ "$(run "$verdicts" validate "$number_question")" = 1 ] || fail "a numeric question value must be refused"

echo "==> validate: NEEDS-DECISION with no recommendation is refused (issue #1062)"
bad_rec="$tmp/bad-rec.jsonl"
printf '%s\n' '{"number":28,"verdict":"NEEDS-DECISION","priority":"medium","reason":"x","evidence":"","group":"ci","question":"Ship A or B?"}' >"$bad_rec"
[ "$(run "$verdicts" validate "$bad_rec")" = 1 ] || fail "missing recommendation must exit 1"
grep -q "#28" "$tmp/err" || fail "missing recommendation refusal must name the issue number"

echo "==> validate: NEEDS-DECISION with a whitespace-only recommendation is refused"
ws_rec="$tmp/ws-rec.jsonl"
printf '%s\n' '{"number":29,"verdict":"NEEDS-DECISION","priority":"medium","reason":"x","evidence":"","group":"ci","question":"Ship A or B?","recommendation":"   "}' >"$ws_rec"
[ "$(run "$verdicts" validate "$ws_rec")" = 1 ] || fail "whitespace-only recommendation must be refused"

echo "==> validate: a non-string recommendation value ([] or a number) is refused"
array_rec="$tmp/array-rec.jsonl"
printf '%s\n' '{"number":30,"verdict":"NEEDS-DECISION","priority":"medium","reason":"x","evidence":"","group":"ci","question":"Ship A or B?","recommendation":[]}' >"$array_rec"
[ "$(run "$verdicts" validate "$array_rec")" = 1 ] || fail "an array recommendation value must be refused"
number_rec="$tmp/number-rec.jsonl"
printf '%s\n' '{"number":31,"verdict":"NEEDS-DECISION","priority":"medium","reason":"x","evidence":"","group":"ci","question":"Ship A or B?","recommendation":123}' >"$number_rec"
[ "$(run "$verdicts" validate "$number_rec")" = 1 ] || fail "a numeric recommendation value must be refused"

echo "==> validate: an invalid priority is refused"
bad_priority="$tmp/bad-priority.jsonl"
printf '%s\n' '{"number":12,"verdict":"KEEP","priority":"urgent","reason":"x","evidence":"","group":"ci"}' >"$bad_priority"
[ "$(run "$verdicts" validate "$bad_priority")" = 1 ] || fail "bad priority must exit 1"

echo "==> validate: CLOSE-wrong-repo accepts a real target, not just the literal word 'target'"
wrong_repo="$tmp/wrong-repo.jsonl"
printf '%s\n' '{"number":13,"verdict":"CLOSE-wrong-repo (harmonops/harmon-infra)","priority":"low","reason":"belongs there","evidence":"describes infra config","group":"misc"}' >"$wrong_repo"
[ "$(run "$verdicts" validate "$wrong_repo")" = 0 ] ||
    fail "a real target description must validate: $(cat "$tmp/out" "$tmp/err")"

echo "==> validate: the literal CLOSE-wrong-repo (target) placeholder is refused (Codex 4011648585)"
placeholder_target="$tmp/placeholder-target.jsonl"
printf '%s\n' '{"number":14,"verdict":"CLOSE-wrong-repo (target)","priority":"low","reason":"belongs elsewhere","evidence":"describes infra config","group":"misc"}' >"$placeholder_target"
[ "$(run "$verdicts" validate "$placeholder_target")" = 1 ] ||
    fail "the literal (target) placeholder must be refused"
grep -q "#14" "$tmp/err" || fail "placeholder refusal must name the issue number"

echo "==> validate: the placeholder rejection is case- and whitespace-insensitive"
placeholder_target_ci="$tmp/placeholder-target-ci.jsonl"
printf '%s\n' '{"number":15,"verdict":"CLOSE-wrong-repo (  Target  )","priority":"low","reason":"belongs elsewhere","evidence":"describes infra config","group":"misc"}' >"$placeholder_target_ci"
[ "$(run "$verdicts" validate "$placeholder_target_ci")" = 1 ] ||
    fail "a whitespace/case variant of the placeholder must still be refused"

echo "==> validate: a whitespace-only CLOSE-wrong-repo target is refused (Codex 4012885435)"
blank_target="$tmp/blank-target.jsonl"
printf '%s\n' '{"number":28,"verdict":"CLOSE-wrong-repo (   )","priority":"low","reason":"belongs elsewhere","evidence":"describes infra config","group":"misc"}' >"$blank_target"
[ "$(run "$verdicts" validate "$blank_target")" = 1 ] ||
    fail "a whitespace-only CLOSE-wrong-repo target must be refused"
grep -q "#28" "$tmp/err" || fail "the blank-target refusal must name the issue number"

echo "==> validate: whitespace-only evidence on a CLOSE verdict is refused (Codex 4011648593)"
ws_evidence="$tmp/ws-evidence.jsonl"
printf '%s\n' '{"number":16,"verdict":"CLOSE-done","priority":"high","reason":"x","evidence":"   ","group":"ci"}' >"$ws_evidence"
[ "$(run "$verdicts" validate "$ws_evidence")" = 1 ] || fail "whitespace-only evidence must be refused"

echo "==> validate: a non-string evidence value ([] or a number) is refused (Codex 4011648593)"
array_evidence="$tmp/array-evidence.jsonl"
printf '%s\n' '{"number":17,"verdict":"CLOSE-done","priority":"high","reason":"x","evidence":[],"group":"ci"}' >"$array_evidence"
[ "$(run "$verdicts" validate "$array_evidence")" = 1 ] || fail "an array evidence value must be refused"
number_evidence="$tmp/number-evidence.jsonl"
printf '%s\n' '{"number":18,"verdict":"CLOSE-done","priority":"high","reason":"x","evidence":123,"group":"ci"}' >"$number_evidence"
[ "$(run "$verdicts" validate "$number_evidence")" = 1 ] || fail "a numeric evidence value must be refused"

echo "==> validate: whitespace-only reason is refused (Codex 4012242599)"
ws_reason="$tmp/ws-reason.jsonl"
printf '%s\n' '{"number":19,"verdict":"KEEP","priority":"low","reason":"   ","evidence":"","group":"ci"}' >"$ws_reason"
[ "$(run "$verdicts" validate "$ws_reason")" = 1 ] || fail "whitespace-only reason must be refused"
grep -q "#19" "$tmp/err" || fail "refusal must name the issue number"

echo "==> validate: a non-string reason value ([] or a number) is refused (Codex 4012242599)"
array_reason="$tmp/array-reason.jsonl"
printf '%s\n' '{"number":23,"verdict":"KEEP","priority":"low","reason":[],"evidence":"","group":"ci"}' >"$array_reason"
[ "$(run "$verdicts" validate "$array_reason")" = 1 ] || fail "an array reason value must be refused"
number_reason="$tmp/number-reason.jsonl"
printf '%s\n' '{"number":24,"verdict":"KEEP","priority":"low","reason":123,"evidence":"","group":"ci"}' >"$number_reason"
[ "$(run "$verdicts" validate "$number_reason")" = 1 ] || fail "a numeric reason value must be refused"

echo "==> validate: multiple invalid rows in one file still exit 1 (never the raw count — Codex 4011648565)"
multi_bad="$tmp/multi-bad.jsonl"
cat >"$multi_bad" <<'JSONL'
{"number":20,"verdict":"CLOSE-done","priority":"high","reason":"x","evidence":"","group":"ci"}
{"number":21,"verdict":"MAYBE","priority":"low","reason":"x","evidence":"y","group":"ci"}
{"number":22,"verdict":"KEEP","priority":"urgent","reason":"x","evidence":"","group":"ci"}
JSONL
[ "$(run "$verdicts" validate "$multi_bad")" = 1 ] ||
    fail "multiple invalid rows must still exit 1, never wrap via bash's mod-256 exit status"

# ── groom-verdicts.sh: join ─────────────────────────────────────────────────
scan="$tmp/scan.json"
cat >"$scan" <<'JSON'
{"repo":"testowner/testrepo","open_total":5,"milestones":[{"number":1,"title":"v1","state":"open","open_issues":2,"closed_issues":0}],
 "open":[
  {"number":1,"title":"Fix the parser","bot_owned":false,"age_days":10,"days_since_update":2},
  {"number":2,"title":"Bot-filed task","bot_owned":true,"age_days":40,"days_since_update":40},
  {"number":3,"title":"Pick an approach","bot_owned":false,"age_days":5,"days_since_update":5},
  {"number":4,"title":"Duplicate report","bot_owned":false,"age_days":3,"days_since_update":3},
  {"number":5,"title":"Wrong repo idea","bot_owned":false,"age_days":1,"days_since_update":1}
 ]}
JSON

echo "==> join: merges titles/bot_owned from scan and computes stats"
disp="$tmp/dispositions.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$disp" "$good")" = 0 ] ||
    fail "join should succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(jq -r '.dispositions | length' "$disp")" = 5 ] || fail "join must carry every row"
[ "$(jq -r '.dispositions[0].title' "$disp")" = "Fix the parser" ] || fail "join must attach titles"
[ "$(jq -r '.dispositions[1].bot_owned' "$disp")" = "true" ] || fail "join must attach bot_owned"
[ "$(jq -r '.stats.close_candidates' "$disp")" = 3 ] || fail "close_candidates must count every CLOSE-* verdict"
[ "$(jq -r '.stats.decisions' "$disp")" = 1 ] || fail "decisions must count NEEDS-DECISION rows"

echo "==> join: refuses when a cluster file is malformed (never publishes a partial dataset)"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/bad-out.json" "$bad_close")" = 1 ] ||
    fail "join must refuse a malformed cluster file"
[ ! -f "$tmp/bad-out.json" ] || fail "join must not write an output file on refusal"

# ── groom-verdicts.sh: join coverage (finding 3) ────────────────────────────
echo "==> join: refuses a duplicate verdict row for the same issue"
dup_rows="$tmp/dup-rows.jsonl"
cat >"$dup_rows" <<'JSONL'
{"number":1,"verdict":"KEEP","priority":"low","reason":"a","evidence":"","group":"ci"}
{"number":1,"verdict":"KEEP","priority":"low","reason":"b","evidence":"","group":"ci"}
{"number":2,"verdict":"KEEP","priority":"low","reason":"c","evidence":"","group":"ci"}
{"number":3,"verdict":"KEEP","priority":"low","reason":"d","evidence":"","group":"ci"}
{"number":4,"verdict":"KEEP","priority":"low","reason":"e","evidence":"","group":"ci"}
{"number":5,"verdict":"KEEP","priority":"low","reason":"f","evidence":"","group":"ci"}
JSONL
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/dup-out.json" "$dup_rows")" = 1 ] ||
    fail "join must refuse a duplicate verdict row"
grep -q "#1" "$tmp/err" || fail "duplicate refusal must name the issue number"
[ ! -f "$tmp/dup-out.json" ] || fail "join must not write an output file on a duplicate refusal"

echo "==> join: refuses a verdict row for an unknown (not-open) issue number"
unknown_rows="$tmp/unknown-rows.jsonl"
cat >"$unknown_rows" <<'JSONL'
{"number":1,"verdict":"KEEP","priority":"low","reason":"a","evidence":"","group":"ci"}
{"number":2,"verdict":"KEEP","priority":"low","reason":"b","evidence":"","group":"ci"}
{"number":3,"verdict":"KEEP","priority":"low","reason":"c","evidence":"","group":"ci"}
{"number":4,"verdict":"KEEP","priority":"low","reason":"d","evidence":"","group":"ci"}
{"number":5,"verdict":"KEEP","priority":"low","reason":"e","evidence":"","group":"ci"}
{"number":999,"verdict":"KEEP","priority":"low","reason":"f","evidence":"","group":"ci"}
JSONL
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/unknown-out.json" "$unknown_rows")" = 1 ] ||
    fail "join must refuse a verdict row for an unknown issue"
grep -q "#999" "$tmp/err" || fail "unknown refusal must name the issue number"
[ ! -f "$tmp/unknown-out.json" ] || fail "join must not write an output file on an unknown refusal"

echo "==> join: refuses a missing open issue (no verdict row) without --allow-missing"
missing_rows="$tmp/missing-rows.jsonl"
cat >"$missing_rows" <<'JSONL'
{"number":1,"verdict":"KEEP","priority":"low","reason":"a","evidence":"","group":"ci"}
{"number":2,"verdict":"KEEP","priority":"low","reason":"b","evidence":"","group":"ci"}
{"number":3,"verdict":"KEEP","priority":"low","reason":"c","evidence":"","group":"ci"}
{"number":4,"verdict":"KEEP","priority":"low","reason":"d","evidence":"","group":"ci"}
JSONL
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/missing-out.json" "$missing_rows")" = 1 ] ||
    fail "join must refuse a missing open issue without --allow-missing"
grep -q "#5" "$tmp/err" || fail "missing refusal must name the issue number"
[ ! -f "$tmp/missing-out.json" ] || fail "join must not write an output file on a missing refusal"

echo "==> join: --allow-missing accepts the gap and records it in stats.unverified"
missing_disp="$tmp/missing-disp.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$missing_disp" \
    --allow-missing "$missing_rows")" = 0 ] ||
    fail "join --allow-missing should succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(jq -r '.dispositions | length' "$missing_disp")" = 4 ] || fail "join must carry every given row"
[ "$(jq -c '.stats.unverified' "$missing_disp")" = "[5]" ] ||
    fail "stats.unverified must list the uncovered issue number"

echo "==> join: refuses a CLOSE-dup-of-#N target that is the row's own number (self-reference, Codex 4011648588)"
self_dup_rows="$tmp/self-dup-rows.jsonl"
cat >"$self_dup_rows" <<'JSONL'
{"number":1,"verdict":"CLOSE-dup-of-#1","priority":"low","reason":"a","evidence":"same as itself","group":"ci"}
{"number":2,"verdict":"KEEP","priority":"low","reason":"b","evidence":"","group":"infra"}
{"number":3,"verdict":"KEEP","priority":"low","reason":"c","evidence":"","group":"design"}
{"number":4,"verdict":"KEEP","priority":"low","reason":"d","evidence":"","group":"infra"}
{"number":5,"verdict":"KEEP","priority":"low","reason":"e","evidence":"","group":"misc"}
JSONL
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/self-dup-out.json" "$self_dup_rows")" = 1 ] ||
    fail "join must refuse a self-referential CLOSE-dup-of target"
grep -q "targets itself" "$tmp/err" || fail "self-reference refusal must say so"
[ ! -f "$tmp/self-dup-out.json" ] || fail "join must not write an output file on a self-reference refusal"

echo "==> join: refuses a CLOSE-dup-of-#N target not present in scan.open"
bad_dup_rows="$tmp/bad-dup-rows.jsonl"
cat >"$bad_dup_rows" <<'JSONL'
{"number":1,"verdict":"CLOSE-dup-of-#999","priority":"low","reason":"a","evidence":"identical repro","group":"ci"}
{"number":2,"verdict":"KEEP","priority":"low","reason":"b","evidence":"","group":"infra"}
{"number":3,"verdict":"KEEP","priority":"low","reason":"c","evidence":"","group":"design"}
{"number":4,"verdict":"KEEP","priority":"low","reason":"d","evidence":"","group":"infra"}
{"number":5,"verdict":"KEEP","priority":"low","reason":"e","evidence":"","group":"misc"}
JSONL
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/bad-dup-out.json" "$bad_dup_rows")" = 1 ] ||
    fail "join must refuse a CLOSE-dup-of target absent from scan.open"
grep -q "not in scan.open" "$tmp/err" || fail "unresolvable dup-of refusal must explain why"
[ ! -f "$tmp/bad-dup-out.json" ] || fail "join must not write an output file on an unresolvable dup-of refusal"

echo "==> join: zero verdict files is accepted only when scan.open is empty"
empty_scan="$tmp/empty-scan.json"
printf '{"repo":"%s","open_total":0,"milestones":[],"open":[]}\n' "$repo" >"$empty_scan"
empty_disp="$tmp/empty-disp.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$empty_scan" --out "$empty_disp")" = 0 ] ||
    fail "join with zero files and zero open issues should succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(jq -r '.dispositions | length' "$empty_disp")" = 0 ] || fail "join must write an empty dataset"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/should-fail.json")" = 1 ] ||
    fail "join with zero files but a nonempty scan.open must be refused"
[ ! -f "$tmp/should-fail.json" ] || fail "join must not write an output file on that refusal"

echo "==> join: --proposals is carried into the dataset verbatim"
proposals="$tmp/proposals.json"
cat >"$proposals" <<'JSON'
{"parents":[{"parent":1,"title":"Parser work","children":[3,4]}],
 "milestones":[{"action":"rename","title":"v1","new_title":"v1.1","issues":[3,4]}]}
JSON
proposals_disp="$tmp/proposals-disp.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$proposals_disp" \
    --proposals "$proposals" "$good")" = 0 ] ||
    fail "join --proposals should succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(jq -r '.proposals.parents[0].title' "$proposals_disp")" = "Parser work" ] ||
    fail "join must carry proposals.parents into the dataset"
[ "$(jq -r '.proposals.milestones[0].new_title' "$proposals_disp")" = "v1.1" ] ||
    fail "join must carry proposals.milestones into the dataset"

echo "==> join: carries themes and process_findings into dataset"
cat >"$proposals" <<'JSON'
{"parents":[{"parent":1,"title":"Parser work","children":[3,4]}],
 "milestones":[{"action":"rename","title":"v1","new_title":"v1.1","issues":[3,4]}],
 "themes":[{"title":"Parser modernization","issues":[1,3],"reason":"Shared parser refactor","recommended_vehicle":"bmad"}],
 "process_findings":[{"finding":"Missing triage labels","recommended_action":"Run triage skill"}]}
JSON
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$proposals_disp" \
    --proposals "$proposals" "$good")" = 0 ] ||
    fail "join --proposals with themes and findings should succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(jq -r '.proposals.themes[0].title' "$proposals_disp")" = "Parser modernization" ] ||
    fail "join must carry proposals.themes into dataset"
[ "$(jq -r '.process_findings[0].finding' "$proposals_disp")" = "Missing triage labels" ] ||
    fail "join must carry process_findings into dataset"

echo "==> join: refuses malformed themes in proposals"
for bad_theme_json in \
    '{"themes":"not-an-array"}' \
    '{"themes":[{"title":"","issues":[1],"reason":"r","recommended_vehicle":"v"}]}' \
    '{"themes":[{"title":"t","issues":[],"reason":"r","recommended_vehicle":"v"}]}' \
    '{"themes":[{"title":"t","issues":["one"],"reason":"r","recommended_vehicle":"v"}]}' \
    '{"themes":[{"title":"t","issues":[1],"reason":"","recommended_vehicle":"v"}]}' \
    '{"themes":[{"title":"t","issues":[1],"reason":"r","recommended_vehicle":""}]}'; do
    printf '%s\n' "$bad_theme_json" >"$tmp/bad-theme.json"
    [ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/bad-theme-out.json" \
        --proposals "$tmp/bad-theme.json" "$good")" = 1 ] ||
        fail "join must refuse malformed theme: $bad_theme_json"
done

echo "==> join: refuses the retired openspec vehicle, naming the ones that remain"
printf '%s\n' '{"themes":[{"title":"t","issues":[1],"reason":"r","recommended_vehicle":"openspec"}]}' \
    >"$tmp/retired-vehicle.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/retired-vehicle-out.json" \
    --proposals "$tmp/retired-vehicle.json" "$good")" = 1 ] ||
    fail "join must refuse a theme recommending the retired openspec vehicle"
grep -q "must be bmad or adr" "$tmp/out" "$tmp/err" ||
    fail "the retired-vehicle refusal must name the remaining vehicles: $(cat "$tmp/out" "$tmp/err")"

echo "==> join: refuses malformed process_findings in proposals"
for bad_pf_json in \
    '{"process_findings":"not-an-array"}' \
    '{"process_findings":[{"finding":"","recommended_action":"act"}]}' \
    '{"process_findings":[{"finding":"f","recommended_action":""}]}'; do
    printf '%s\n' "$bad_pf_json" >"$tmp/bad-pf.json"
    [ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/bad-pf-out.json" \
        --proposals "$tmp/bad-pf.json" "$good")" = 1 ] ||
        fail "join must refuse malformed process_findings: $bad_pf_json"
done

echo "==> join: carries and validates --conformance file (Issue #1064, AC2)"
cat >"$tmp/conformance.json" <<'JSON'
[
  {"number": 1, "kind": "title", "defect": "malformed title", "fix": "a retitle plan row"},
  {"number": 3, "kind": "labels", "defect": "missing work-type", "fix": "a triage apply"}
]
JSON
conf_disp="$tmp/conf-disp.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$conf_disp" --conformance "$tmp/conformance.json" --pre-audit-triage ran "$good")" = 0 ] ||
    fail "join with --conformance should succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(jq '.conformance_defects | length' "$conf_disp")" -ge 2 ] || fail "conformance_defects must be populated"
[ "$(jq -r '.stats.pre_audit_triage' "$conf_disp")" = "ran" ] || fail "pre_audit_triage must be recorded in stats"

echo "==> join: refuses invalid conformance rows (bad number, missing kind, missing defect)"
bad_conf_number='[{"number": 999, "kind": "title", "defect": "d"}]'
printf '%s\n' "$bad_conf_number" >"$tmp/bad-conf.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/bad-conf-out.json" --conformance "$tmp/bad-conf.json" "$good")" = 1 ] ||
    fail "join must refuse conformance with issue not in scan.open"
grep -q "conformance defect requires positive number from scanned backlog" "$tmp/err" ||
    fail "refusal must cite positive number from scanned backlog"

bad_conf_kind='[{"number": 1, "kind": "", "defect": "d"}]'
printf '%s\n' "$bad_conf_kind" >"$tmp/bad-conf.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/bad-conf-out.json" --conformance "$tmp/bad-conf.json" "$good")" = 1 ] ||
    fail "join must refuse conformance with empty kind"
grep -q "conformance defect requires nonempty kind" "$tmp/err" ||
    fail "refusal must cite nonempty kind"

bad_conf_invalid_kind='[{"number": 1, "kind": "titel", "defect": "d"}]'
printf '%s\n' "$bad_conf_invalid_kind" >"$tmp/bad-conf.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/bad-conf-out.json" --conformance "$tmp/bad-conf.json" "$good")" = 1 ] ||
    fail "join must refuse conformance with invalid kind"
grep -q "conformance defect kind must be one of: title, labels, body, claim, assignee" "$tmp/err" ||
    fail "refusal must cite allowed conformance defect kinds"

trailing_conf='[{"number": 1, "kind": "title", "defect": "d"}]
[{"number": 1, "kind": "title", "defect": "d2"}]'
printf '%s\n' "$trailing_conf" >"$tmp/trailing-conf.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/trailing-conf-out.json" --conformance "$tmp/trailing-conf.json" "$good")" = 1 ] ||
    fail "join must refuse conformance with trailing JSON document"
grep -q "conformance file must contain exactly one JSON document" "$tmp/err" ||
    fail "refusal must cite exactly one JSON document for conformance file"

trailing_findings='[{"finding": "f1", "recommended_action": "a1"}]
[{"finding": "f2", "recommended_action": "a2"}]'
printf '%s\n' "$trailing_findings" >"$tmp/trailing-findings.json"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/trailing-findings-out.json" --findings "$tmp/trailing-findings.json" "$good")" = 1 ] ||
    fail "join must refuse findings with trailing JSON document"
grep -q "findings file must contain exactly one JSON document" "$tmp/err" ||
    fail "refusal must cite exactly one JSON document for findings file"

embedded_conf_row='{"number":1,"verdict":"KEEP","priority":"low","evidence":"","reason":"valid","group":"ci","conformance":[{"number":2,"kind":"title","defect":"d"}]}'
printf '%s\n' "$embedded_conf_row" >"$tmp/embedded-conf-verdict.jsonl"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --allow-missing --out "$tmp/embedded-conf-out.json" "$tmp/embedded-conf-verdict.jsonl")" = 0 ] ||
    fail "join with embedded conformance should succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(jq -r '.conformance_defects[0].number' "$tmp/embedded-conf-out.json")" = "1" ] ||
    fail "embedded conformance defect must be bound to verdict row number 1, got $(jq -r '.conformance_defects[0].number' "$tmp/embedded-conf-out.json")"

echo "==> validate: a verdict file with non-array conformance is refused"
bad_conf_verdict="$tmp/bad-conf-verdict.jsonl"
cat >"$bad_conf_verdict" <<'JSON'
{"number":1,"verdict":"KEEP","priority":"low","evidence":"","reason":"valid","group":"ci","conformance":"not-an-array"}
JSON
[ "$(run "$verdicts" validate "$bad_conf_verdict")" = 1 ] ||
    fail "validate must refuse verdict row with non-array conformance"
grep -q "conformance must be a JSON array" "$tmp/err" ||
    fail "refusal must explain conformance must be a JSON array"

echo "==> join: refuses verdict row with non-array conformance"
[ "$(run "$verdicts" join --repo "$repo" --scan "$scan" --out "$tmp/bad-conf-row-out.json" "$bad_conf_verdict")" = 1 ] ||
    fail "join must refuse verdict row with non-array conformance"
grep -q "conformance must be a JSON array" "$tmp/err" ||
    fail "refusal must cite conformance must be a JSON array"

echo "==> join: refuses when the scan's repo differs from --repo (Codex 4012885488)"
other_repo_scan="$tmp/other-repo-scan.json"
cat >"$other_repo_scan" <<'JSON'
{"repo":"someone-else/other-repo","open_total":0,"milestones":[],"open":[]}
JSON
[ "$(run "$verdicts" join --repo "$repo" --scan "$other_repo_scan" \
    --out "$tmp/mismatched-repo-out.json")" = 2 ] ||
    fail "a scan whose repo differs from --repo must exit 2"
grep -q "someone-else/other-repo" "$tmp/err" || fail "the refusal must name the scan's repo"
[ ! -f "$tmp/mismatched-repo-out.json" ] || fail "join must not write an output file on a repo mismatch"

echo "==> join: a scan with no repo field is accepted (nothing to compare)"
no_repo_field_scan="$tmp/no-repo-field-scan.json"
cat >"$no_repo_field_scan" <<'JSON'
{"open_total":0,"milestones":[],"open":[]}
JSON
[ "$(run "$verdicts" join --repo "$repo" --scan "$no_repo_field_scan" \
    --out "$tmp/no-repo-field-out.json")" = 0 ] ||
    fail "a scan with no repo field should succeed: $(cat "$tmp/out" "$tmp/err")"

# ── groom-verdicts.sh: GROOM_SCRATCH path binding (Codex 4011648576) ───────
verdicts_scratch="$tmp/verdicts-scratch"
mkdir -p "$verdicts_scratch"
cp "$good" "$verdicts_scratch/good.jsonl"
cp "$scan" "$verdicts_scratch/scan.json"
cp "$proposals" "$verdicts_scratch/proposals.json"

echo "==> validate: a verdict file outside GROOM_SCRATCH is refused"
[ "$(run env GROOM_SCRATCH="$verdicts_scratch" "$verdicts" validate "$good")" = 4 ] ||
    fail "a verdict file outside the run's scratch dir must exit 4"
grep -q -- "must live under this run's scratch directory" "$tmp/err" ||
    fail "the refusal must explain the scratch-dir binding"

echo "==> validate: a verdict file inside GROOM_SCRATCH is unaffected"
[ "$(run env GROOM_SCRATCH="$verdicts_scratch" "$verdicts" validate "$verdicts_scratch/good.jsonl")" = 0 ] ||
    fail "a verdict file inside the run's scratch dir should still validate: $(cat "$tmp/out" "$tmp/err")"

# #1079: GROOM_SCRATCH itself must be canonicalized before the prefix
# compare, not just the candidate path — a scratch root reached through a
# symlink (e.g. macOS's /var -> /private/var) must resolve the same as one
# reached directly, on every platform, not only where TMPDIR itself
# happens to be a symlink.
echo "==> validate: a verdict file inside a SYMLINKED GROOM_SCRATCH is still accepted"
verdicts_scratch_real="$tmp/verdicts-scratch-real"
mkdir -p "$verdicts_scratch_real"
cp "$good" "$verdicts_scratch_real/good.jsonl"
verdicts_scratch_link="$tmp/verdicts-scratch-link"
ln -s "$verdicts_scratch_real" "$verdicts_scratch_link"
[ "$(run env GROOM_SCRATCH="$verdicts_scratch_link" "$verdicts" validate "$verdicts_scratch_link/good.jsonl")" = 0 ] ||
    fail "a verdict file inside a symlinked scratch dir should still validate: $(cat "$tmp/out" "$tmp/err")"

# Review round 1, finding 1: groom-scan.sh and groom-report.sh each got a
# missing-scratch case in the challenge round-2 remediation; groom-verdicts.sh
# never did, despite guard_scratch_path being byte-identical across all
# three files' copies.
echo "==> validate: GROOM_SCRATCH itself missing is refused (exit 4)"
[ "$(run env GROOM_SCRATCH="$tmp/verdicts-scratch-missing" "$verdicts" validate \
    "$tmp/verdicts-scratch-missing/good.jsonl")" = 4 ] ||
    fail "a missing GROOM_SCRATCH must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -q -- "does not exist" "$tmp/err" || fail "the refusal must say the scratch directory does not exist"

echo "==> join: --scan outside GROOM_SCRATCH is refused"
[ "$(run env GROOM_SCRATCH="$verdicts_scratch" "$verdicts" join --repo "$repo" --scan "$scan" \
    --out "$verdicts_scratch/out.json" "$verdicts_scratch/good.jsonl")" = 4 ] ||
    fail "--scan outside the run's scratch dir must exit 4"

echo "==> join: --out outside GROOM_SCRATCH is refused"
[ "$(run env GROOM_SCRATCH="$verdicts_scratch" "$verdicts" join --repo "$repo" \
    --scan "$verdicts_scratch/scan.json" --out "$tmp/escape-out.json" \
    "$verdicts_scratch/good.jsonl")" = 4 ] ||
    fail "--out outside the run's scratch dir must exit 4"
[ ! -f "$tmp/escape-out.json" ] || fail "a refused --out must never be written (prompt-injection escape)"

echo "==> join: --proposals outside GROOM_SCRATCH is refused"
[ "$(run env GROOM_SCRATCH="$verdicts_scratch" "$verdicts" join --repo "$repo" \
    --scan "$verdicts_scratch/scan.json" --out "$verdicts_scratch/out.json" \
    --proposals "$proposals" "$verdicts_scratch/good.jsonl")" = 4 ] ||
    fail "--proposals outside the run's scratch dir must exit 4"

echo "==> join: a positional verdict FILE outside GROOM_SCRATCH is refused"
[ "$(run env GROOM_SCRATCH="$verdicts_scratch" "$verdicts" join --repo "$repo" \
    --scan "$verdicts_scratch/scan.json" --out "$verdicts_scratch/out.json" "$good")" = 4 ] ||
    fail "a verdict FILE outside the run's scratch dir must exit 4"

echo "==> join: every path under GROOM_SCRATCH succeeds"
[ "$(run env GROOM_SCRATCH="$verdicts_scratch" "$verdicts" join --repo "$repo" \
    --scan "$verdicts_scratch/scan.json" --out "$verdicts_scratch/out.json" \
    --proposals "$verdicts_scratch/proposals.json" "$verdicts_scratch/good.jsonl")" = 0 ] ||
    fail "join with every path under the scratch dir should succeed: $(cat "$tmp/out" "$tmp/err")"

# ── groom-report.sh ─────────────────────────────────────────────────────────
echo "==> report: renders every required section, in order, with number+title"
out_html="$tmp/report.html"
out_md="$tmp/report.md"
GROOM_NOW="2026-01-01 00:00 UTC" run "$report" render --dispositions "$disp" \
    --out-html "$out_html" --out-md "$out_md" >/dev/null
for section in "## Stats" "## What to do next" "## Close now" "## Milestones" \
    "## Parent issues" "## Spec-worthy themes" "## Decisions" "## Completed this run" \
    "## Process findings" "## Conformance" "## Every issue"; do
    grep -qF "$section" "$out_md" || fail "missing section: $section"
done
order="$(grep -n '^## ' "$out_md" | cut -d: -f2)"
expected="## Stats
## What to do next
## Close now
## Milestones
## Parent issues
## Spec-worthy themes
## Decisions
## Completed this run
## Process findings
## Conformance
## Bot-owned issues (excluded from retitle/close/relabel)
## Every issue"
[ "$order" = "$expected" ] || fail "sections must appear in the required order: got:
$order"
grep -q "| #1 | Fix the parser |" "$out_md" || fail "close candidate must show number and title in table"
grep -q "#2 — Bot-filed task" "$out_md" || fail "bot-owned section must show number and title"
grep -qF "Generated: 2026-01-01 00:00 UTC" "$out_md" || fail "GROOM_NOW override must be honored"
grep -q "<title>Groom report" "$out_html" || fail "HTML must carry a title"
grep -q 'id="q"' "$out_html" || fail "HTML must carry the filter/search input"

# ── Issue #1061: Visual redesign, SVG charts & deterministic output ───────────
echo "==> report: HTML carries section navigation, theme CSS, and interactive controls"
grep -q '<nav class="nav">' "$out_html" || fail "HTML must carry section navigation"
grep -q '<a href="#stats">' "$out_html" || fail "HTML nav must link to stats"
grep -q '<a href="#visualizations">' "$out_html" || fail "HTML nav must link to visualizations"
grep -q '<a href="#close">' "$out_html" || fail "HTML nav must link to close"
grep -q '<a href="#decisions">' "$out_html" || fail "HTML nav must link to decisions"
grep -q '<a href="#every-issue">' "$out_html" || fail "HTML nav must link to every issue"
grep -q -- "--bg:" "$out_html" || fail "HTML must define light theme palette CSS variables"
grep -q "@media (prefers-color-scheme: dark)" "$out_html" || fail "HTML must define dark theme CSS variables"
grep -q "function groomSortTable" "$out_html" || fail "HTML must include table sorting script"
grep -q "function groomFilterTable" "$out_html" || fail "HTML must include table filtering script"

echo "==> report: renders 4 inline SVG charts in HTML"
grep -q 'id="chart-verdicts"' "$out_html" || fail "HTML must render Verdict breakdown chart"
grep -q 'id="chart-priority"' "$out_html" || fail "HTML must render Priority mix chart"
grep -q 'id="chart-age"' "$out_html" || fail "HTML must render Backlog age distribution chart"
grep -q 'id="chart-evidence"' "$out_html" || fail "HTML must render Closes by evidence type chart"
grep -q '<svg viewBox="0 0 380' "$out_html" || fail "SVG charts must use viewBox for scaling"

# ── Issue #1096: bold report design — masthead, donut, colour-coded verdicts ──
echo "==> report: HTML carries the masthead ribbon and the headline counts"
grep -q '<header class="hero">' "$out_html" || fail "HTML must carry the masthead"
grep -q 'class="ribbon"' "$out_html" || fail "masthead must carry the proportional backlog ribbon"
grep -q 'class="ribbon-legend"' "$out_html" || fail "the ribbon must be labelled with a legend"

echo "==> report: the verdict chart is a donut with a percentage legend"
grep -q 'class="donut"' "$out_html" || fail "verdict breakdown must render as a donut"
grep -q 'stroke-dasharray=' "$out_html" || fail "donut slices must be drawn as dasharray arcs"
grep -q 'class="lg-pct"' "$out_html" || fail "the donut legend must carry per-verdict percentages"

echo "==> report: the priority card carries the disposition split within each band"
grep -q 'class="matrix"' "$out_html" || fail "priority mix must carry the per-band disposition matrix"
grep -q 'class="minibar"' "$out_html" || fail "each priority band must render a proportional mini bar"

echo "==> report: verdict badges are colour-coded by family, not all neutral"
grep -q 'badge-v-close' "$out_html" || fail "CLOSE-* verdicts must carry the close badge class"
grep -q 'badge-v-keep' "$out_html" || fail "KEEP verdicts must carry the keep badge class"
grep -q 'badge-v-decision' "$out_html" || fail "NEEDS-DECISION verdicts must carry the decision badge class"

echo "==> report: issue numbers link to the issue on GitHub"
grep -q 'href="https://github.com/testowner/testrepo/issues/1"' "$out_html" ||
    fail "an issue number must link to that issue in the audited repo"

echo "==> report: the HTML stays self-contained — no external asset or library"
grep -qE '<(script|link)[^>]+(src|href)="https?://' "$out_html" &&
    fail "the report must not load any external script or stylesheet"
grep -q '<img' "$out_html" && fail "the report must not reference an external image"

echo "==> report: the headline numbers and next actions link to the sections they name"
grep -q '<a class="stat-card" href="#close"' "$out_html" ||
    fail "the close-candidate stat card must link to the Close now section"
grep -q '<a class="stat-card" href="#decisions"' "$out_html" ||
    fail "the decisions stat card must link to the Decisions section"
grep -q '<a class="stat-card" href="#every-issue"' "$out_html" ||
    fail "the open-issues stat card must link to the Every issue table"
grep -q '<li><a href="#close">Review ' "$out_html" ||
    fail "a What-to-do-next item must link to the section it names"
grep -q '<a href="#close"><span class="swatch"' "$out_html" ||
    fail "the masthead ribbon legend must link to its section"

echo "==> report: sections from Close now down are collapsible and start collapsed"
for sec in close milestones parents themes decisions completed findings conformance bots every-issue; do
    grep -q "<details class=\"sect\" id=\"sec-$sec\"><summary>" "$out_html" ||
        fail "section $sec must be a collapsible <details>"
done
grep -q '<details class="sect" id="sec-close" open' "$out_html" &&
    fail "collapsible sections must start collapsed (no open attribute)"
grep -q '<h2 id="milestones">Milestones <span class="pill">' "$out_html" ||
    fail "a collapsed section must still show its count on the summary"
grep -q 'function groomReveal' "$out_html" ||
    fail "HTML must open a collapsed section when a link targets something inside it"

# ── PR #1101 review findings (Codex, Greptile, Gemini) ──────────────────────
echo "==> report: the chart grid never forces a track wider than the viewport"
grep -q 'minmax(min(420px, 100%), 1fr)' "$out_html" ||
    fail "the chart grid must cap its minimum track at 100% or it overflows phone widths"

echo "==> report: printing carries the collapsed sections, not just their summaries"
grep -q 'beforeprint' "$out_html" ||
    fail "HTML must open collapsed sections for printing"
grep -q 'afterprint' "$out_html" ||
    fail "HTML must restore collapsed sections after printing"
grep -q 'details.sect::details-content' "$out_html" ||
    fail "HTML must carry the print fallback for paths that fire no print event"

echo "==> report: one family, one hue — every view agrees on what a verdict looks like"
# The redesign makes colour load-bearing, so a family that reads one way in
# the ribbon and another in the donut is a defect, not a detail. Checked as a
# rule over both series rather than one pinned pair (Codex on b225581f).
python3 - "$report" <<'PYEOF' || fail "a verdict family must use the same hue in the ribbon and the donut"
import re, sys
src = open(sys.argv[1]).read()
def hue(label, after):
    m = re.search(r'\{ label: "%s", count:.*?color: "(#[0-9a-f]{6})"' % re.escape(label), src[src.index(after):], re.S)
    return m.group(1) if m else None
ribbon = src.index('{ label: "Close", count: ($close|length)')
donut = src.index('{ label: "CLOSE-done"')
pairs = [("Needs info", "NEEDS-INFO")]
bad = [(r, d) for r, d in pairs if hue(r, src[:ribbon] and src[ribbon:]) != hue(d, src[donut:])]
for r, d in pairs:
    rh, dh = hue(r, src[ribbon:]), hue(d, src[donut:])
    if rh != dh:
        print("mismatch: ribbon %s=%s vs donut %s=%s" % (r, rh, d, dh), file=sys.stderr)
sys.exit(1 if any(hue(r, src[ribbon:]) != hue(d, src[donut:]) for r, d in pairs) else 0)
PYEOF

echo "==> report: a duplicate close keeps a close-family hue, not the needs-info hue"
grep -q '"CLOSE-dup", count:.*color: "#a40e26"' "$report" ||
    fail "CLOSE-dup must take a close-family colour"
grep -q '"CLOSE-dup".*#8250df' "$report" &&
    fail "CLOSE-dup must not reuse the needs-info purple"

echo "==> report: ribbon segments count exactly what their link lands on"
grep -q '{ label: "Close", count: ($close|length), color: "#d1242f", href: "#close" }' "$report" ||
    fail "the Close ribbon segment must count PENDING closes, matching the section it links to"
grep -q '{ label: "Decide", count: ($decisions|length)' "$report" ||
    fail "the Decide ribbon segment must count PENDING decisions"
grep -q '{ label: "Settled"' "$report" ||
    fail "completed work must have its own ribbon segment linking to Completed this run"

echo "==> report: a null verdict renders rather than aborting the run (Greptile on 512358e)"
null_disp="$tmp/null-verdict.json"
jq '.dispositions[0].verdict = null | .dispositions[0].priority = null' "$disp" >"$null_disp"
GROOM_NOW="2026-01-01 00:00 UTC" run "$report" render --dispositions "$null_disp" \
    --out-html "$tmp/null.html" --out-md "$tmp/null.md" >/dev/null
[ -s "$tmp/null.html" ] && [ -s "$tmp/null.md" ] ||
    fail "a null verdict must not abort the render — normalize at the row boundary, not at each use"
grep -q 'startswith() requires string' "$tmp/err" &&
    fail "the render must not reach startswith with a non-string verdict"

# Asserts the rule over one rendered report. Defined once because a single
# fixture does not reach every section that prints an issue reference: the
# proposals dataset assigns no milestones, so it never renders the
# milestone-health "oldest open issue" line (Greptile on a5878252).
assert_issue_refs_linked() {
    python3 - "$1" "$2" <<'PYEOF' || fail "$2: found an issue reference rendered as plain text instead of a link"
import re, sys
h = open(sys.argv[1]).read()
plain = re.findall(r'(?<!>)#(\d+) — ', h)
if plain:
    print(sys.argv[2], "unlinked issue references:", plain[:5], file=sys.stderr)
sys.exit(1 if plain else 0)
PYEOF
}

echo "==> report: every issue reference in the HTML is a link, wherever it appears"
proposals_html="$tmp/proposals-links.html"
run "$report" render --dispositions "$proposals_disp" --out-html "$proposals_html" \
    --out-md "$tmp/proposals-links.md" >/dev/null
assert_issue_refs_linked "$proposals_html" "proposals render"

# A dataset whose rows carry a milestone, so milestone health renders its
# oldest-open-issue reference and that link path is actually covered.
ms_disp="$tmp/milestone-links.json"
jq '.dispositions |= map(.milestone = "v1")
    | .milestones = [{"number":1,"title":"v1","state":"open","open_issues":3,"closed_issues":1}]' \
    "$disp" >"$ms_disp"
ms_html="$tmp/milestone-links.html"
run "$report" render --dispositions "$ms_disp" --out-html "$ms_html" \
    --out-md "$tmp/milestone-links.md" >/dev/null
grep -q 'oldest open issue' "$ms_html" ||
    fail "the milestone fixture must actually render a milestone-health line, or it proves nothing"
assert_issue_refs_linked "$ms_html" "milestone-health render"

echo "==> report: no close verdict is drawn in a priority band's colour, in any view"
# Stated as a rule over both series. Two rounds fixed CLOSE-dup and then
# CLOSE-wrong-repo one at a time; what has to hold is that no close verdict
# ever wears a hue that means a priority band (Codex on 467e1af0).
python3 - "$report" <<'PYEOF' || fail "a CLOSE-* verdict is drawn in a colour that means a priority band"
import re, sys
src = open(sys.argv[1]).read()
closes = dict(re.findall(r'\{ label: "(CLOSE-[\w-]+)", count:.*?color: "(#[0-9a-f]{6})"', src, re.S))
bands = dict(re.findall(r'\{ label: "(High|Medium|Low)", count:.*?color: "(#[0-9a-f]{6})"', src, re.S))
clash = {v: c for v, c in closes.items() if c in set(bands.values())}
if clash:
    print("close verdicts wearing a priority hue:", clash, "bands:", bands, file=sys.stderr)
sys.exit(1 if clash else 0)
PYEOF

echo "==> report: the disposition split is available without colour or a pointer"
grep -q 'class="minibar" role="img" aria-label=' "$out_html" ||
    fail "each priority band's split must carry an accessible name, not a hover-only title"
grep -q '<p class="matrix-text">' "$out_html" ||
    fail "the disposition split must also be stated in text, for readers who cannot separate the hues"

echo "==> report: the unverified remainder cannot read as empty track"
grep -q 'color: "var(--muted)"' "$report" ||
    fail "the unverified slice must use a theme token that stays legible against the track in both themes"
grep -q '#adb5bd' "$report" &&
    fail "the low-contrast unverified grey must not come back"

echo "==> report: a badge that can carry an issue title wraps, wherever it is rendered"
grep -q 'white-space: normal; overflow-wrap: anywhere; }' "$out_html" ||
    fail "badges must wrap by default — scoping the override to table cells left milestone health overflowing"
grep -q 'badge-priority-P3 { white-space: nowrap; }' "$out_html" ||
    fail "the short, bounded priority badges should still refuse to break"

echo "==> report: issue links point at the host the audit ran against"
GROOM_NOW="2026-01-01 00:00 UTC" GH_HOST=git.example.com run "$report" render \
    --dispositions "$disp" --out-html "$tmp/ghe.html" --out-md "$tmp/ghe.md" >/dev/null
grep -q 'href="https://git.example.com/' "$tmp/ghe.html" ||
    fail "GH_HOST must decide the issue-link host, or an Enterprise audit links to a public repo"
grep -q 'href="https://github.com/' "$tmp/ghe.html" &&
    fail "no link may fall back to the public host once GH_HOST is set"
grep -q 'href="https://github.com/' "$out_html" ||
    fail "with GH_HOST unset the public host is still the default"

echo "==> report: a priority band means the same colour in the card as in the chart"
# Asserted against the rendered report, not the source: what matters is the
# colour a reader sees on the card versus the one the chart gives that band.
python3 - "$out_html" <<'PYEOF' || fail "the High priority card must use the High hue, not Medium's"
import re, sys
h = open(sys.argv[1]).read()
rail = re.search(r'--rail: var\(--(\w+)\)[^>]*><div class="stat-num">[^<]*</div><div class="stat-label">High priority', h)
danger = re.search(r'--danger:\s*(#[0-9a-f]{6})', h)
warn = re.search(r'--warn:\s*(#[0-9a-f]{6})', h)
chart_high = re.search(r'background:(#[0-9a-f]{6})" title="High:', h)
if not (rail and danger and warn and chart_high):
    print("could not locate:", bool(rail), bool(danger), bool(warn), bool(chart_high), file=sys.stderr)
    sys.exit(1)
token = {"danger": danger.group(1), "warn": warn.group(1)}.get(rail.group(1))
ok = token is not None and token.lower() == chart_high.group(1).lower()
if not ok:
    print("card rail", rail.group(1), token, "vs chart High", chart_high.group(1), file=sys.stderr)
sys.exit(0 if ok else 1)
PYEOF

echo "==> report: every link lands on a section that was rendered"
python3 - "$out_html" <<'PYEOF' || fail "found an in-page link with no destination"
import re, sys
h = open(sys.argv[1]).read()
ids = set(re.findall(r'id="([^"]+)"', h))
dead = sorted({t for t in re.findall(r'href="#([^"]+)"', h) if t not in ids})
if dead:
    print("dead anchors:", dead, file=sys.stderr)
sys.exit(1 if dead else 0)
PYEOF

echo "==> report: a link and its destination are scoped to the same population"
grep -q 'of the \\(if $unverified_n > 0 then "audited issues" else "backlog" end)' "$report" ||
    fail "row-derived stat cards must measure against the audited rows they can see"

echo "==> report: render is byte-identical for same input and GROOM_NOW (deterministic)"
out_html2="$tmp/report2.html"
out_md2="$tmp/report2.md"
GROOM_NOW="2026-01-01 00:00 UTC" run "$report" render --dispositions "$disp" \
    --out-html "$out_html2" --out-md "$out_md2" >/dev/null
cmp -s "$out_html" "$out_html2" || fail "HTML render must be byte-identical on repeated runs with same GROOM_NOW"
cmp -s "$out_md" "$out_md2" || fail "Markdown render must be byte-identical on repeated runs with same GROOM_NOW"

echo "==> report: renders Conformance section and pre-audit triage stat (Issue #1064, AC3, AC4)"
conf_md="$tmp/conf-report.md"
conf_html="$tmp/conf-report.html"
run "$report" render --dispositions "$conf_disp" --out-html "$conf_html" --out-md "$conf_md" >/dev/null
grep -q "## Conformance" "$conf_md" || fail "markdown must render ## Conformance section"
grep -q "Pre-audit triage pass: ran" "$conf_md" || fail "markdown must report pre-audit triage pass in Stats"
grep -q "### Title" "$conf_md" || fail "markdown must group conformance defects by kind"
grep -q "(proposed fix: a retitle plan row)" "$conf_md" || fail "markdown must show proposed fix"
grep -q 'id="conformance"' "$conf_html" || fail "HTML must render conformance section"
grep -q 'Pre-audit triage' "$conf_html" || fail "HTML must show pre-audit triage stat"

echo "==> report: conformance defects prevent clean backlog message and show in What to do next"
conf_defect_disp="$tmp/conf-defect-disp.json"
cat >"$conf_defect_disp" <<'JSON'
{
  "repo": "o/r",
  "dispositions": [],
  "stats": {"open_total": 1, "close_candidates": 0, "decisions": 0, "high_priority": 0, "unverified": []},
  "conformance_defects": [{"number": 1, "title": "t", "kind": "Title", "defect": "malformed title", "fix": "a retitle plan row"}]
}
JSON
conf_defect_md="$tmp/conf-defect-report.md"
conf_defect_html="$tmp/conf-defect-report.html"
run "$report" render --dispositions "$conf_defect_disp" --out-html "$conf_defect_html" --out-md "$conf_defect_md" >/dev/null
grep -q "Nothing to do — backlog is clean" "$conf_defect_md" &&
    fail "conformance defects must prevent clean backlog message in markdown"
grep -q "Nothing to do — backlog is clean" "$conf_defect_html" &&
    fail "conformance defects must prevent clean backlog message in html"
grep -q "Resolve 1 conformance defect" "$conf_defect_md" ||
    fail "What to do next must note conformance defects in markdown"
grep -q "Resolve 1 conformance defect" "$conf_defect_html" ||
    fail "What to do next must note conformance defects in html"

echo "==> SKILL.md: documents pre-audit triage pass and scratch sharing (Issue #1064, AC4)"
grep -q "Pre-audit triage pass" "./ai/skills/universal/groom/SKILL.md" ||
    fail "SKILL.md must document pre-audit triage pass"
grep -q "triage-scan.json" "./ai/skills/universal/groom/SKILL.md" ||
    fail "SKILL.md must document scratch sharing with triage"

# ── Issue #1062 & #1063: 20-decision ranking, milestone health, themes, titles ──
echo "==> report: ranks 20 decisions into Top five (with reasons), Next ten, and Remainder by area"
dec_scan="$tmp/dec-scan.json"
cat >"$dec_scan" <<'JSON'
{
  "repo": "o/r",
  "open_total": 20,
  "milestones": [
    {"number":1,"title":"v1","state":"open","description":"Release 1","open_issues":5,"closed_issues":10}
  ],
  "open": [
    {"number":1,"title":"Decision issue 1","bot_owned":false,"age_days":100,"days_since_update":1,"blocked_by_count":5,"milestone":"v1"},
    {"number":2,"title":"Decision issue 2","bot_owned":false,"age_days":90,"days_since_update":1,"blocked_by_count":4,"milestone":"v1"},
    {"number":3,"title":"Decision issue 3","bot_owned":false,"age_days":80,"days_since_update":1,"blocked_by_count":3,"milestone":"v1"},
    {"number":4,"title":"Decision issue 4","bot_owned":false,"age_days":70,"days_since_update":1,"blocked_by_count":2,"milestone":"v1"},
    {"number":5,"title":"Decision issue 5","bot_owned":false,"age_days":60,"days_since_update":1,"blocked_by_count":1,"milestone":"v1"},
    {"number":6,"title":"Decision issue 6","bot_owned":false,"age_days":50,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":7,"title":"Decision issue 7","bot_owned":false,"age_days":45,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":8,"title":"Decision issue 8","bot_owned":false,"age_days":40,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":9,"title":"Decision issue 9","bot_owned":false,"age_days":35,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":10,"title":"Decision issue 10","bot_owned":false,"age_days":30,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":11,"title":"Decision issue 11","bot_owned":false,"age_days":25,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":12,"title":"Decision issue 12","bot_owned":false,"age_days":20,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":13,"title":"Decision issue 13","bot_owned":false,"age_days":18,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":14,"title":"Decision issue 14","bot_owned":false,"age_days":16,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":15,"title":"Decision issue 15","bot_owned":false,"age_days":14,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":16,"title":"Decision issue 16","bot_owned":false,"age_days":12,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":17,"title":"Decision issue 17","bot_owned":false,"age_days":10,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":18,"title":"Decision issue 18","bot_owned":false,"age_days":8,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":19,"title":"Decision issue 19","bot_owned":false,"age_days":6,"days_since_update":1,"blocked_by_count":0,"milestone":null},
    {"number":20,"title":"Decision issue 20","bot_owned":false,"age_days":4,"days_since_update":1,"blocked_by_count":0,"milestone":null}
  ]
}
JSON
dec_rows="$tmp/dec-rows.jsonl"
: >"$dec_rows"
for i in $(seq 1 20); do
    p="medium"
    grp="area-b"
    if [ "$i" -le 5 ]; then
        p="high"
        grp="area-a"
    elif [ "$i" -gt 15 ]; then
        grp="area-c"
    fi
    printf '{"number":%d,"verdict":"NEEDS-DECISION","priority":"%s","question":"Should we do task %d?","recommendation":"Yes, do task %d","group":"%s","evidence":"","reason":"important"}\n' \
        "$i" "$p" "$i" "$i" "$grp" >>"$dec_rows"
done
dec_proposals="$tmp/dec-proposals.json"
cat >"$dec_proposals" <<'JSON'
{
  "milestones": [
    {"action":"create","title":"v2","issues":[16,17],"reason":"Next major release"},
    {"action":"rename","title":"v1","new_title":"v1.0","issues":[1,2],"reason":"Semantic versioning"},
    {"action":"widen","title":"v1","issues":[3,4],"reason":"Scope expansion"},
    {"action":"close","title":"v1","issues":[5],"reason":"Milestone done"}
  ],
  "themes": [
    {"title":"Architecture overhaul","issues":[1,2,3],"reason":"Shared domain redesign","recommended_vehicle":"adr"}
  ],
  "process_findings": [
    {"finding":"Stale issues lacking area labels","recommended_action":"Run triage audit and add area labels"}
  ]
}
JSON
dec_disp="$tmp/dec-disp.json"
[ "$(run "$verdicts" join --repo "o/r" --scan "$dec_scan" --out "$dec_disp" \
    --proposals "$dec_proposals" "$dec_rows")" = 0 ] ||
    fail "join 20 decisions should succeed: $(cat "$tmp/out" "$tmp/err")"

dec_html="$tmp/dec-report.html"
dec_md="$tmp/dec-report.md"
GROOM_NOW="2026-01-01 00:00 UTC" run "$report" render --dispositions "$dec_disp" \
    --out-html "$dec_html" --out-md "$dec_md" >/dev/null

# Assert ranking sections in Markdown:
grep -q "### Top five" "$dec_md" || fail "Decisions must have 'Top five' heading"
grep -q "### Next ten" "$dec_md" || fail "Decisions must have 'Next ten' heading"
grep -q "### Remainder by area" "$dec_md" || fail "Decisions must have 'Remainder by area' heading"

# Top five ranking checks: issues 1-5 must be in top five with reasons
for i in $(seq 1 5); do
    grep -q "#$i — Decision issue $i" "$dec_md" || fail "Issue #$i must be in report with title"
done
grep -q "Why ranked in top five:" "$dec_md" || fail "Top five must include ranking rationale"
grep -q "How to respond:" "$dec_md" || fail "Decisions must include how to respond guidance"

# Milestone proposals with health:
grep -q "create v2" "$dec_md" || fail "Milestones must show create action"
grep -q "rename v1 → v1.0" "$dec_md" || fail "Milestones must show rename action"
grep -q "widen v1" "$dec_md" || fail "Milestones must show widen action"
grep -q "close v1" "$dec_md" || fail "Milestones must show close action"
grep -q "health: open: 5, closed: 10, oldest open issue: #1 — Decision issue 1 (100 days old)" "$dec_md" ||
    fail "Milestones must show health with open/closed counts and oldest open issue"

# Spec-worthy themes:
grep -q "## Spec-worthy themes" "$dec_md" || fail "Spec-worthy themes section must be present"
grep -q "Architecture overhaul" "$dec_md" || fail "Theme title must appear"
grep -q "Recommended vehicle: adr" "$dec_md" || fail "Theme recommended vehicle must appear"
grep -q "#1 — Decision issue 1" "$dec_md" || fail "Theme candidate issues must include titles"

# Process findings table:
grep -q "| Finding | Recommended action |" "$dec_md" || fail "Process findings must render as two-column table"
grep -q "Stale issues lacking area labels" "$dec_md" || fail "Process finding text must appear in table"
grep -q "Run triage audit and add area labels" "$dec_md" || fail "Process finding recommendation must appear in table"

# Issue titles alongside numbers everywhere:
# In dec_md, ensure no bare '#N' appears without an em-dash or outside a table row.
bare_numbers="$(grep -v "^|" "$dec_md" | grep -v -- " — " | grep -E "#[0-9]+" || true)"
[ -z "$bare_numbers" ] || fail "Found bare issue numbers without titles in report: $bare_numbers"

# ── groom-scan.sh ────────────────────────────────────────────────────────────
echo "==> scan: read-only, computes age/bot_owned/title health, notes board access"
cat >"$stub_dir/open-issues.json" <<'JSON'
[
  {"number":1,"title":"(ci): Fix the parser","body":"x","labels":[{"name":"area:ci"}],
   "milestone":null,"assignees":[],"author":{"login":"alice","type":"User","is_bot":false},
   "createdAt":"2025-01-01T00:00:00Z","updatedAt":"2025-01-01T00:00:00Z"},
  {"number":2,"title":"legacy unscoped title","body":"y","labels":[],
   "milestone":null,"assignees":[],"author":{"login":"dependabot[bot]","type":"Bot","is_bot":true},
   "createdAt":"2025-01-01T00:00:00Z","updatedAt":"2025-01-01T00:00:00Z"}
]
JSON
# TWO JSON arrays, concatenated back to back: gh api --paginate on an
# array-shaped endpoint writes one JSON array PER PAGE to stdout — it does
# not merge pages into a single array, and it does not unwrap a page into a
# stream of bare elements (Codex review on PR #1032, comment 4011648559).
# This fixture simulates a two-page result; groom-scan.sh must flatten both
# pages into one flat milestones list.
cat >"$stub_dir/milestones.json" <<'JSON'
[{"number":1,"title":"v1","state":"open","description":"","open_issues":1,"closed_issues":0}]
[{"number":2,"title":"v2","state":"closed","description":"d","open_issues":0,"closed_issues":3}]
JSON
: >"$GH_STUB_LOG"
scan_out="$tmp/scan-live.json"
[ "$(run "./ai/skills/universal/groom/assets/groom-scan.sh" --repo "$repo" --out "$scan_out")" = 0 ] ||
    fail "groom-scan should succeed: $(cat "$tmp/out" "$tmp/err")"
grep -qE "^issue (edit|close|comment) " "$GH_STUB_LOG" && fail "scan must never write"
[ "$(jq -r '.open | length' "$scan_out")" = 2 ] || fail "scan must carry every open issue"
[ "$(jq -r '.open[1].bot_owned' "$scan_out")" = "true" ] || fail "scan must flag bot_owned"
[ "$(jq -r '.open[1].title_valid' "$scan_out")" = "false" ] || fail "scan must flag an invalid title"
[ "$(jq -r '.open[0].age_days' "$scan_out")" != "null" ] || fail "scan must compute age_days"
[ "$(jq -r '.milestones | length' "$scan_out")" = 2 ] ||
    fail "scan must flatten every paginated milestones page into one list"
[ "$(jq -r '.milestones[0].number' "$scan_out")" = 1 ] || fail "scan must carry page 1's milestone"
[ "$(jq -r '.milestones[1].number' "$scan_out")" = 2 ] || fail "scan must carry page 2's milestone"
[ "$(jq -r '.board_access' "$scan_out")" != "null" ] || fail "scan must note board access"
[ "$(jq -r '.open[0].conformance.title_valid' "$scan_out")" = "true" ] || fail "scan must attach conformance.title_valid"
[ "$(jq -r '.open[1].conformance.title_valid' "$scan_out")" = "false" ] || fail "scan must attach conformance.title_valid for issue 2"
[ "$(jq -r '.open[1].conformance.flags | length' "$scan_out")" -gt 0 ] || fail "scan must compute conformance flags"

echo "==> scan: missing Layer is reported while layer:none counts as decided"
jq -e '.open[0].conformance.axis_state.layer == "none"
       and (.open[0].conformance.flags | index("axis-missing:layer") != null)' \
    "$scan_out" >/dev/null || fail "groom must report an issue with no layer label"
cp "$stub_dir/open-issues.json" "$tmp/issues-before-layer.json"
cp "$stub_dir/labels.json" "$tmp/labels-before-layer.json"
# A portable consumer with no manifest discovers explicit none from live labels.
cat >"$stub_dir/labels.json" <<'JSON'
[{"name":"area:ci"}, {"name":"domain:project-tracking"}, {"name":"layer:none"},
 {"name":"task"}, {"name":"needs-triage"}]
JSON
scan_script="$PWD/ai/skills/universal/groom/assets/groom-scan.sh"
# Otherwise complete classification isolates the needs-triage decision to Layer.
jq '.[0].labels = [{name: "area:ci"}, {name: "domain:project-tracking"},
                    {name: "task"}, {name: "needs-triage"}]' \
    "$stub_dir/open-issues.json" >"$tmp/layer-issues.json"
cp "$tmp/layer-issues.json" "$stub_dir/open-issues.json"
missing_layer_out="$tmp/scan-missing-layer.json"
[ "$(cd "$tmp" && run "$scan_script" --repo "$repo" --out "$missing_layer_out")" = 0 ] ||
    fail "missing Layer scan must succeed: $(cat "$tmp/out" "$tmp/err")"
jq -e '.open[0].conformance.flags
       | index("axis-missing:layer") != null and index("partially-classified") != null
         and index("needs-triage-removable") == null' "$missing_layer_out" >/dev/null ||
    fail "missing Layer must keep the groom issue partially classified"
jq '.[0].labels += [{name: "layer:none"}]' "$stub_dir/open-issues.json" >"$tmp/layer-issues.json"
cp "$tmp/layer-issues.json" "$stub_dir/open-issues.json"
none_layer_out="$tmp/scan-none-layer.json"
[ "$(cd "$tmp" && run "$scan_script" --repo "$repo" --out "$none_layer_out")" = 0 ] ||
    fail "layer:none scan must succeed: $(cat "$tmp/out" "$tmp/err")"
jq -e '.open[0].conformance.axis_state.layer == "ok"
       and (.open[0].conformance.flags | index("axis-missing:layer") == null)
       and (.open[0].conformance.flags | index("partially-classified") == null)
       and (.open[0].conformance.flags | index("needs-triage-removable") != null)' \
    "$none_layer_out" >/dev/null || fail "groom must accept explicit layer:none"

echo "==> scan: absent Layer requeues triage, explicit layer:none does not"
jq '.[0].labels |= map(select(.name != "layer:none" and .name != "needs-triage"))' \
    "$stub_dir/open-issues.json" >"$tmp/layer-issues.json"
cp "$tmp/layer-issues.json" "$stub_dir/open-issues.json"
missing_nt_out="$tmp/scan-layer-missing-needs-triage.json"
[ "$(cd "$tmp" && run "$scan_script" --repo "$repo" --out "$missing_nt_out")" = 0 ] ||
    fail "missing needs-triage scan must succeed: $(cat "$tmp/out" "$tmp/err")"
jq -e '.open[0].conformance.flags
       | index("axis-missing:layer") != null and index("missing-needs-triage") != null' \
    "$missing_nt_out" >/dev/null || fail "groom must flag missing Layer without needs-triage"
jq '.[0].labels += [{name: "layer:none"}]' "$stub_dir/open-issues.json" >"$tmp/layer-issues.json"
cp "$tmp/layer-issues.json" "$stub_dir/open-issues.json"
decided_nt_out="$tmp/scan-layer-decided-no-needs-triage.json"
[ "$(cd "$tmp" && run "$scan_script" --repo "$repo" --out "$decided_nt_out")" = 0 ] ||
    fail "decided Layer scan must succeed: $(cat "$tmp/out" "$tmp/err")"
jq -e '.open[0].conformance.axis_state.layer == "ok"
       and (.open[0].conformance.flags | index("axis-missing:layer") == null)
       and (.open[0].conformance.flags | index("missing-needs-triage") == null)' \
    "$decided_nt_out" >/dev/null || fail "layer:none must not flag missing needs-triage"

cp "$tmp/issues-before-layer.json" "$stub_dir/open-issues.json"
cp "$tmp/labels-before-layer.json" "$stub_dir/labels.json"

echo "==> scan: an empty milestones page flattens to an empty list, not an error"
cat >"$stub_dir/milestones.json" <<'JSON'
[]
JSON
: >"$GH_STUB_LOG"
empty_ms_out="$tmp/scan-empty-milestones.json"
[ "$(run "./ai/skills/universal/groom/assets/groom-scan.sh" --repo "$repo" --out "$empty_ms_out")" = 0 ] ||
    fail "groom-scan with an empty milestones page should succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(jq -r '.milestones | length' "$empty_ms_out")" = 0 ] ||
    fail "an empty milestones page must flatten to an empty list, not error"

echo "==> scan: a failed milestones request is fatal, not an empty list (Codex 4012242594)"
: >"$GH_STUB_LOG"
fail_ms_out="$tmp/scan-milestones-fail.json"
[ "$(run env GH_STUB_FAIL_MILESTONES=1 "./ai/skills/universal/groom/assets/groom-scan.sh" \
    --repo "$repo" --out "$fail_ms_out")" = 2 ] ||
    fail "a failed milestones request must be fatal: $(cat "$tmp/out" "$tmp/err")"
[ ! -f "$fail_ms_out" ] || fail "a failed scan must not write --out"
grep -qi "milestone" "$tmp/err" || fail "the refusal must mention milestones"

echo "==> scan: refuses (exit 4, naming --limit) when the result hits --limit exactly"
: >"$GH_STUB_LOG"
[ "$(run "./ai/skills/universal/groom/assets/groom-scan.sh" --repo "$repo" \
    --limit 2 --out "$tmp/scan-truncated.json")" = 4 ] ||
    fail "a scan returning exactly --limit issues must exit 4"
grep -q -- "--limit" "$tmp/err" || fail "refusal must name --limit"
[ ! -f "$tmp/scan-truncated.json" ] || fail "a refused scan must not write --out"

# Challenge round 2, finding 1: guard_out_path's GROOM_SCRATCH canonicalization
# (#1079) had no coverage at all in this file before this case.
echo "==> scan: GROOM_SCRATCH itself missing is refused (exit 4) when --out is given"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_SCRATCH="$tmp/scan-scratch-missing" \
    "./ai/skills/universal/groom/assets/groom-scan.sh" --repo "$repo" \
    --out "$tmp/scan-scratch-missing/scan.json")" = 4 ] ||
    fail "a missing GROOM_SCRATCH with --out given must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -q -- "does not exist" "$tmp/err" || fail "the refusal must say the scratch directory does not exist"

echo "==> scan: --out inside a SYMLINKED GROOM_SCRATCH is still accepted"
scan_scratch_real="$tmp/scan-scratch-real"
mkdir -p "$scan_scratch_real"
scan_scratch_link="$tmp/scan-scratch-link"
ln -s "$scan_scratch_real" "$scan_scratch_link"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_SCRATCH="$scan_scratch_link" \
    "./ai/skills/universal/groom/assets/groom-scan.sh" --repo "$repo" \
    --out "$scan_scratch_link/scan.json")" = 0 ] ||
    fail "--out inside a symlinked scratch dir should still succeed: $(cat "$tmp/out" "$tmp/err")"
[ -f "$scan_scratch_real/scan.json" ] || fail "the scan output must actually land under the real scratch dir"

# Review round 1, finding 1: guard_out_path returns early, before the
# scratch-existence check, when --out is omitted (groom-scan.sh's Exit:
# docstring documents this conditioning) — every other case in this file
# passes --out, so that early-return path itself was never exercised.
echo "==> scan: a broken GROOM_SCRATCH is not refused when --out is omitted"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_SCRATCH="$tmp/scan-scratch-never-created" \
    "./ai/skills/universal/groom/assets/groom-scan.sh" --repo "$repo")" = 0 ] ||
    fail "a scan with no --out must ignore a broken GROOM_SCRATCH entirely: $(cat "$tmp/out" "$tmp/err")"

# Review round 2, finding 1: guard_out_path's OTHER exit-4 branch (--out
# resolves outside an existing GROOM_SCRATCH) had no coverage for
# groom-scan.sh anywhere, unlike groom-report.sh/groom-verdicts.sh, even
# though this branch's comparison logic is exactly what #1079 changed.
echo "==> scan: --out outside an existing GROOM_SCRATCH is refused"
scan_scratch_existing="$tmp/scan-scratch-existing"
mkdir -p "$scan_scratch_existing"
[ "$(run env GROOM_SCRATCH="$scan_scratch_existing" \
    "./ai/skills/universal/groom/assets/groom-scan.sh" --repo "$repo" \
    --out "$tmp/scan-escape.json")" = 4 ] ||
    fail "--out outside the run's scratch dir must exit 4"
grep -q -- "must live under this run's scratch" "$tmp/err" ||
    fail "the refusal must explain the scratch-dir binding"
[ ! -f "$tmp/scan-escape.json" ] || fail "a refused --out must never be written (prompt-injection escape)"

echo "==> report: is deterministic (byte-identical on an unchanged dataset)"
out_html2="$tmp/report2.html"
GROOM_NOW="2026-01-01 00:00 UTC" run "$report" render --dispositions "$disp" \
    --out-html "$out_html2" --out-md "$tmp/report2.md" >/dev/null
diff -u "$out_html" "$out_html2" >&2 || fail "re-render of the same dataset must be byte-identical"

echo "==> report: a title containing a literal pipe does not corrupt the Markdown table"
pipe_disp="$tmp/pipe-disp.json"
cat >"$pipe_disp" <<'JSON'
{"repo":"o/r","dispositions":[
  {"number":9,"title":"Support a | b pipeline syntax","verdict":"KEEP","priority":"low","reason":"still needed | still valid","group":"ci","status":"PENDING"}
],"stats":{"open_total":1,"close_candidates":0,"decisions":0,"high_priority":0},"milestones":[]}
JSON
run "$report" render --dispositions "$pipe_disp" --out-html "$tmp/pipe.html" \
    --out-md "$tmp/pipe.md" >/dev/null
pipe_row="$(grep '^| #9 ' "$tmp/pipe.md")"
[ -n "$pipe_row" ] || fail "the #9 table row must be a single line"
[ "$(printf '%s\n' "$pipe_row" | awk -F' \\| ' '{print NF}')" = 6 ] ||
    fail "an escaped pipe must not add a phantom table column: $pipe_row"

echo "==> report: after outcomes merge, a DONE close/DECIDED decision moves from the actionable sets to Completed this run (Codex 4012242626)"
done_outcomes="$tmp/done-close-outcomes.jsonl"
cat >"$done_outcomes" <<'JSON'
{"issue":1,"op":"close","status":"DONE","at":"2026-01-01T00:00:00Z"}
{"issue":3,"op":"decision","status":"DECIDED 2026-01-01","at":"2026-01-01T00:00:00Z"}
JSON
done_md="$tmp/done.md"
run "$report" render --dispositions "$disp" --outcomes "$done_outcomes" \
    --out-html "$tmp/done.html" --out-md "$done_md" >/dev/null
close_now_section="$(sed -n '/^## Close now$/,/^## /p' "$done_md")"
grep -q '| #1 |' <<<"$close_now_section" &&
    fail "a DONE close must not remain listed under Close now"
grep -q '| #4 |' <<<"$close_now_section" ||
    fail "an untouched close candidate must still be listed under Close now"
decisions_section="$(sed -n '/^## Decisions$/,/^## /p' "$done_md")"
grep -q '#3 —' <<<"$decisions_section" &&
    fail "a DECIDED decision must not remain listed under Decisions"
completed_section="$(sed -n '/^## Completed this run$/,/^## /p' "$done_md")"
grep -q '#1 —' <<<"$completed_section" ||
    fail "a DONE close must be listed under Completed this run"
grep -q '#3 —' <<<"$completed_section" ||
    fail "a DECIDED decision must be listed under Completed this run"
grep -qF -- "- Close candidates: 2" "$done_md" ||
    fail "the Stats close-candidate count must reflect PENDING rows only"
grep -qF -- "- Decisions needed: 0" "$done_md" ||
    fail "the Stats decisions count must reflect PENDING rows only"
done_html="$tmp/done.html"
grep -qF "Completed this run" "$done_html" || fail "HTML must also render the Completed this run section"
grep -qF "close — status: DONE" "$done_html" || fail "HTML Completed this run must show the DONE close"

echo "==> report: outcomes are keyed by (issue, op) — a retitle outcome never marks the same issue's CLOSE row done (Codex 4012885408)"
retitle_only_outcomes="$tmp/retitle-only-outcomes.jsonl"
cat >"$retitle_only_outcomes" <<'JSON'
{"issue":1,"op":"retitle","status":"DONE","at":"2026-01-01T00:00:00Z"}
JSON
retitle_only_md="$tmp/retitle-only.md"
run "$report" render --dispositions "$disp" --outcomes "$retitle_only_outcomes" \
    --out-html "$tmp/retitle-only.html" --out-md "$retitle_only_md" >/dev/null
close_now_retitle_section="$(sed -n '/^## Close now$/,/^## /p' "$retitle_only_md")"
grep -q '| #1 |' <<<"$close_now_retitle_section" ||
    fail "a retitle-only outcome for #1 must leave its CLOSE row PENDING (still listed under Close now)"
completed_retitle_section="$(sed -n '/^## Completed this run$/,/^## /p' "$retitle_only_md")"
grep -q '#1 —' <<<"$completed_retitle_section" &&
    fail "a retitle outcome must never move #1 to Completed this run — that section is for the OP that matches the row's own verdict"

echo "==> report: an incomplete audit is never drawn as whole-backlog coverage (Codex/Greptile on PR #1101)"
partial_disp="$tmp/partial-disp.json"
jq '.stats.unverified = [5] | .stats.open_total = 5' "$disp" >"$partial_disp"
GROOM_NOW="2026-01-01 00:00 UTC" run "$report" render --dispositions "$partial_disp" \
    --out-html "$tmp/partial.html" --out-md "$tmp/partial.md" >/dev/null
grep -q 'of .* issue(s) audited' "$tmp/partial.html" ||
    fail "a partial audit must say how many of the backlog it covered"
grep -q 'Unverified' "$tmp/partial.html" ||
    fail "the unverified remainder must be drawn, not omitted from the proportions"
# The Unverified section is a sibling of Bot-owned, never nested inside it:
# nested, a partial audit hid its own gap inside an unrelated collapsed section.
python3 - "$tmp/partial.html" <<'PYEOF' || fail "Unverified must be a sibling section, not a child of Bot-owned"
import sys
h = open(sys.argv[1]).read()
i, j = h.index('id="sec-bots"'), h.index('id="sec-unverified"')
sys.exit(0 if h[i:j].count("</details>") >= 1 else 1)
PYEOF
[ "$(grep -c '<details class="sect"' "$tmp/partial.html")" = "$(grep -c '</details>' "$tmp/partial.html")" ] ||
    fail "every collapsible section must be closed exactly once"

echo "==> report: renders an Unverified section only when stats.unverified is nonempty"
run "$report" render --dispositions "$missing_disp" --out-html "$tmp/unverified.html" \
    --out-md "$tmp/unverified.md" >/dev/null
grep -q "^## Unverified" "$tmp/unverified.md" || fail "Unverified section must render when unverified is nonempty"
grep -q "#5" "$tmp/unverified.md" || fail "Unverified section must name the uncovered issue"
unv_order="$(grep -n '^## ' "$tmp/unverified.md" | cut -d: -f2)"
unv_lines=()
while IFS= read -r unv_line; do unv_lines+=("$unv_line"); done <<<"$unv_order"
bot_idx=-1
unverified_idx=-1
for i in "${!unv_lines[@]}"; do
    case "${unv_lines[$i]}" in
    *"Bot-owned"*) bot_idx="$i" ;;
    "## Unverified") unverified_idx="$i" ;;
    esac
done
[ "$bot_idx" -ge 0 ] && [ "$unverified_idx" -eq $((bot_idx + 1)) ] ||
    fail "Unverified must come right after Bot-owned issues"
run "$report" render --dispositions "$disp" --out-html "$tmp/no-unverified.html" \
    --out-md "$tmp/no-unverified.md" >/dev/null
grep -q "^## Unverified" "$tmp/no-unverified.md" && fail "Unverified section must not render when unverified is empty"

echo "==> report: a nonempty stats.unverified prevents the clean-backlog message even with zero close/decision/finding rows (Codex 4012242642)"
grep -qF "Nothing to do — backlog is clean this run." "$tmp/unverified.md" &&
    fail "an audit with unverified (unallocated) issues must never be reported as clean"
grep -qF "Nothing to do — backlog is clean this run." "$tmp/unverified.html" &&
    fail "the HTML render must never report an unverified audit as clean either"

echo "==> report: a genuinely clean audit (no close/decisions/findings/unverified) still reports clean"
clean_disp="$tmp/clean-disp.json"
cat >"$clean_disp" <<'JSON'
{"repo":"o/r","dispositions":[
  {"number":1,"title":"Still relevant","verdict":"KEEP","priority":"low","reason":"still needed","group":"ci"}
],"stats":{"open_total":1,"close_candidates":0,"decisions":0,"high_priority":0,"unverified":[]},"milestones":[]}
JSON
clean_md="$tmp/clean.md"
run "$report" render --dispositions "$clean_disp" --out-html "$tmp/clean.html" --out-md "$clean_md" >/dev/null
grep -qF "Nothing to do — backlog is clean this run." "$clean_md" ||
    fail "a genuinely clean audit must still report the backlog as clean"

echo "==> report: Parent issues and Milestones render from dataset proposals"
run "$report" render --dispositions "$proposals_disp" --out-html "$tmp/proposals.html" \
    --out-md "$tmp/proposals.md" >/dev/null
grep -q "#1 — Parser work: #3 — Pick an approach, #4 — Duplicate report" "$tmp/proposals.md" ||
    fail "Parent issues must render a proposal's parent, title, and children in order with titles"
grep -q "rename v1 → v1.1" "$tmp/proposals.md" ||
    fail "Milestones must render proposal action, title, and new_title"
grep -q "health: open: " "$tmp/proposals.md" ||
    fail "Milestones must render milestone health"
grep -q "#3 — Pick an approach, #4 — Duplicate report" "$tmp/proposals.md" ||
    fail "Milestones must render candidate issues with titles beside numbers"
grep -q "Parser work" "$tmp/proposals.html" || fail "HTML must also render the parent proposal"
grep -q "v1.1" "$tmp/proposals.html" || fail "HTML must also render the milestone proposal"

echo "==> report: a nonexistent --outcomes path is an empty outcomes set, not an error (challenge round 2 confirming round, finding 2)"
missing_outcomes="$tmp/does-not-exist-yet/outcomes.jsonl"
[ ! -e "$missing_outcomes" ] || fail "test setup: outcomes path must not already exist"
[ "$(run "$report" render --dispositions "$disp" --outcomes "$missing_outcomes" \
    --out-html "$tmp/missing-outcomes.html" --out-md "$tmp/missing-outcomes.md")" = 0 ] ||
    fail "render with a nonexistent --outcomes path must exit 0: $(cat "$tmp/out" "$tmp/err")"
grep -q "no outcomes file yet at $missing_outcomes" "$tmp/err" ||
    fail "a missing --outcomes path must note it on stderr"
every_issue_section="$(sed -n '/^## Every issue$/,//p' "$tmp/missing-outcomes.md")"
[ "$(grep -c '^| #[0-9]' <<<"$every_issue_section")" = 5 ] ||
    fail "every disposition row must still render in the Every issue table"
while IFS= read -r status_col; do
    [ "$status_col" = "PENDING" ] || fail "every row must be PENDING when --outcomes is missing: got '$status_col'"
done < <(awk -F'|' '/^\| #[0-9]/{n=NF-1; gsub(/^ +| +$/, "", $n); print $n}' <<<"$every_issue_section")

# ── groom-report.sh: GROOM_SCRATCH path binding (Codex 4011648576) ─────────
report_scratch="$tmp/report-scratch"
mkdir -p "$report_scratch"
cp "$disp" "$report_scratch/dispositions.json"

echo "==> report: --dispositions outside GROOM_SCRATCH is refused"
[ "$(run env GROOM_SCRATCH="$report_scratch" "$report" render --dispositions "$disp" \
    --out-html "$report_scratch/out.html" --out-md "$report_scratch/out.md")" = 4 ] ||
    fail "--dispositions outside the run's scratch dir must exit 4"
grep -q -- "must live under this run's scratch directory" "$tmp/err" ||
    fail "the refusal must explain the scratch-dir binding"

echo "==> report: --out-html outside GROOM_SCRATCH is refused, even when other paths are inside it"
[ "$(run env GROOM_SCRATCH="$report_scratch" "$report" render \
    --dispositions "$report_scratch/dispositions.json" \
    --out-html "$tmp/escape.html" --out-md "$report_scratch/out.md")" = 4 ] ||
    fail "--out-html outside the run's scratch dir must exit 4"
[ ! -f "$tmp/escape.html" ] || fail "a refused --out-html must never be written (prompt-injection escape)"

echo "==> report: --out-md outside GROOM_SCRATCH is refused"
[ "$(run env GROOM_SCRATCH="$report_scratch" "$report" render \
    --dispositions "$report_scratch/dispositions.json" \
    --out-html "$report_scratch/out.html" --out-md "$tmp/escape.md")" = 4 ] ||
    fail "--out-md outside the run's scratch dir must exit 4"
[ ! -f "$tmp/escape.md" ] || fail "a refused --out-md must never be written (prompt-injection escape)"

echo "==> report: --outcomes outside GROOM_SCRATCH is refused"
[ "$(run env GROOM_SCRATCH="$report_scratch" "$report" render \
    --dispositions "$report_scratch/dispositions.json" --outcomes "$tmp/escape-outcomes.jsonl" \
    --out-html "$report_scratch/out.html" --out-md "$report_scratch/out.md")" = 4 ] ||
    fail "--outcomes outside the run's scratch dir must exit 4"

echo "==> report: every path under GROOM_SCRATCH succeeds"
[ "$(run env GROOM_SCRATCH="$report_scratch" "$report" render \
    --dispositions "$report_scratch/dispositions.json" \
    --out-html "$report_scratch/out.html" --out-md "$report_scratch/out.md")" = 0 ] ||
    fail "render with every path under the scratch dir should succeed: $(cat "$tmp/out" "$tmp/err")"

# Challenge round 2, finding 1: guard_scratch_path's GROOM_SCRATCH
# canonicalization (#1079) had no missing-scratch or symlinked-scratch case
# in this file before these two.
echo "==> report: GROOM_SCRATCH itself missing is refused (exit 4)"
[ "$(run env GROOM_SCRATCH="$tmp/report-scratch-missing" "$report" render \
    --dispositions "$disp" --out-html "$tmp/report-scratch-missing/out.html" \
    --out-md "$tmp/report-scratch-missing/out.md")" = 4 ] ||
    fail "a missing GROOM_SCRATCH must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -q -- "does not exist" "$tmp/err" || fail "the refusal must say the scratch directory does not exist"

echo "==> report: every path inside a SYMLINKED GROOM_SCRATCH is still accepted"
report_scratch_link="$tmp/report-scratch-link"
ln -s "$report_scratch" "$report_scratch_link"
[ "$(run env GROOM_SCRATCH="$report_scratch_link" "$report" render \
    --dispositions "$report_scratch_link/dispositions.json" \
    --out-html "$report_scratch_link/symlink-out.html" \
    --out-md "$report_scratch_link/symlink-out.md")" = 0 ] ||
    fail "render through a symlinked scratch dir should still succeed: $(cat "$tmp/out" "$tmp/err")"
[ -f "$report_scratch/symlink-out.html" ] ||
    fail "the html output must actually land under the real scratch dir"

echo "==> apply-plan / groom-decide: a mismatched --repo is refused when the run is bound"
noop_plan="$tmp/noop-plan.jsonl"
: >"$noop_plan"
[ "$(run env GROOM_REPO="$repo" "$apply" apply-plan --repo other/elsewhere \
    --plan-file "$noop_plan" --log "$tmp/apply.log")" = 4 ] ||
    fail "unbound repo apply-plan must exit 4"
[ "$(run env GROOM_REPO="$repo" "$apply" apply-plan --repo "$repo" \
    --plan-file "$noop_plan" --log "$tmp/apply.log")" = 0 ] ||
    fail "bound repo apply-plan must pass"
printf 'placeholder decision text\n' >"$tmp/noop-decision.md"
[ "$(run env GROOM_REPO="$repo" "$decide" --repo other/elsewhere --issue 1 \
    --decision-file "$tmp/noop-decision.md")" = 4 ] ||
    fail "unbound repo decide must exit 4"

# ── groom-apply.sh: write gate ──────────────────────────────────────────────
cat >"$stub_dir/issue-30.json" <<'JSON'
{"title":"(ci): Fix parser bug","body":"Details about parser bug.","labels":[{"name":"needs-triage"}],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
cat >"$stub_dir/issue-31.json" <<'JSON'
{"labels":[],"author":{"login":"dependabot[bot]","type":"Bot","is_bot":true}}
JSON
# validate_milestone_assign (Codex 4012242580) resolves this list in execute
# mode — reset it to a single page carrying "v1" (the groom-scan.sh section
# above left it at an empty page) so the write-gate tests below that assign
# "v1" keep passing.
cat >"$stub_dir/milestones.json" <<'JSON'
[{"number":1,"title":"v1","state":"open","description":"","open_issues":1,"closed_issues":0}]
JSON

echo "==> apply-plan: dry-run writes nothing"
plan="$tmp/plan.jsonl"
cat >"$plan" <<'JSONL'
{"op":"close","issue":30,"reason":"completed","comment":"done","bot_owned":false}
{"op":"retitle","issue":30,"title":"(ci): Fix the parser","previous_title":"(ci): Fix parser bug","bot_owned":false}
{"op":"milestone-assign","issue":30,"milestone_title":"v1","bot_owned":false}
{"op":"sub-issue-link","parent":1,"child":30}
JSONL
: >"$GH_STUB_LOG"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$plan" --log "$tmp/apply.log")" = 0 ] ||
    fail "dry-run apply-plan should succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "^PLAN " "$tmp/out" || fail "dry-run must print PLAN lines"
grep -qE "^issue (close|edit)" "$GH_STUB_LOG" && fail "dry-run must not call a gh write command"
[ ! -s "$tmp/apply.log" ] || fail "dry-run must not write the log file"

echo "==> apply-plan: --execute without GROOM_EXECUTE=1 is refused, writes nothing"
: >"$GH_STUB_LOG"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$plan" --log "$tmp/apply.log" --execute)" = 2 ] ||
    fail "--execute without the env gate must exit 2"
grep -qE "^issue (close|edit)" "$GH_STUB_LOG" && fail "refused execute must not call a gh write command"
[ ! -s "$tmp/apply.log" ] || fail "refused execute must not write the log file"

echo "==> apply-plan: --execute with the env gate applies and logs every write"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$plan" \
    --log "$tmp/apply.log" --execute)" = 0 ] ||
    fail "gated execute should succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "^WRITE gh issue close 30" "$tmp/apply.log" || fail "close must be logged before running"
grep -q "^WRITE gh issue edit 30 .*--title" "$tmp/apply.log" || fail "retitle must be logged"
grep -q "^WRITE gh issue edit 30 .*--milestone v1" "$tmp/apply.log" || fail "milestone-assign must be logged"
grep -q "^WRITE gh api repos/$repo/issues/1/sub_issues" "$tmp/apply.log" || fail "sub-issue-link must be logged"
grep -q "^issue close 30 " "$GH_STUB_LOG" || fail "close must actually run"

echo "==> apply-plan: milestone-assign is resolved against the repo's real milestone list in pass 1, before any write (Codex 4012242580)"
unknown_milestone_plan="$tmp/unknown-milestone-plan.jsonl"
cat >"$unknown_milestone_plan" <<'JSONL'
{"op":"close","issue":30,"reason":"completed","bot_owned":false}
{"op":"milestone-assign","issue":30,"milestone_title":"does-not-exist","bot_owned":false}
JSONL
: >"$GH_STUB_LOG"
unknown_milestone_log="$tmp/unknown-milestone.log"
: >"$unknown_milestone_log"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$unknown_milestone_plan" \
    --log "$unknown_milestone_log" --execute)" = 4 ] ||
    fail "a milestone_title absent from the repo's milestones must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -q "does-not-exist" "$tmp/err" || fail "the refusal must name the unresolved milestone title"
grep -qE "^issue close 30" "$GH_STUB_LOG" &&
    fail "an unresolvable milestone in a later row must prevent EVERY write, including an earlier valid close"
grep -q "^WRITE " "$unknown_milestone_log" && fail "no WRITE lines should be logged when pass 1 refuses"

echo "==> apply-plan: milestone-assign is not resolved against the live milestone list in dry-run mode"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$unknown_milestone_plan" \
    --log "$tmp/unknown-milestone-dry.log")" = 0 ] ||
    fail "dry-run must not resolve milestone titles: $(cat "$tmp/out" "$tmp/err")"
grep -q "^PLAN " "$tmp/out" || fail "dry-run must still print the PLAN line"

echo "==> apply-plan: milestone-assign also preflights the TARGET issue in pass 1; an unresolvable target aborts before ANY write (Codex 4012885414)"
unresolvable_target_plan="$tmp/unresolvable-target-plan.jsonl"
cat >"$unresolvable_target_plan" <<'JSONL'
{"op":"close","issue":30,"reason":"completed","bot_owned":false}
{"op":"milestone-assign","issue":80,"milestone_title":"v1","bot_owned":false}
JSONL
: >"$GH_STUB_LOG"
unresolvable_target_log="$tmp/unresolvable-target.log"
: >"$unresolvable_target_log"
[ "$(run env GROOM_EXECUTE=1 GH_STUB_UNRESOLVABLE_ISSUE=80 "$apply" apply-plan \
    --repo "$repo" --plan-file "$unresolvable_target_plan" \
    --log "$unresolvable_target_log" --execute)" = 4 ] ||
    fail "an unresolvable milestone-assign target must exit 4 in pass 1: $(cat "$tmp/out" "$tmp/err")"
grep -q "#80" "$tmp/err" || fail "the refusal must name the unresolvable target issue"
grep -qE "^issue close 30" "$GH_STUB_LOG" &&
    fail "an unresolvable milestone-assign target in a later row must prevent EVERY write, including an earlier valid close"
grep -q "^WRITE " "$unresolvable_target_log" && fail "no WRITE lines should be logged when pass 1 refuses"

echo "==> apply-plan: milestone-assign's target-issue preflight does not run in dry-run mode"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$unresolvable_target_plan" \
    --log "$tmp/unresolvable-target-dry.log")" = 0 ] ||
    fail "dry-run must not resolve the milestone-assign target issue: $(cat "$tmp/out" "$tmp/err")"
grep -q "^PLAN " "$tmp/out" || fail "dry-run must still print the PLAN line"

echo "==> apply-plan: WRITE log lines preserve argv boundaries for values containing spaces and quotes (Codex 4012242585)"
tricky_comment="two words and a 'single quote'"
quote_plan="$tmp/quote-plan.jsonl"
jq -nc --arg comment "$tricky_comment" \
    '{"op":"close","issue":30,"reason":"completed","comment":$comment,"bot_owned":false}' >"$quote_plan"
: >"$GH_STUB_LOG"
quote_log="$tmp/quote.log"
: >"$quote_log"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$quote_plan" \
    --log "$quote_log" --execute)" = 0 ] ||
    fail "execute with a comment containing spaces and a quote should succeed: $(cat "$tmp/out" "$tmp/err")"
write_line="$(grep '^WRITE gh issue close 30' "$quote_log" | tail -1)"
[ -n "$write_line" ] || fail "close must be logged"
reconstructed=()
eval "reconstructed=(${write_line#WRITE })"
last_idx=$((${#reconstructed[@]} - 1))
[ "${reconstructed[$last_idx]}" = "$tricky_comment" ] ||
    fail "the logged WRITE line must reconstruct the exact comment argument:" \
        "got '${reconstructed[$last_idx]:-}' from '$write_line'"

echo "==> apply-plan: dry-run PLAN lines also preserve argv boundaries for values containing spaces and quotes (Codex 4012885429)"
: >"$GH_STUB_LOG"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$quote_plan" --log "$tmp/quote-dry.log")" = 0 ] ||
    fail "dry-run with a tricky comment should succeed: $(cat "$tmp/out" "$tmp/err")"
plan_line="$(grep '^PLAN gh issue close 30' "$tmp/out" | tail -1)"
[ -n "$plan_line" ] || fail "close must be PLANned"
plan_reconstructed=()
eval "plan_reconstructed=(${plan_line#PLAN })"
plan_last_idx=$((${#plan_reconstructed[@]} - 1))
[ "${plan_reconstructed[$plan_last_idx]}" = "$tricky_comment" ] ||
    fail "the PLAN line must reconstruct the exact comment argument:" \
        "got '${plan_reconstructed[$plan_last_idx]:-}' from '$plan_line'"

echo "==> apply-plan: pass 1 validates every row before pass 2 writes any (finding 5)"
partial_plan="$tmp/partial-plan.jsonl"
cat >"$partial_plan" <<'JSONL'
{"op":"close","issue":30,"reason":"completed","bot_owned":false}
{"op":"milestone-assign","issue":30,"milestone_title":"v1","bot_owned":false}
{"op":"bogus-op","issue":30}
JSONL
: >"$GH_STUB_LOG"
partial_log="$tmp/partial.log"
: >"$partial_log"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$partial_plan" \
    --log "$partial_log" --execute)" = 4 ] ||
    fail "a plan with an unknown op must exit 4"
grep -qE "^issue (close|edit)" "$GH_STUB_LOG" &&
    fail "an invalid row later in the plan must prevent EVERY write, including earlier valid rows"
grep -q "^WRITE " "$partial_log" && fail "no WRITE lines should be logged when pass 1 refuses"

echo "==> apply-plan: a rerun appends to the log instead of truncating it (finding 5)"
rerun_log="$tmp/rerun-apply.log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$plan" \
    --log "$rerun_log" --execute)" = 0 ] ||
    fail "first execute run should succeed: $(cat "$tmp/out" "$tmp/err")"
first_lines="$(wc -l <"$rerun_log")"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$plan" \
    --log "$rerun_log" --execute)" = 0 ] ||
    fail "second execute run should succeed: $(cat "$tmp/out" "$tmp/err")"
second_lines="$(wc -l <"$rerun_log")"
[ "$second_lines" -gt "$first_lines" ] || fail "a rerun must APPEND to the log, not truncate it"
[ "$(grep -c '^# run ' "$rerun_log")" = 2 ] || fail "each execute run must add its own header line"
[ "$(grep -c '^WRITE gh issue close 30' "$rerun_log")" = 2 ] ||
    fail "earlier WRITE lines must be preserved across a rerun"

echo "==> apply-plan: --outcomes records one DONE entry per applied write (finding 8)"
outcomes_file="$tmp/outcomes.jsonl"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$plan" \
    --log "$tmp/outcomes-apply.log" --outcomes "$outcomes_file" --execute)" = 0 ] ||
    fail "gated execute with --outcomes should succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(jq -s '[.[] | select(.issue == 30 and .op == "close" and .status == "DONE")] | length' "$outcomes_file")" -ge 1 ] ||
    fail "close outcome must be recorded"
[ "$(jq -s '[.[] | select(.issue == 30 and .op == "retitle" and .status == "DONE")] | length' "$outcomes_file")" -ge 1 ] ||
    fail "retitle outcome must be recorded"
[ "$(jq -s '[.[] | select(.issue == 30 and .op == "milestone-assign" and .status == "DONE")] | length' "$outcomes_file")" -ge 1 ] ||
    fail "milestone-assign outcome must be recorded"
[ "$(jq -s '[.[] | select(.issue == 30 and .op == "sub-issue-link" and .status == "DONE")] | length' "$outcomes_file")" -ge 1 ] ||
    fail "sub-issue-link outcome must be recorded against the child issue"

echo "==> apply-plan: dry-run never writes to --outcomes"
dry_outcomes="$tmp/dry-outcomes.jsonl"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$plan" --log "$tmp/dry-apply.log" \
    --outcomes "$dry_outcomes")" = 0 ] || fail "dry-run with --outcomes should succeed"
[ ! -s "$dry_outcomes" ] || fail "dry-run must never write to --outcomes"

echo "==> apply-plan: sub-issue-link ids are resolved in pass 1; an inaccessible child aborts before ANY write (Codex 4011648563)"
sub_issue_plan="$tmp/sub-issue-plan.jsonl"
cat >"$sub_issue_plan" <<'JSONL'
{"op":"close","issue":30,"reason":"completed","bot_owned":false}
{"op":"sub-issue-link","parent":1,"child":70}
JSONL
: >"$GH_STUB_LOG"
sub_issue_log="$tmp/sub-issue.log"
: >"$sub_issue_log"
[ "$(run env GROOM_EXECUTE=1 GH_STUB_UNRESOLVABLE_ISSUE=70 "$apply" apply-plan \
    --repo "$repo" --plan-file "$sub_issue_plan" --log "$sub_issue_log" --execute)" = 4 ] ||
    fail "an inaccessible sub-issue-link child must exit 4 in pass 1: $(cat "$tmp/out" "$tmp/err")"
grep -qE "^issue close 30" "$GH_STUB_LOG" &&
    fail "an unresolvable child in a later row must prevent EVERY write, including an earlier valid close"
grep -q "^WRITE " "$sub_issue_log" && fail "no WRITE lines should be logged when pass 1 refuses"
grep -q "#70" "$tmp/err" || fail "the refusal must name the unresolvable child issue"

echo "==> apply-plan: sub-issue-link with an inaccessible PARENT also aborts before any write"
sub_issue_parent_plan="$tmp/sub-issue-parent-plan.jsonl"
printf '%s\n' '{"op":"sub-issue-link","parent":99,"child":30}' >"$sub_issue_parent_plan"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GH_STUB_UNRESOLVABLE_ISSUE=99 "$apply" apply-plan \
    --repo "$repo" --plan-file "$sub_issue_parent_plan" --log "$tmp/sub-issue-parent.log" \
    --execute)" = 4 ] ||
    fail "an inaccessible sub-issue-link parent must exit 4 in pass 1: $(cat "$tmp/out" "$tmp/err")"
grep -q "#99" "$tmp/err" || fail "the refusal must name the unresolvable parent issue"

echo "==> apply-plan: sub-issue-link refuses (exit 2) when the RESOLVED parent and child ids are equal, e.g. '1' vs '01' (Codex 4012885462)"
self_ref_plan="$tmp/self-ref-sub-issue-plan.jsonl"
printf '%s\n' '{"op":"sub-issue-link","parent":1,"child":"01"}' >"$self_ref_plan"
: >"$GH_STUB_LOG"
self_ref_log="$tmp/self-ref-sub-issue.log"
: >"$self_ref_log"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$self_ref_plan" \
    --log "$self_ref_log" --execute)" = 2 ] ||
    fail "a self-referential sub-issue-link (parent/child resolving to the same id) must exit 2: $(cat "$tmp/out" "$tmp/err")"
grep -q "^WRITE " "$self_ref_log" && fail "no WRITE lines should be logged when pass 1 refuses"

echo "==> apply-plan: sub-issue-link ids are not resolved in dry-run mode"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$sub_issue_plan" \
    --log "$tmp/sub-issue-dry.log")" = 0 ] ||
    fail "dry-run must not resolve sub-issue-link ids: $(cat "$tmp/out" "$tmp/err")"
grep -q "^PLAN " "$tmp/out" || fail "dry-run must still print the PLAN line"

echo "==> apply-plan: a 'completed' close is refused in execute mode when the live body still has an unticked task item (Codex 4011648601)"
cat >"$stub_dir/issue-60.json" <<'JSON'
{"title":"(ci): task with open work","labels":[],"author":{"login":"someone","type":"User","is_bot":false},"body":"## Acceptance criteria\n\n- [ ] [CI] still open\n"}
JSON
unticked_plan="$tmp/unticked-plan.jsonl"
printf '%s\n' '{"op":"close","issue":60,"reason":"completed","bot_owned":false}' >"$unticked_plan"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$unticked_plan" \
    --log "$tmp/unticked.log" --execute)" = 4 ] ||
    fail "a completed close with an unticked body item must exit 4"
grep -qi "unticked" "$tmp/err" || fail "refusal must explain the unticked item"
grep -qE "^issue close 60" "$GH_STUB_LOG" && fail "an unticked completed close must never call gh issue close"

echo "==> apply-plan: a 'completed' close proceeds when the live body has every item ticked"
cat >"$stub_dir/issue-61.json" <<'JSON'
{"title":"(ci): task all done","labels":[],"author":{"login":"someone","type":"User","is_bot":false},"body":"## Acceptance criteria\n\n- [x] [CI] done\n"}
JSON
ticked_plan="$tmp/ticked-plan.jsonl"
printf '%s\n' '{"op":"close","issue":61,"reason":"completed","bot_owned":false}' >"$ticked_plan"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$ticked_plan" \
    --log "$tmp/ticked.log" --execute)" = 0 ] ||
    fail "a completed close with every item ticked should succeed: $(cat "$tmp/out" "$tmp/err")"
grep -qE "^issue close 61" "$GH_STUB_LOG" || fail "a fully-ticked completed close must actually run"

echo "==> apply-plan: a 'completed' close is refused when the unticked item is blockquoted (Codex 4012885453)"
cat >"$stub_dir/issue-63.json" <<'JSON'
{"title":"(ci): task with a carried-over item","labels":[],"author":{"login":"someone","type":"User","is_bot":false},"body":"## Acceptance criteria\n\n> - [ ] carried over from another issue\n"}
JSON
blockquoted_unticked_plan="$tmp/blockquoted-unticked-plan.jsonl"
printf '%s\n' '{"op":"close","issue":63,"reason":"completed","bot_owned":false}' >"$blockquoted_unticked_plan"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$blockquoted_unticked_plan" \
    --log "$tmp/blockquoted-unticked.log" --execute)" = 4 ] ||
    fail "a completed close with a blockquoted unticked item must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -qi "unticked" "$tmp/err" || fail "refusal must explain the unticked item"
grep -qE "^issue close 63" "$GH_STUB_LOG" && fail "a blockquoted unticked completed close must never call gh issue close"

echo "==> apply-plan: the unticked body re-check does not run in dry-run mode"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$unticked_plan" --log "$tmp/unticked-dry.log")" = 0 ] ||
    fail "dry-run must not perform the live-body re-check: $(cat "$tmp/out" "$tmp/err")"
grep -q "^PLAN " "$tmp/out" || fail "dry-run must still print the PLAN line"

echo "==> apply-plan: dry-run prints a NOTE when the plan row's own 'unticked' hint is set"
hint_plan="$tmp/hint-plan.jsonl"
printf '%s\n' '{"op":"close","issue":62,"reason":"completed","bot_owned":false,"unticked":true}' >"$hint_plan"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$hint_plan" --log "$tmp/hint.log")" = 0 ] ||
    fail "dry-run with an unticked hint should still succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "^NOTE #62" "$tmp/out" || fail "dry-run must print a NOTE for the plan row's own unticked hint"

echo "==> apply-plan: retitle refuses (exit 4) when the live title no longer matches previous_title (finding 6)"
stale_plan="$tmp/stale-retitle-plan.jsonl"
printf '%s\n' '{"op":"retitle","issue":30,"title":"(ci): Fix the parser","previous_title":"(ci): a totally different title","bot_owned":false}' >"$stale_plan"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$stale_plan" \
    --log "$tmp/stale.log" --execute)" = 4 ] ||
    fail "a stale previous_title must be refused in execute mode"
grep -q "no longer matches" "$tmp/err" || fail "refusal must explain the live-title mismatch"
grep -qE "^issue edit 30" "$GH_STUB_LOG" && fail "a refused retitle must never call gh issue edit"

echo "==> apply-plan: retitle's live-title check does not run in dry-run mode"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$stale_plan" --log "$tmp/stale-dry.log")" = 0 ] ||
    fail "dry-run must not perform the live-title re-check: $(cat "$tmp/out" "$tmp/err")"
grep -q "^PLAN " "$tmp/out" || fail "dry-run must still print the PLAN line"

echo "==> apply-plan: pass 1 refuses (exit 2) two plan rows naming the same op+issue (finding 4)"
dup_op_plan="$tmp/dup-op-plan.jsonl"
cat >"$dup_op_plan" <<'JSONL'
{"op":"retitle","issue":50,"title":"New A","previous_title":"Original title","bot_owned":false}
{"op":"retitle","issue":50,"title":"New B","previous_title":"Original title","bot_owned":false}
JSONL
: >"$GH_STUB_LOG"
dup_op_log="$tmp/dup-op.log"
: >"$dup_op_log"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$dup_op_plan" --log "$dup_op_log")" = 2 ] ||
    fail "two retitle rows for the same issue must exit 2: $(cat "$tmp/out" "$tmp/err")"
grep -q "#50" "$tmp/err" || fail "duplicate refusal must name the issue number"
[ ! -s "$dup_op_log" ] || fail "a pass-0 duplicate refusal must not write the log file"

echo "==> apply-plan: retitle refuses (exit 4) as a pass-2 conflict when a concurrent edit lands between pass 1 and pass 2 (finding 4)"
cat >"$stub_dir/issue-50.json" <<'JSON'
{"title":"(ci): Original title","body":"Issue 50 body","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
cat >"$stub_dir/issue-50-race.json" <<'JSON'
{"title":"(ci): Changed by someone else","body":"Issue 50 body","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
race_plan="$tmp/race-plan.jsonl"
printf '%s\n' '{"op":"retitle","issue":50,"title":"(ci): New title","previous_title":"(ci): Original title","bot_owned":false}' >"$race_plan"
race_counter="$tmp/race-counter"
rm -f "$race_counter"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GH_STUB_RACE_ISSUE=50 GH_STUB_RACE_COUNTER="$race_counter" \
    "$apply" apply-plan --repo "$repo" --plan-file "$race_plan" \
    --log "$tmp/race.log" --execute)" = 4 ] ||
    fail "a pass-2 title conflict must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -q "conflicts with a" "$tmp/err" || fail "pass-2 refusal must report a conflict, not a plain validation failure"
grep -q "plan row 1" "$tmp/err" || fail "pass-2 refusal must name the plan row number"
grep -qE "^issue edit 50" "$GH_STUB_LOG" && fail "a pass-2-refused retitle must never call gh issue edit"

echo "==> apply-plan: a shortening retitle on an empty body with no flag is refused in pass 1 (exit 4, issue #1059)"
cat >"$stub_dir/issue-70.json" <<'JSON'
{"title":"(ci): Original long title with extra detail","body":"","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
empty_body_retitle_plan="$tmp/empty-body-retitle-plan.jsonl"
cat >"$empty_body_retitle_plan" <<'JSONL'
{"op":"retitle","issue":70,"title":"(ci): Shortened title","previous_title":"(ci): Original long title with extra detail","bot_owned":false}
JSONL
empty_body_retitle_log="$tmp/empty-body-retitle.log"
: >"$empty_body_retitle_log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$empty_body_retitle_plan" \
    --log "$empty_body_retitle_log" --execute)" = 4 ] ||
    fail "shortening retitle on empty body without preserve_original must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -q "#70" "$tmp/err" || fail "refusal must name the issue number"
grep -q "^WRITE " "$empty_body_retitle_log" && fail "pass 1 refusal must not log any WRITE lines"
grep -qE "^issue edit 70" "$GH_STUB_LOG" && fail "pass 1 refusal must never call gh issue edit"

echo "==> apply-plan: shortening retitle with preserve_original: true appends original title to body (issue #1059)"
cat >"$stub_dir/issue-70.json" <<'JSON'
{"title":"(ci): Original long title with extra detail","body":"","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
preserving_plan="$tmp/preserving-plan.jsonl"
cat >"$preserving_plan" <<'JSONL'
{"op":"retitle","issue":70,"title":"(ci): Shortened title","previous_title":"(ci): Original long title with extra detail","preserve_original":true,"bot_owned":false}
JSONL
preserving_log="$tmp/preserving.log"
preserving_outcomes="$tmp/preserving-outcomes.jsonl"
preserving_body_log="$tmp/preserving-body.log"
: >"$preserving_log"
: >"$preserving_outcomes"
: >"$preserving_body_log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GH_STUB_BODY_LOG="$preserving_body_log" "$apply" apply-plan \
    --repo "$repo" --plan-file "$preserving_plan" --log "$preserving_log" \
    --outcomes "$preserving_outcomes" --execute)" = 0 ] ||
    fail "preserving retitle must succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "^WRITE gh issue edit 70 .*--title" "$preserving_log" ||
    fail "title edit must be logged"
grep -q "Shortened" "$preserving_log" ||
    fail "title edit must contain new title"
grep -q "^WRITE gh issue edit 70 .*--body-file - # body-sha256=" "$preserving_log" ||
    fail "body edit must be logged with body-sha256 digest"
[ "$(grep -c '^WRITE ' "$preserving_log")" = 2 ] ||
    fail "preserving retitle must produce exactly two WRITE lines in log"
grep -qF "<!-- groom-original-title -->" "$preserving_body_log" ||
    fail "body edit stdin must carry the marker"
grep -qF "(ci): Original long title with extra detail" "$preserving_body_log" ||
    fail "body edit stdin must carry the verbatim previous title"
grep -q '"op":"retitle"' "$preserving_outcomes" || fail "outcomes must record retitle"
grep -q '"op":"retitle-preserve"' "$preserving_outcomes" || fail "outcomes must record retitle-preserve"

echo "==> apply-plan: shortening retitle on unicode-whitespace body without flag is refused in pass 1 (exit 4, issue #1059)"
cat >"$stub_dir/issue-70.json" <<'JSON'
{"title":"(ci): Original long title with extra detail","body":"  \u00a0 \u2003 \u1680 \u0085 \n\t ","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
: >"$empty_body_retitle_log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$empty_body_retitle_plan" \
    --log "$empty_body_retitle_log" --execute)" = 4 ] ||
    fail "shortening retitle on unicode-whitespace body without preserve_original must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -q "#70" "$tmp/err" || fail "refusal must name the issue number"
grep -q "^WRITE " "$empty_body_retitle_log" && fail "pass 1 refusal must not log any WRITE lines"

echo "==> apply-plan: shortening retitle on zero-width body without flag is refused in pass 1 (exit 4, issue #1059)"
cat >"$stub_dir/issue-70.json" <<'JSON'
{"title":"(ci): Original long title with extra detail","body":"\u200b\ufeff","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
: >"$empty_body_retitle_log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$empty_body_retitle_plan" \
    --log "$empty_body_retitle_log" --execute)" = 4 ] ||
    fail "shortening retitle on zero-width body without preserve_original must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -q "#70" "$tmp/err" || fail "refusal must name the issue number"
grep -q "^WRITE " "$empty_body_retitle_log" && fail "pass 1 refusal must not log any WRITE lines"

echo "==> apply-plan: verbatim restore or prefix-only rewrite with flag sets NOTE, no body write (issue #1059)"
cat >"$stub_dir/issue-70.json" <<'JSON'
{"title":"fix(ci): Same title","body":"Existing body","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
prefix_plan="$tmp/prefix-plan.jsonl"
cat >"$prefix_plan" <<'JSONL'
{"op":"retitle","issue":70,"title":"(ci): Same title","previous_title":"fix(ci): Same title","preserve_original":true,"bot_owned":false}
JSONL
prefix_log="$tmp/prefix.log"
prefix_outcomes="$tmp/prefix-outcomes.jsonl"
: >"$prefix_log"
: >"$prefix_outcomes"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$prefix_plan" \
    --log "$prefix_log" --outcomes "$prefix_outcomes" --execute)" = 0 ] ||
    fail "prefix-only rewrite with preserve_original must succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "^NOTE #70" "$tmp/out" || fail "prefix-only rewrite must print a NOTE on stdout"
[ "$(grep -c '^WRITE ' "$prefix_log")" = 1 ] ||
    fail "prefix-only rewrite must produce exactly one WRITE line (title only)"
grep -q -- '--body-file' "$prefix_log" && fail "prefix-only rewrite must not write body"
grep -q '"op":"retitle-preserve"' "$prefix_outcomes" &&
    fail "prefix-only rewrite must not record retitle-preserve outcome"

echo "==> apply-plan: body already carrying marker gets no second append (issue #1059)"
cat >"$stub_dir/issue-71.json" <<'JSON'
{"title":"(ci): Long title","body":"Existing body\n\n## Original title\n<!-- groom-original-title -->\n(ci): Long title","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
marker_plan="$tmp/marker-plan.jsonl"
cat >"$marker_plan" <<'JSONL'
{"op":"retitle","issue":71,"title":"(ci): Short","previous_title":"(ci): Long title","preserve_original":true,"bot_owned":false}
JSONL
marker_log="$tmp/marker.log"
marker_outcomes="$tmp/marker-outcomes.jsonl"
: >"$marker_log"
: >"$marker_outcomes"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$marker_plan" \
    --log "$marker_log" --outcomes "$marker_outcomes" --execute)" = 0 ] ||
    fail "retitle on issue with existing marker must succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "body already carries <!-- groom-original-title -->" "$tmp/out" ||
    fail "stdout must note existing marker and skipped append"
[ "$(grep -c '^WRITE ' "$marker_log")" = 1 ] ||
    fail "must produce only title WRITE line when marker already present"
grep -q '"op":"retitle-preserve"' "$marker_outcomes" &&
    fail "must not record retitle-preserve outcome when marker already present"

echo "==> apply-plan: dry run of preserving row prints two PLAN lines, writes nothing (issue #1059)"
dry_outcomes="$tmp/dry-preserving-outcomes.jsonl"
rm -f "$dry_outcomes"
dry_log="$tmp/dry-preserving.log"
: >"$dry_log"
: >"$GH_STUB_LOG"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$preserving_plan" \
    --log "$dry_log" --outcomes "$dry_outcomes")" = 0 ] ||
    fail "dry-run of preserving row must succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(grep -c '^PLAN ' "$tmp/out")" = 2 ] ||
    fail "dry-run of preserving row must print exactly two PLAN lines: $(cat "$tmp/out")"
grep -q "^PLAN gh issue edit 70 .*--title" "$tmp/out" ||
    fail "dry-run must print title PLAN line"
grep -q "Shortened" "$tmp/out" ||
    fail "dry-run title PLAN line must contain new title"
grep -q "^PLAN gh issue edit 70 .*--body-file -" "$tmp/out" ||
    fail "dry-run must print body-file PLAN line"
[ ! -s "$dry_log" ] || fail "dry-run must not write log file"
[ ! -e "$dry_outcomes" ] || fail "dry-run must not touch outcomes file"
grep -qE "^issue edit" "$GH_STUB_LOG" && fail "dry-run must not call gh write commands"

echo "==> apply-plan: bot-owned issue with preserve_original is refused (exit 4, issue #1059)"
cat >"$stub_dir/issue-72.json" <<'JSON'
{"title":"(ci): Old title","body":"","labels":[],"author":{"login":"renovate[bot]","type":"Bot","is_bot":true}}
JSON
bot_preserving_plan="$tmp/bot-preserving-plan.jsonl"
cat >"$bot_preserving_plan" <<'JSONL'
{"op":"retitle","issue":72,"title":"(ci): New title","previous_title":"(ci): Old title","preserve_original":true,"bot_owned":false}
JSONL
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$bot_preserving_plan" \
    --log "$tmp/bot-preserving.log" --execute)" = 4 ] ||
    fail "bot-owned issue with preserve_original must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -q "bot-authored" "$tmp/err" || fail "refusal must explain bot ownership"

echo "==> apply-plan: failing body append exits 1 and states title already changed (issue #1059)"
cat >"$stub_dir/issue-73.json" <<'JSON'
{"title":"(ci): Long title to preserve","body":"","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
fail_body_plan="$tmp/fail-body-plan.jsonl"
cat >"$fail_body_plan" <<'JSONL'
{"op":"retitle","issue":73,"title":"(ci): Short","previous_title":"(ci): Long title to preserve","preserve_original":true,"bot_owned":false}
JSONL
fail_body_log="$tmp/fail-body.log"
: >"$fail_body_log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GH_STUB_FAIL_BODY_EDIT=1 "$apply" apply-plan \
    --repo "$repo" --plan-file "$fail_body_plan" --log "$fail_body_log" --execute)" = 1 ] ||
    fail "failing body edit must exit 1: $(cat "$tmp/out" "$tmp/err")"
grep -q "title already changed" "$tmp/err" ||
    fail "failure must state that title already changed: $(cat "$tmp/err")"
grep -q "#73" "$tmp/err" || fail "failure must name issue number: $(cat "$tmp/err")"

echo "==> apply-plan: retrying after title edit succeeds resumes body append without re-editing title (issue #1059)"
cat >"$stub_dir/issue-73.json" <<'JSON'
{"title":"(ci): Short","body":"","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
retry_body_log="$tmp/retry-body.log"
retry_log="$tmp/retry.log"
retry_outcomes="$tmp/retry-outcomes.jsonl"
: >"$retry_body_log"
: >"$retry_log"
: >"$retry_outcomes"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GH_STUB_BODY_LOG="$retry_body_log" "$apply" apply-plan \
    --repo "$repo" --plan-file "$fail_body_plan" --log "$retry_log" \
    --outcomes "$retry_outcomes" --execute)" = 0 ] ||
    fail "retry after title edit succeeded must succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "resuming original title preservation append" "$tmp/out" ||
    fail "retry must announce resuming original title preservation"
grep -q -- "--title" "$retry_log" && fail "retry must not re-run title edit"
grep -q "^WRITE gh issue edit 73 .*--body-file -" "$retry_log" ||
    fail "retry must log body edit"
grep -qF "<!-- groom-original-title -->" "$retry_body_log" ||
    fail "retry body edit must carry marker"
grep -q '"op":"retitle"' "$retry_outcomes" || fail "outcomes must record retitle"
grep -q '"op":"retitle-preserve"' "$retry_outcomes" || fail "outcomes must record retitle-preserve"

echo "==> apply-plan: bracketed prefix with colon is stripped and not classified as losing wording (issue #1059)"
cat >"$stub_dir/issue-74.json" <<'JSON'
{"title":"[P1]: Fix parser bug","body":"Existing body","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
bracket_colon_plan="$tmp/bracket-colon-plan.jsonl"
cat >"$bracket_colon_plan" <<'JSONL'
{"op":"retitle","issue":74,"title":"(ci): Fix parser bug","previous_title":"[P1]: Fix parser bug","preserve_original":true,"bot_owned":false}
JSONL
bracket_colon_log="$tmp/bracket-colon.log"
: >"$bracket_colon_log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$bracket_colon_plan" \
    --log "$bracket_colon_log" --execute)" = 0 ] ||
    fail "bracketed prefix with colon must succeed: $(cat "$tmp/out" "$tmp/err")"
echo "==> apply-plan: scoped outcome with nested prefix strips prefix without losing wording (issue #1059)"
cat >"$stub_dir/issue-78.json" <<'JSON'
{"title":"(ci): [P1]: Fix parser bug","body":"","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
nested_plan="$tmp/nested-plan.jsonl"
cat >"$nested_plan" <<'JSONL'
{"op":"retitle","issue":78,"title":"(ci): Fix parser bug","previous_title":"(ci): [P1]: Fix parser bug","preserve_original":true,"bot_owned":false}
JSONL
nested_log="$tmp/nested.log"
: >"$nested_log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$nested_plan" \
    --log "$nested_log" --execute)" = 0 ] ||
    fail "scoped outcome with nested prefix must succeed without preserve_original: $(cat "$tmp/out" "$tmp/err")"
grep -q "^NOTE #78" "$tmp/out" || fail "scoped outcome rewrite must note preserved wording"

echo "==> apply-plan: stacked legacy prefixes are stripped and not classified as losing wording (issue #1059)"
cat >"$stub_dir/issue-79.json" <<'JSON'
{"title":"(ci): [P1]: bug: Fix parser","body":"","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
stacked_plan="$tmp/stacked-plan.jsonl"
cat >"$stacked_plan" <<'JSONL'
{"op":"retitle","issue":79,"title":"(ci): Fix parser","previous_title":"(ci): [P1]: bug: Fix parser","preserve_original":true,"bot_owned":false}
JSONL
stacked_log="$tmp/stacked.log"
: >"$stacked_log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$stacked_plan" \
    --log "$stacked_log" --execute)" = 0 ] ||
    fail "stacked legacy prefixes must succeed without preserve_original: $(cat "$tmp/out" "$tmp/err")"
grep -q "^NOTE #79" "$tmp/out" || fail "stacked prefix rewrite must note preserved wording"

echo "==> apply-plan: semantic bracket qualifier is not stripped and requires preserve_original on empty body"
cat >"$stub_dir/issue-85.json" <<'JSON'
{"title":"(ci): [Windows] Fix parser","body":"","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
semantic_plan="$tmp/semantic-plan.jsonl"
cat >"$semantic_plan" <<'JSONL'
{"op":"retitle","issue":85,"title":"(ci): Fix parser","previous_title":"(ci): [Windows] Fix parser","bot_owned":false}
JSONL
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$semantic_plan" \
    --log "$tmp/semantic.log" --execute)" = 4 ] ||
    fail "semantic qualifier [Windows] dropped without preserve_original must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -q "retitle loses original title wording on an empty body" "$tmp/err" ||
    fail "error must cite losing original title wording"

echo "==> apply-plan: non-canonical colon prefix without preserve_original is refused on empty body (issue #1059)"
cat >"$stub_dir/issue-75.json" <<'JSON'
{"title":"OAuth: Support refresh tokens","body":"","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
oauth_plan="$tmp/oauth-plan.jsonl"
cat >"$oauth_plan" <<'JSONL'
{"op":"retitle","issue":75,"title":"(auth): Support refresh tokens","previous_title":"OAuth: Support refresh tokens","preserve_original":false,"bot_owned":false}
JSONL
oauth_log="$tmp/oauth.log"
: >"$oauth_log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$oauth_plan" \
    --log "$oauth_log" --execute)" = 4 ] ||
    fail "non-canonical colon prefix without preserve_original must exit 4: $(cat "$tmp/out" "$tmp/err")"

echo "==> apply-plan: multi-row plan resume recognizes completed earlier rows (issue #1059)"
cat >"$stub_dir/issue-76.json" <<'JSON'
{"title":"(ci): Target title 76","body":"Body 76\n\n<!-- groom-original-title -->\n(ci): Old title 76","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
cat >"$stub_dir/issue-77.json" <<'JSON'
{"title":"(ci): Target title 77","body":"","labels":[],"author":{"login":"someone","type":"User","is_bot":false}}
JSON
multi_resume_plan="$tmp/multi-resume-plan.jsonl"
cat >"$multi_resume_plan" <<'JSONL'
{"op":"retitle","issue":76,"title":"(ci): Target title 76","previous_title":"(ci): Old title 76","preserve_original":true,"bot_owned":false}
{"op":"retitle","issue":77,"title":"(ci): Target title 77","previous_title":"(ci): Old title 77 with long wording","preserve_original":true,"bot_owned":false}
JSONL
multi_resume_log="$tmp/multi-resume.log"
multi_resume_body_log="$tmp/multi-resume-body.log"
multi_resume_outcomes="$tmp/multi-resume-outcomes.jsonl"
: >"$multi_resume_log"
: >"$multi_resume_body_log"
: >"$multi_resume_outcomes"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GH_STUB_BODY_LOG="$multi_resume_body_log" "$apply" apply-plan \
    --repo "$repo" --plan-file "$multi_resume_plan" --log "$multi_resume_log" \
    --outcomes "$multi_resume_outcomes" --execute)" = 0 ] ||
    fail "multi-row resume must succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "#76 title already updated to '(ci): Target title 76'; row already applied" "$tmp/out" ||
    fail "multi-row resume must recognize #76 as already applied: $(cat "$tmp/out")"
grep -q "#77 title already updated to '(ci): Target title 77'; resuming original title preservation append" "$tmp/out" ||
    fail "multi-row resume must resume #77 body append: $(cat "$tmp/out")"

echo "==> docs: groom-apply.sh and SKILL.md document preserve_original contract (issue #1059)"
skill_md="ai/skills/universal/groom/SKILL.md"
grep -qF "preserve_original: true" "$apply" || fail "groom-apply.sh header must document preserve_original: true"
grep -qF "<!-- groom-original-title -->" "$apply" || fail "groom-apply.sh header must document the marker"
grep -q "empty-body" "$apply" || fail "groom-apply.sh header must document empty body refusal"
grep -q "exit 4" "$apply" || fail "groom-apply.sh header must document exit 4"
grep -qF "preserve_original: true" "$skill_md" || fail "SKILL.md Step 5 must document preserve_original: true"
grep -q "empty" "$skill_md" || fail "SKILL.md Step 5 must mention empty body refusal"
grep -q "Original title" "$skill_md" || fail "SKILL.md Step 5 must mention Original title section"

echo "==> apply-plan: pass 1 refuses (exit 4) a label op triage-apply.sh's own dry run would reject, before any write (finding 3)"
label_never_plan="$tmp/label-never-list-plan.jsonl"
cat >"$label_never_plan" <<'JSONL'
{"op":"close","issue":30,"reason":"completed","bot_owned":false}
{"op":"label","issue":30,"add":["rigor:high"],"bot_owned":false}
JSONL
: >"$GH_STUB_LOG"
label_never_log="$tmp/label-never.log"
: >"$label_never_log"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$label_never_plan" \
    --log "$label_never_log" --execute)" = 4 ] ||
    fail "a never-list label op must exit 4 in pass 1: $(cat "$tmp/out" "$tmp/err")"
grep -qE "^issue close" "$GH_STUB_LOG" &&
    fail "a pass-1-refused label op must prevent the earlier valid close from writing too"
grep -q "^WRITE " "$label_never_log" && fail "no WRITE lines should be logged when pass 1 refuses"

echo "==> apply-plan: human removal inherits triage's human-majority refusal before any write"
# The template now provisions guarded human removal. Make this fixture
# explicitly human work, rather than relying on human being outside the registry.
cp "$stub_dir/issue-30.json" "$tmp/human-remove-issue-before.json"
jq '.body = "## Acceptance criteria\n\n- [ ] [HUMAN] Complete the manual work"
    | .labels = [{name:"human"}]' "$tmp/human-remove-issue-before.json" \
    >"$stub_dir/issue-30.json"
human_remove_plan="$tmp/label-human-remove-plan.jsonl"
cat >"$human_remove_plan" <<'JSONL'
{"op":"close","issue":30,"reason":"completed","bot_owned":false}
{"op":"label","issue":30,"remove":["human"],"bot_owned":false}
JSONL
: >"$GH_STUB_LOG"
human_remove_log="$tmp/label-human-remove.log"
: >"$human_remove_log"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" \
    --plan-file "$human_remove_plan" --log "$human_remove_log" --execute)" = 4 ] ||
    fail "groom must inherit human removal refusal: $(cat "$tmp/out" "$tmp/err")"
grep -qE '^issue (close|edit)' "$GH_STUB_LOG" &&
    fail "human removal refusal must prevent every write in the plan"
grep -q '^WRITE ' "$human_remove_log" && fail "refused removal must not log writes"
cp "$tmp/human-remove-issue-before.json" "$stub_dir/issue-30.json"

echo "==> apply-plan: a label row's dry-run plan shows triage-apply.sh's derived writes (harmon-devkit#1250)"
cp "$stub_dir/labels.json" "$tmp/labels-before-axes.json"
cat >"$stub_dir/labels.json" <<'JSON'
[{"name":"needs-triage","description":""},
 {"name":"risk:high","description":""},
 {"name":"complexity:m","description":""}]
JSON
axis_plan="$tmp/label-axis-plan.jsonl"
cat >"$axis_plan" <<'JSONL'
{"op":"label","issue":31,"add":["risk:high","complexity:m"],"bot_owned":false}
JSONL
: >"$GH_STUB_LOG"
axis_log="$tmp/label-axis.log"
: >"$axis_log"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$axis_plan" \
    --log "$axis_log")" = 0 ] ||
    fail "a classification-axis label row must dry-run: $(cat "$tmp/out" "$tmp/err")"
grep -q "^PLAN .*triage-apply.sh label .*--add risk:high --add complexity:m" "$tmp/out" ||
    fail "the PLAN line must still name the row: $(cat "$tmp/out")"
grep -q "^  DRY-RUN would add 'risk:high' to $repo#31" "$tmp/out" ||
    fail "the plan must show the axis write triage-apply.sh would make: $(cat "$tmp/out")"
grep -q "^  tier: not written" "$tmp/out" ||
    fail "the plan must show the derived Tier outcome: $(cat "$tmp/out")"
grep -q "^issue edit" "$GH_STUB_LOG" && fail "a dry-run plan must not edit"
cp "$tmp/labels-before-axes.json" "$stub_dir/labels.json"

echo "==> apply-plan: a triage-apply.sh environment error is exit 2, not a refusal (harmon-devkit#1250)"
env_plan="$tmp/label-env-plan.jsonl"
cat >"$env_plan" <<'JSONL'
{"op":"label","issue":31,"add":["risk:high"],"bot_owned":false}
JSONL
env_log="$tmp/label-env.log"
: >"$env_log"
: >"$GH_STUB_LOG"
# An organization whose issue-field catalogue cannot be read (this stub
# serves no GraphQL): triage-apply.sh exits 2 in pass 1.
[ "$(run env GH_STUB_OWNER_TYPE=Organization "$apply" apply-plan \
    --repo "$repo" --plan-file "$env_plan" --log "$env_log")" = 2 ] ||
    fail "an environment error in pass 1 must exit 2: $(cat "$tmp/out" "$tmp/err")"
grep -q "environment error: triage-apply.sh could not complete its dry run for #31" \
    "$tmp/err" || fail "the error must say environment error: $(cat "$tmp/err")"
grep -q "refused" "$tmp/err" && fail "an environment error is not a refusal: $(cat "$tmp/err")"
grep -q "^issue edit" "$GH_STUB_LOG" && fail "nothing may be written"

echo "==> apply-plan: an unwritable --outcomes sink is refused in pass 1, before any write (finding 8)"
: >"$GH_STUB_LOG"
outcomes_refuse_log="$tmp/outcomes-refuse.log"
: >"$outcomes_refuse_log"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$plan" \
    --log "$outcomes_refuse_log" --outcomes "$tmp/does-not-exist/outcomes.jsonl" --execute)" = 2 ] ||
    fail "an unwritable --outcomes path must exit 2: $(cat "$tmp/out" "$tmp/err")"
grep -qE "^issue (close|edit)" "$GH_STUB_LOG" && fail "a refused --outcomes sink must prevent every write"

echo "==> apply-plan: a bot-owned issue is refused for close/retitle/label"
bot_plan="$tmp/bot-plan.jsonl"
printf '%s\n' '{"op":"close","issue":31,"reason":"completed","bot_owned":true}' >"$bot_plan"
: >"$GH_STUB_LOG"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$bot_plan" --log "$tmp/apply.log")" = 4 ] ||
    fail "bot-owned close must exit 4"
grep -q "bot-authored" "$tmp/err" || fail "refusal must say why"

echo "==> apply-plan: closes above --max-closes are refused before any write"
many_plan="$tmp/many-plan.jsonl"
: >"$many_plan"
for n in $(seq 1 3); do
    printf '{"op":"close","issue":%d,"reason":"completed","bot_owned":false}\n' "$n" >>"$many_plan"
done
: >"$GH_STUB_LOG"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$many_plan" --log "$tmp/apply.log" \
    --max-closes 2)" = 2 ] || fail "over-cap plan must exit 2"
[ -s "$GH_STUB_LOG" ] && fail "an over-cap plan must not touch gh at all"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$many_plan" --log "$tmp/apply.log" \
    --max-closes 5)" = 0 ] || fail "an explicit higher --max-closes must be honored"

echo "==> apply-plan: a non-numeric --max-closes is refused, never silently ignored"
: >"$GH_STUB_LOG"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$many_plan" --log "$tmp/apply.log" \
    --max-closes abc)" = 2 ] || fail "non-numeric --max-closes must exit 2"
[ -s "$GH_STUB_LOG" ] && fail "a refused --max-closes must not touch gh at all"

echo "==> apply-plan: a malformed plan file is refused with a documented exit code"
: >"$GH_STUB_LOG"
printf 'not valid json at all\n' >"$tmp/malformed-plan.jsonl"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$tmp/malformed-plan.jsonl" \
    --log "$tmp/apply.log")" = 2 ] || fail "a malformed plan file must exit 2 (documented), not a raw jq code"

echo "==> apply-plan: a 'duplicate' close with no canonical-issue comment is refused (Codex 4012242606)"
no_pointer_plan="$tmp/no-pointer-plan.jsonl"
printf '%s\n' '{"op":"close","issue":30,"reason":"duplicate","comment":"see the other one","bot_owned":false}' >"$no_pointer_plan"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$no_pointer_plan" --log "$tmp/apply.log")" = 2 ] ||
    fail "a duplicate close whose comment names no canonical issue must exit 2"
grep -qi "canonical issue" "$tmp/err" || fail "refusal must explain the missing canonical pointer"

echo "==> apply-plan: a 'duplicate' close whose comment names itself is refused"
self_pointer_plan="$tmp/self-pointer-plan.jsonl"
printf '%s\n' '{"op":"close","issue":30,"reason":"duplicate","comment":"same as #30","bot_owned":false}' >"$self_pointer_plan"
[ "$(run "$apply" apply-plan --repo "$repo" --plan-file "$self_pointer_plan" --log "$tmp/apply.log")" = 2 ] ||
    fail "a duplicate close pointing at itself must exit 2"
grep -qi "names itself" "$tmp/err" || fail "refusal must explain the self-referential pointer"

echo "==> apply-plan: a 'duplicate' close with a distinct canonical-issue pointer proceeds"
good_pointer_plan="$tmp/good-pointer-plan.jsonl"
printf '%s\n' '{"op":"close","issue":30,"reason":"duplicate","comment":"same as #12","bot_owned":false}' >"$good_pointer_plan"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$apply" apply-plan --repo "$repo" --plan-file "$good_pointer_plan" \
    --log "$tmp/good-pointer.log" --execute)" = 0 ] ||
    fail "a duplicate close with a distinct canonical pointer should succeed: $(cat "$tmp/out" "$tmp/err")"
grep -qE "^issue close 30" "$GH_STUB_LOG" || fail "a well-formed duplicate close must actually run"

# ── groom-decide.sh ──────────────────────────────────────────────────────────
decision_file="$tmp/decision.md"
printf 'We are closing #40 in favor of #12 because it duplicates the same fix.\n' >"$decision_file"

echo "==> groom-decide: dry-run prints PLAN lines and writes nothing"
: >"$GH_STUB_LOG"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$decision_file" \
    --supersedes 40 --blocked-by 7)" = 0 ] || fail "dry-run decide should succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "^PLAN " "$tmp/out" || fail "dry-run decide must print PLAN lines"
grep -qE "^issue (close|comment|edit) " "$GH_STUB_LOG" &&
    fail "dry-run decide must not call a gh write command"

echo "==> groom-decide: --supersedes equal to --issue is refused before any write (self-reference, Codex 4011648597)"
: >"$GH_STUB_LOG"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$decision_file" \
    --supersedes 12)" = 2 ] || fail "a --supersedes equal to --issue must exit 2"
[ -s "$GH_STUB_LOG" ] && fail "a self-referential --supersedes must never call gh at all"

echo "==> groom-decide: --blocked-by equal to --issue is refused before any write (self-reference)"
: >"$GH_STUB_LOG"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$decision_file" \
    --blocked-by 12)" = 2 ] || fail "a --blocked-by equal to --issue must exit 2"
[ -s "$GH_STUB_LOG" ] && fail "a self-referential --blocked-by must never call gh at all"

echo "==> groom-decide: a duplicate --supersedes value is refused"
: >"$GH_STUB_LOG"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$decision_file" \
    --supersedes 40 --supersedes 40)" = 2 ] || fail "a duplicate --supersedes must exit 2"
[ -s "$GH_STUB_LOG" ] && fail "a duplicate --supersedes must never call gh at all"

echo "==> groom-decide: a duplicate --blocked-by value is refused"
: >"$GH_STUB_LOG"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$decision_file" \
    --blocked-by 7 --blocked-by 7)" = 2 ] || fail "a duplicate --blocked-by must exit 2"
[ -s "$GH_STUB_LOG" ] && fail "a duplicate --blocked-by must never call gh at all"

echo "==> groom-decide: a number in BOTH --supersedes and --blocked-by is refused (Codex 4012242629)"
: >"$GH_STUB_LOG"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$decision_file" \
    --supersedes 40 --blocked-by 40)" = 2 ] ||
    fail "a number in both --supersedes and --blocked-by must exit 2"
[ -s "$GH_STUB_LOG" ] && fail "a supersedes/blocked-by intersection must never call gh at all"

echo "==> groom-decide: an empty decision file is refused before any write (Codex 4012242616)"
empty_decision_file="$tmp/empty-decision.md"
: >"$empty_decision_file"
: >"$GH_STUB_LOG"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$empty_decision_file")" = 2 ] ||
    fail "an empty decision file must exit 2"
[ -s "$GH_STUB_LOG" ] && fail "an empty decision file must never call gh at all"

echo "==> groom-decide: a whitespace-only decision file is refused before any write"
ws_decision_file="$tmp/ws-decision.md"
printf '   \n\t\n' >"$ws_decision_file"
: >"$GH_STUB_LOG"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$ws_decision_file")" = 2 ] ||
    fail "a whitespace-only decision file must exit 2"
[ -s "$GH_STUB_LOG" ] && fail "a whitespace-only decision file must never call gh at all"

echo "==> groom-decide: a bot-owned --supersedes sibling is refused, even in dry-run"
cat >"$stub_dir/issue-41.json" <<'JSON'
{"labels":[],"author":{"login":"renovate[bot]","type":"Bot","is_bot":true}}
JSON
: >"$GH_STUB_LOG"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$decision_file" \
    --supersedes 41)" = 4 ] || fail "bot-owned supersedes must exit 4 (dry-run)"
grep -q "bot-authored" "$tmp/err" || fail "refusal must say why"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$decide" --repo "$repo" --issue 12 \
    --decision-file "$decision_file" --supersedes 41 --log "$tmp/decide-bot.log" --execute)" = 4 ] ||
    fail "bot-owned supersedes must exit 4 (execute)"
grep -qE "^issue close 41 " "$GH_STUB_LOG" && fail "a bot-owned sibling must never be closed"
grep -qE "^issue comment 12 " "$GH_STUB_LOG" &&
    fail "preflight (finding 7) must refuse a bot-owned supersedes BEFORE posting the decision comment"

echo "==> groom-decide: a --blocked-by target's id is resolved before the decision comment posts (finding 7)"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$decide" --repo "$repo" --issue 12 \
    --decision-file "$decision_file" --supersedes 41 --blocked-by 7 \
    --log "$tmp/decide-bot2.log" --execute)" = 4 ] ||
    fail "a bot-owned supersedes must still refuse before any blocked-by/comment work"
grep -qE "^issue comment 12 " "$GH_STUB_LOG" && fail "no comment must post when preflight refuses"
grep -qE "^api repos/$repo/issues/12/dependencies/blocked_by" "$GH_STUB_LOG" &&
    fail "no blocked-by edge must be added when preflight refuses"

echo "==> groom-decide: --execute refuses (exit 4) before any write when the issue-dependencies endpoint is unavailable (Codex 4012885483)"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GH_STUB_FAIL_DEPENDENCIES=1 "$decide" --repo "$repo" --issue 12 \
    --decision-file "$decision_file" --supersedes 40 --blocked-by 7 \
    --log "$tmp/decide-dep-fail.log" --execute)" = 4 ] ||
    fail "an unavailable issue-dependencies endpoint must exit 4: $(cat "$tmp/out" "$tmp/err")"
grep -qi "dependencies" "$tmp/err" || fail "the refusal must mention the dependencies endpoint"
grep -qE "^issue comment 12 " "$GH_STUB_LOG" &&
    fail "no comment must post when the dependency-endpoint probe refuses"
grep -qE "^issue close 40 " "$GH_STUB_LOG" &&
    fail "no supersedes close must run when the dependency-endpoint probe refuses"
grep -q "^WRITE " "$tmp/decide-dep-fail.log" && fail "no WRITE lines should be logged when the probe refuses"

echo "==> groom-decide: without --blocked-by, the dependency-endpoint probe never runs"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GH_STUB_FAIL_DEPENDENCIES=1 "$decide" --repo "$repo" --issue 12 \
    --decision-file "$decision_file" --supersedes 40 \
    --log "$tmp/decide-no-blocked-by.log" --execute)" = 0 ] ||
    fail "a decision with no --blocked-by must succeed even when the dependencies endpoint is down: $(cat "$tmp/out" "$tmp/err")"

echo "==> groom-decide: dry-run prints the dependency-endpoint probe as a PLAN line, never calling gh"
: >"$GH_STUB_LOG"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$decision_file" \
    --blocked-by 7)" = 0 ] || fail "dry-run with --blocked-by should succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "^PLAN gh api repos/$repo/issues/12/dependencies/blocked_by" "$tmp/out" ||
    fail "dry-run must print the dependency-endpoint probe as a PLAN line"
grep -qE "^api repos/$repo/issues/12/dependencies/blocked_by" "$GH_STUB_LOG" &&
    fail "dry-run must never actually call the dependency-endpoint probe"

echo "==> groom-decide: --execute without the env gate is refused"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$decision_file" --execute)" = 2 ] ||
    fail "--execute without GROOM_EXECUTE=1 must exit 2"

echo "==> groom-decide: --execute without --log is refused, writes nothing (Codex 4011648572)"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$decide" --repo "$repo" --issue 12 \
    --decision-file "$decision_file" --supersedes 40 --execute)" = 2 ] ||
    fail "--execute without --log must exit 2"
grep -qE "^issue (close|comment) " "$GH_STUB_LOG" && fail "refused execute must not call a gh write command"

echo "==> groom-decide: --execute posts the comment, closes the sibling, adds the edge, and logs every write"
decide_log="$tmp/decide.log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GROOM_NOW_DATE=2026-01-02 "$decide" --repo "$repo" --issue 12 \
    --decision-file "$decision_file" --supersedes 40 --blocked-by 7 \
    --log "$decide_log" --execute)" = 0 ] ||
    fail "gated decide should succeed: $(cat "$tmp/out" "$tmp/err")"
grep -q "^issue comment 12 " "$GH_STUB_LOG" || fail "decide must post the decision comment"
grep -q "^issue close 40 .*not planned" "$GH_STUB_LOG" || fail "decide must close the superseded sibling"
grep -q "^api repos/$repo/issues/12/dependencies/blocked_by" "$GH_STUB_LOG" ||
    fail "decide must add the blocked-by edge"
grep -q "^# run " "$decide_log" || fail "an execute run must write a header line to --log"
grep -q "^WRITE gh issue comment 12" "$decide_log" || fail "the decision comment must be logged before it runs"
grep -q "^WRITE gh issue close 40" "$decide_log" || fail "the superseded-sibling close must be logged"
grep -q "^WRITE gh api repos/$repo/issues/12/dependencies/blocked_by" "$decide_log" ||
    fail "the blocked-by edge must be logged"

echo "==> groom-decide: the decision comment's WRITE line logs the ACTUAL argv and its body-sha256, not the old placeholder (Codex 4012885422)"
comment_write_line="$(grep '^WRITE gh issue comment 12' "$decide_log" | tail -1)"
[ -n "$comment_write_line" ] || fail "the decision comment WRITE line must exist"
case "$comment_write_line" in
*'<decision-comment>'*)
    fail "the WRITE line must never log the old placeholder body-file path: $comment_write_line"
    ;;
esac
grep -q -- '--body-file' <<<"$comment_write_line" ||
    fail "the WRITE line must still name the --body-file flag"
sha_suffix="${comment_write_line##*# body-sha256=}"
[ "$sha_suffix" != "$comment_write_line" ] ||
    fail "the WRITE line must append a '# body-sha256=<hex>' suffix: $comment_write_line"
expected_sha="$({
    printf 'Decision (maintainer, %s)\n\n' "2026-01-02"
    cat "$decision_file"
} | test_sha256)"
[ "$sha_suffix" = "$expected_sha" ] ||
    fail "the logged body-sha256 must match the posted comment body: got '$sha_suffix', expected '$expected_sha'"

echo "==> groom-decide: a rerun appends to the log instead of truncating it"
rerun_decide_log="$tmp/rerun-decide.log"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GROOM_NOW_DATE=2026-01-02 "$decide" --repo "$repo" --issue 12 \
    --decision-file "$decision_file" --supersedes 40 --blocked-by 7 \
    --log "$rerun_decide_log" --execute)" = 0 ] ||
    fail "first execute run should succeed: $(cat "$tmp/out" "$tmp/err")"
first_decide_lines="$(wc -l <"$rerun_decide_log")"
[ "$(run env GROOM_EXECUTE=1 GROOM_NOW_DATE=2026-01-02 "$decide" --repo "$repo" --issue 12 \
    --decision-file "$decision_file" --supersedes 40 --blocked-by 7 \
    --log "$rerun_decide_log" --execute)" = 0 ] ||
    fail "second execute run should succeed: $(cat "$tmp/out" "$tmp/err")"
second_decide_lines="$(wc -l <"$rerun_decide_log")"
[ "$second_decide_lines" -gt "$first_decide_lines" ] || fail "a rerun must APPEND to the log, not truncate it"
[ "$(grep -c '^# run ' "$rerun_decide_log")" = 2 ] || fail "each execute run must add its own header line"

echo "==> groom-decide: --outcomes records DECIDED for the issue, DONE for each closed sibling, and DECIDED (not DONE) for each blocked-by edge (finding 8, Codex 4011648572, Codex 4012242590)"
decide_outcomes="$tmp/decide-outcomes.jsonl"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 GROOM_NOW_DATE=2026-01-02 "$decide" --repo "$repo" --issue 12 \
    --decision-file "$decision_file" --supersedes 40 --blocked-by 7 \
    --outcomes "$decide_outcomes" --log "$tmp/decide-outcomes.log" --execute)" = 0 ] ||
    fail "gated decide with --outcomes should succeed: $(cat "$tmp/out" "$tmp/err")"
[ "$(jq -s '[.[] | select(.issue == 12 and .op == "decision" and .status == "DECIDED 2026-01-02")] | length' \
    "$decide_outcomes")" -ge 1 ] || fail "decision outcome must be recorded"
[ "$(jq -s '[.[] | select(.issue == 40 and .op == "close" and .status == "DONE")] | length' \
    "$decide_outcomes")" -ge 1 ] || fail "superseded-sibling close outcome must be recorded"
# Recorded as DECIDED, not DONE (Codex review on PR #1032, comment
# 4012242590): groom-report.sh's outcomes merge keeps only the LAST record
# per issue number, and this edge is recorded against the SAME decided-issue
# number (#12) as the decision outcome above — a trailing DONE record would
# silently overwrite the dated DECIDED status the report shows for #12.
[ "$(jq -s '[.[] | select(.issue == 12 and .op == "blocked-by" and .status == "DECIDED 2026-01-02")] | length' \
    "$decide_outcomes")" -ge 1 ] || fail "blocked-by outcome must be recorded as DECIDED, not DONE"
[ "$(jq -s '[.[] | select(.issue == 12 and .op == "blocked-by" and .status == "DONE")] | length' \
    "$decide_outcomes")" = 0 ] || fail "blocked-by outcome must never be recorded as DONE"

echo "==> groom-decide: an unwritable --outcomes sink is refused before any write (finding 8)"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_EXECUTE=1 "$decide" --repo "$repo" --issue 12 \
    --decision-file "$decision_file" --supersedes 40 \
    --outcomes "$tmp/does-not-exist-2/outcomes.jsonl" --log "$tmp/decide-outcomes-refuse.log" \
    --execute)" = 2 ] ||
    fail "an unwritable --outcomes path must exit 2: $(cat "$tmp/out" "$tmp/err")"
grep -qE "^issue (close|comment) " "$GH_STUB_LOG" && fail "a refused --outcomes sink must prevent every write"

echo "==> groom-decide: dry-run never writes to --outcomes"
dry_decide_outcomes="$tmp/dry-decide-outcomes.jsonl"
[ "$(run "$decide" --repo "$repo" --issue 12 --decision-file "$decision_file" \
    --supersedes 40 --outcomes "$dry_decide_outcomes")" = 0 ] ||
    fail "dry-run decide with --outcomes should succeed"
[ ! -s "$dry_decide_outcomes" ] || fail "dry-run must never write to --outcomes"

# ── wrapper ──────────────────────────────────────────────────────────────────
export GH_STUB_REPO="$repo"
# Keep every run's persistent output directory under $tmp (cleaned up by this
# script's own EXIT trap) instead of the real $HOME (issue #1015 finding 1:
# the wrapper's scratch dir is no longer deleted on exit, so tests must not
# let it default to the real user's state directory).
export GROOM_OUT_DIR="$tmp/groom-out"

# The runner's DIR instruction and Bash grant prefixes must agree: the
# headless worker has no repository settings to grant a relative alias.
assert_audit_dir_grants() {
    local expected_dir="$1" named_dir actual_grants expected_grants
    named_dir="$(sed -n 's/^Skill directory (use exactly this path as DIR for groom commands; triage and any other skill keep their own DIR): //p' "$GH_STUB_LOG")"
    [ "$named_dir" = "$expected_dir" ] ||
        fail "audit prompt must name DIR as '$expected_dir', got '$named_dir'"
    grep -qxF "GRANT:Read(//${expected_dir#/}/**)" "$GH_STUB_LOG" ||
        fail "audit mode must grant Read on the exact skill directory '$expected_dir'"
    actual_grants="$(sed -n 's/^GRANT:\(Bash(.*\/assets\/groom-.*)\)$/\1/p' "$GH_STUB_LOG" | sort)"
    expected_grants="$({
        printf 'Bash(%s/assets/%s:*)\nBash("%s/assets/%s":*)\n' \
            "$named_dir" groom-scan.sh "$named_dir" groom-scan.sh \
            "$named_dir" groom-verdicts.sh "$named_dir" groom-verdicts.sh \
            "$named_dir" groom-report.sh "$named_dir" groom-report.sh
        # Only the read-only p3-propose subcommand of groom-apply.sh.
        printf 'Bash(%s/assets/groom-apply.sh p3-propose:*)\nBash("%s/assets/groom-apply.sh" p3-propose:*)\n' \
            "$named_dir" "$named_dir"
    } | sort)"
    [ "$actual_grants" = "$expected_grants" ] ||
        fail "every groom Bash grant must emit both plain and quoted forms using the prompt's exact DIR: $actual_grants"
}

echo "==> wrapper: audit mode forces GROOM_EXECUTE=0"
: >"$GH_STUB_LOG"
[ "$(run "$wrapper")" = 0 ] || fail "wrapper audit run failed: $(cat "$tmp/out" "$tmp/err")"
assert_audit_dir_grants "$(cd "$(dirname "$wrapper")/.." && pwd -P)"
expected_triage_dir="$(cd "ai/skills/universal/triage" && pwd -P)"
grep -qxF "Triage skill: $expected_triage_dir/SKILL.md" "$GH_STUB_LOG" ||
    fail "audit prompt must name the resolved triage SKILL.md"
grep -qxF "Triage skill directory (use exactly this path as DIR for triage commands): $expected_triage_dir" "$GH_STUB_LOG" ||
    fail "audit prompt must name the exact DIR for triage commands"
grep -qxF "GRANT:Read(//${expected_triage_dir#/}/**)" "$GH_STUB_LOG" ||
    fail "audit mode must grant Read on the resolved triage directory"
grep -qxF "GRANT:Bash($expected_triage_dir/assets/triage-scan.sh:*)" "$GH_STUB_LOG" ||
    fail "audit mode must grant unquoted triage-scan.sh under the exact path its prompt names"
grep -qxF "GRANT:Bash(\"$expected_triage_dir/assets/triage-scan.sh\":*)" "$GH_STUB_LOG" ||
    fail "audit mode must grant double-quoted triage-scan.sh under the exact path its prompt names"
grep -q "GROOM_EXECUTE=0" "$GH_STUB_LOG" || fail "env gate not forced to 0"
grep -q "GROOM_REPO=$repo" "$GH_STUB_LOG" || fail "run must be repo-bound"
grep -q "TRIAGE_REPO=$repo" "$GH_STUB_LOG" ||
    fail "sibling triage scanner must inherit the audit repository binding"
grep -q "AUDIT" "$GH_STUB_LOG" || fail "prompt must state AUDIT"
grep -q -- "--model sonnet" "$GH_STUB_LOG" || fail "default model must be sonnet"
grep -qF 'Step 2 fan-out: dispatch every cluster subagent with model: "opus"' "$GH_STUB_LOG" ||
    fail "default fan-out model must be opus (issue #1044) — fan-out verification defaults to frontier, independent of the standard-tier coordinator"
grep -q '^GROOM_SCRATCH=/' "$GH_STUB_LOG" || fail "run must bind a scratch dir"
grep -q "GROOM_SCRATCH=$GROOM_OUT_DIR/" "$GH_STUB_LOG" ||
    fail "the scratch dir must be created under GROOM_OUT_DIR"
scratch_val="$(grep -m1 '^GROOM_SCRATCH=' "$GH_STUB_LOG" | cut -d= -f2-)"
grep -qxF "TRIAGE_SCRATCH=$scratch_val" "$GH_STUB_LOG" ||
    fail "sibling triage scanner must inherit the audit run directory binding"
# The wrapper grants the sibling scanner's Bash path, so prove its inherited
# bindings still make both repository and output escapes fail before any
# GitHub read.  These use the exact resolved sibling path written into the
# prompt/grant above; a different fallback copy would not cover the grant.
triage_rc=0
if PATH="$tmp/bin:$PATH" TRIAGE_REPO="$repo" TRIAGE_SCRATCH="$scratch_val" \
    "$expected_triage_dir/assets/triage-scan.sh" delivery --repo other/repo \
    --issue 7 --out "$scratch_val/other-repo.json" >"$tmp/triage.out" 2>"$tmp/triage.err"; then
    :
else
    triage_rc=$?
fi
[ "$triage_rc" -eq 4 ] ||
    fail "sibling triage scanner accepted a mismatched repository: $(cat "$tmp/triage.out" "$tmp/triage.err")"
triage_rc=0
if PATH="$tmp/bin:$PATH" TRIAGE_REPO="$repo" TRIAGE_SCRATCH="$scratch_val" \
    "$expected_triage_dir/assets/triage-scan.sh" delivery --repo "$repo" \
    --issue 7 --out "$tmp/outside-triage.json" >"$tmp/triage.out" 2>"$tmp/triage.err"; then
    :
else
    triage_rc=$?
fi
[ "$triage_rc" -eq 4 ] ||
    fail "sibling triage scanner accepted an output outside the audit run: $(cat "$tmp/triage.out" "$tmp/triage.err")"
expected_grant="Edit(//${scratch_val#/}/**)"
# Anchored to the full discrete GRANT line emitted from --settings
# permissions.allow, so a MultiEdit(...)/NotebookEdit(...) grant cannot
# satisfy this on its own; no separate denylist needed (challenge round 2
# finding, updated for issue #1507's JSON array grants).
grep -qxF "GRANT:$expected_grant" "$GH_STUB_LOG" ||
    fail "worker Edit grant must be exactly run-dir-scoped"
grep -q -- "Write(//" "$GH_STUB_LOG" &&
    fail "worker must not be granted a Write(path) rule (Claude Code does not honor it)"
grep -q -- "--tools Read,Write,Bash,Agent,Task,Glob,Grep" "$GH_STUB_LOG" ||
    fail "worker must run with the audit-mode built-in tool set (Write included, per the comment above the grant)"
for grant in "groom-scan.sh" "groom-verdicts.sh" "groom-report.sh"; do
    grep -q "^GRANT:Bash(.*/assets/$grant:\*)$" "$GH_STUB_LOG" ||
        fail "audit mode's tool grant must be unchanged — missing '$grant'"
done
for tool_grant in Agent Task Glob Grep "Bash(gh issue view:*)" "Bash(gh issue list:*)" "Bash(gh pr view:*)" "Bash(gh pr list:*)"; do
    grep -qxF "GRANT:$tool_grant" "$GH_STUB_LOG" ||
        fail "audit mode's tool grant must be unchanged — missing '$tool_grant'"
done
# groom-apply.sh is granted only for its read-only p3-propose subcommand
# (Step 3); apply-plan, the write path, stays ungranted (finding 7).
grep -q '^GRANT:Bash(.*/assets/groom-apply\.sh p3-propose:\*)$' "$GH_STUB_LOG" ||
    fail "audit mode must grant groom-apply.sh p3-propose"
grep -q '^GRANT:Bash(".*/assets/groom-apply\.sh" p3-propose:\*)$' "$GH_STUB_LOG" ||
    fail "audit mode must grant the quoted groom-apply.sh p3-propose form"
awk '/^GRANT:.*groom-apply\.sh/ && !/groom-apply\.sh"? p3-propose:\*\)$/ { bad = 1 } END { exit bad }' "$GH_STUB_LOG" ||
    fail "audit mode's tool grant must include groom-apply.sh only for p3-propose"
grep -qF "apply-plan" "$GH_STUB_LOG" &&
    fail "audit mode's tool grant must not include groom-apply.sh apply-plan (finding 7 — a fan-out session never applies)"
grep -qF "groom-decide.sh" "$GH_STUB_LOG" &&
    fail "audit mode's tool grant must not include groom-decide.sh (finding 7 — a fan-out session never decides)"

echo "==> wrapper: GROOM_FANOUT_MODEL overrides the fan-out tier independently of GROOM_MODEL (issue #1044)"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_MODEL=opus GROOM_FANOUT_MODEL=haiku "$wrapper")" = 0 ] ||
    fail "wrapper audit run with a fan-out override failed: $(cat "$tmp/out" "$tmp/err")"
grep -q -- "--model opus" "$GH_STUB_LOG" ||
    fail "GROOM_MODEL must still control the coordinating session's own model"
grep -qF 'Step 2 fan-out: dispatch every cluster subagent with model: "haiku"' "$GH_STUB_LOG" ||
    fail "GROOM_FANOUT_MODEL must control the fan-out instruction independently of GROOM_MODEL"

echo "==> SKILL.md: Step 2 documents the interactive-path fan-out tier contract directly (issue #1044) — the wrapper-prompt tests above cover only the headless path, and the interactive /groom path relies entirely on this prose"
skill_md="ai/skills/universal/groom/SKILL.md"
[ -f "$skill_md" ] || fail "$skill_md must exist"
grep -q "frontier.*tier" "$skill_md" || fail "SKILL.md Step 2 must name the frontier tier for fan-out dispatch"
grep -qF "agent-registry.json" "$skill_md" ||
    fail "SKILL.md Step 2 must point at agent-registry.json for cross-harness tier lookup, not hardcode one harness"
grep -qF "opus" "$skill_md" || fail "SKILL.md Step 2 must give the Claude Code example (opus)"
grep -q "rather than leaving it unset" "$skill_md" ||
    fail "SKILL.md Step 2 must explicitly say not to leave the fan-out model unset"
grep -qF "no separate \`frontier\` tier" "$skill_md" ||
    fail "SKILL.md Step 2 must cover families with no separate frontier tier (Codex review on PR #1045, comment about claude-code-deepseek/-glm/-kimi/-minimax)"
grep -qF "claude-code-qwen-local" "$skill_md" ||
    fail "SKILL.md Step 2 must cover a harness rewired to one fixed model regardless of requested tier (Codex review on PR #1045, comment about claude-code-qwen-local)"
grep -qF "model_resolution.details" "$skill_md" ||
    fail "SKILL.md Step 2 must say to read the harness's own model_resolution, not just its family's tier table"
grep -qF "harness-runtime" "$skill_md" ||
    fail "SKILL.md Step 2 must name harness-runtime-owned harnesses (Codex review round 4 on PR #1045 — Antigravity/OpenCode/Pi have no per-dispatch override at all)"
grep -qF "there is no override to make" "$skill_md" ||
    fail "SKILL.md Step 2 must honestly state that harness-runtime-owned harnesses have no per-dispatch override, rather than claiming a worked example (e.g. Antigravity) it cannot verify"
grep -qF "test-registry-drift.sh" "$skill_md" ||
    fail "SKILL.md Step 2 must cite the test enforcing that opus/fable always remap to a provider wrapper's strongest model (Codex review round 5 on PR #1045)"
grep -q "Do not pass a family's raw registry model slug" "$skill_md" ||
    fail "SKILL.md Step 2 must warn against passing a raw registry model slug (e.g. deepseek-flash) as the Agent tool's model argument — it only accepts Claude Code's own aliases (Codex review round 5 on PR #1045)"

echo "==> canary: opus is still agent-registry.json's frontier-tier model for the claude family (Codex review on PR #1045) — this must fail loudly if the registry ever retiers or renames it, since groom/assets/groom.sh's GROOM_FANOUT_MODEL default and SKILL.md Step 2's own example both hardcode the literal 'opus'"
[ -f agent-registry.json ] || fail "agent-registry.json must exist"
registry_claude_frontier="$(jq -r '.families[] | select(.slug == "claude") | .models[] | select(.tier == "frontier") | .slug' agent-registry.json)"
[ "$registry_claude_frontier" = "opus" ] ||
    fail "agent-registry.json's claude/frontier model is '$registry_claude_frontier', not 'opus' — update groom/assets/groom.sh's GROOM_FANOUT_MODEL default and SKILL.md Step 2's example to match"

echo "==> canary: claude-code-qwen-local is still fixed to one model regardless of requested tier (Codex review on PR #1045) — this must fail loudly if the registry ever changes so SKILL.md's own worked example goes stale"
qwen_local_resolution="$(jq -r '.harnesses[] | select(.slug == "claude-code-qwen-local") | .model_resolution.details' agent-registry.json)"
case "$qwen_local_resolution" in
*"serving qwen3-coder:30b"*) : ;;
*) fail "claude-code-qwen-local's model_resolution.details no longer describes a fixed local model ('$qwen_local_resolution') — update SKILL.md Step 2's worked example to match" ;;
esac

echo "==> canary: antigravity, opencode, and pi are still harness-runtime-owned with no per-dispatch override (Codex review round 4 on PR #1045) — this must fail loudly if the registry ever gives one of them a per-dispatch model parameter, so SKILL.md's honesty statement doesn't go stale"
for harness in antigravity opencode pi; do
    owner="$(jq -r --arg h "$harness" '.harnesses[] | select(.slug == $h) | .model_resolution.owner' agent-registry.json)"
    [ "$owner" = "harness-runtime" ] ||
        fail "agent-registry.json's $harness harness now resolves its model via '$owner', not 'harness-runtime' — SKILL.md Step 2 may be able to name a real per-dispatch override for it now instead of the honest fallback"
done

echo "==> wrapper: the run's report survives the wrapper process (finding 1 — no more rm -rf EXIT trap)"
audit_scratch="$(grep -o 'GROOM_SCRATCH=/[^[:space:]]*' "$GH_STUB_LOG" | tail -1 | cut -d= -f2)"
[ -n "$audit_scratch" ] || fail "could not recover the run's scratch dir from the stub log"
[ -f "$audit_scratch/report.html" ] || fail "report.html must still exist after the wrapper returns"
[ -f "$audit_scratch/report.md" ] || fail "report.md must still exist after the wrapper returns"

echo "==> wrapper: the run's output directory is created 0700 (findings 6, 9)"
audit_scratch_mode="$(stat -c '%a' "$audit_scratch" 2>/dev/null || stat -f '%Lp' "$audit_scratch")"
[ "$audit_scratch_mode" = "700" ] || fail "run directory must be mode 700 (got $audit_scratch_mode)"

echo "==> wrapper: a pre-existing GROOM_OUT_DIR root's mode is untouched, only the groom-owned child is secured (Codex 4012242612)"
shared_out_dir="$tmp/shared-out"
mkdir -p "$shared_out_dir"
chmod 1777 "$shared_out_dir"
before_mode="$(stat -c '%a' "$shared_out_dir" 2>/dev/null || stat -f '%Lp' "$shared_out_dir")"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_OUT_DIR="$shared_out_dir" "$wrapper")" = 0 ] ||
    fail "wrapper audit run with a shared GROOM_OUT_DIR failed: $(cat "$tmp/out" "$tmp/err")"
after_mode="$(stat -c '%a' "$shared_out_dir" 2>/dev/null || stat -f '%Lp' "$shared_out_dir")"
[ "$after_mode" = "$before_mode" ] ||
    fail "a pre-existing GROOM_OUT_DIR root must never have its own mode changed (was $before_mode, now $after_mode)"
[ -d "$shared_out_dir/harmon-groom" ] || fail "a groom-owned child directory must be created under the root"
child_mode="$(stat -c '%a' "$shared_out_dir/harmon-groom" 2>/dev/null || stat -f '%Lp' "$shared_out_dir/harmon-groom")"
[ "$child_mode" = "700" ] || fail "the groom-owned child directory must be secured to 700 (got $child_mode)"

echo "==> wrapper: a symlinked pre-existing harmon-groom child is refused, and the symlink target's mode is untouched (Codex 4012885475)"
symlink_out_dir="$tmp/symlink-out"
mkdir -p "$symlink_out_dir"
attack_target="$tmp/attack-target"
mkdir -p "$attack_target"
chmod 755 "$attack_target"
ln -s "$attack_target" "$symlink_out_dir/harmon-groom"
target_before_mode="$(stat -c '%a' "$attack_target" 2>/dev/null || stat -f '%Lp' "$attack_target")"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_OUT_DIR="$symlink_out_dir" "$wrapper")" = 2 ] ||
    fail "a symlinked harmon-groom child must be refused: $(cat "$tmp/out" "$tmp/err")"
grep -qi "symlink" "$tmp/err" || fail "the refusal must say it is a symlink: $(cat "$tmp/err")"
target_after_mode="$(stat -c '%a' "$attack_target" 2>/dev/null || stat -f '%Lp' "$attack_target")"
[ "$target_after_mode" = "$target_before_mode" ] ||
    fail "the symlink target's mode must be untouched (was $target_before_mode, now $target_after_mode)"

echo "==> wrapper: a GROOM_OUT_DIR root that exists but is not a directory is refused"
not_a_dir="$tmp/not-a-dir"
: >"$not_a_dir"
: >"$GH_STUB_LOG"
[ "$(run env GROOM_OUT_DIR="$not_a_dir" "$wrapper")" = 2 ] ||
    fail "a non-directory GROOM_OUT_DIR root must be refused"
grep -qi "not a directory" "$tmp/err" || fail "the refusal must explain why: $(cat "$tmp/err")"

echo "==> wrapper: --execute needs a script name (challenge round 3: no --run/--plan/--decisions orchestration left)"
: >"$GH_STUB_LOG"
[ "$(run "$wrapper" --execute)" = 2 ] || fail "--execute with no script name must exit 2"
for allowed in groom-apply.sh groom-decide.sh groom-report.sh; do
    grep -qF "$allowed" "$tmp/err" ||
        fail "the missing-script refusal must name '$allowed' as allowed: $(cat "$tmp/err")"
done

echo "==> wrapper: --execute refuses any script name outside the allowed set"
[ "$(run "$wrapper" --execute bogus.sh --repo "$repo")" = 2 ] ||
    fail "an unknown script name must exit 2"
grep -qF "bogus.sh" "$tmp/err" || fail "the refusal must name the rejected script: $(cat "$tmp/err")"
for allowed in groom-apply.sh groom-decide.sh groom-report.sh; do
    grep -qF "$allowed" "$tmp/err" ||
        fail "the unknown-script refusal must name '$allowed' as allowed: $(cat "$tmp/err")"
done

echo "==> wrapper: --execute groom-apply.sh / groom-decide.sh still requires an interactive terminal (write gate unchanged)"
for gated in groom-apply.sh groom-decide.sh; do
    [ "$(run "$wrapper" --execute "$gated" --repo "$repo")" = 2 ] ||
        fail "non-interactive --execute $gated must exit 2 even with a valid script name"
    grep -qi "interactive terminal" "$tmp/err" ||
        fail "refusal for $gated must name the interactive-terminal requirement: $(cat "$tmp/err")"
done

echo "==> wrapper: a confirmed --execute execs the named script verbatim, with GROOM_EXECUTE=1 and GROOM_REPO set, and nothing else in between"
# Point skill_dir at a fixture rather than the real ai/skills/universal/
# groom/assets/*.sh: the wrapper no longer validates or interprets anything
# about its target beyond the name, so a fixture that just records its own
# basename/argv/env is enough to prove the exec contract without touching
# the real write-path scripts. Built unconditionally — groom-report.sh's own
# direct-exec path (below) needs no pty; only the confirmed
# apply.sh/decide.sh path does.
fake_root="$tmp/fake-repo"
fake_skill="$fake_root/.claude/skills/groom"
mkdir -p "$fake_skill/assets"
cp "$wrapper" "$fake_skill/assets/groom.sh"
chmod +x "$fake_skill/assets/groom.sh"
: >"$fake_skill/SKILL.md"
git -C "$fake_root" init -q
git -C "$fake_root" remote add origin https://github.com/testowner/testrepo.git

for stub_script in groom-apply.sh groom-decide.sh groom-report.sh; do
    cat >"$fake_skill/assets/$stub_script" <<'STUB'
#!/usr/bin/env bash
{
    printf 'CWD=%s\n' "$PWD"
    printf 'SCRIPT=%s\n' "$(basename "$0")"
    printf 'GROOM_EXECUTE=%s\n' "${GROOM_EXECUTE:-unset}"
    printf 'GROOM_REPO=%s\n' "${GROOM_REPO:-unset}"
    printf 'ARGV:'
    printf ' %s' "$@"
    printf '\n'
} >>"${EXEC_LOG:?}"
STUB
    chmod +x "$fake_skill/assets/$stub_script"
done

echo "==> wrapper: --execute groom-report.sh execs directly — no tty, no confirmation prompt, no GROOM_EXECUTE (challenge round 2 confirming round, finding 4)"
report_exec_log="$tmp/report-exec.log"
: >"$report_exec_log"
report_rc=0
env PATH="$tmp/bin:$PATH" EXEC_LOG="$report_exec_log" "$fake_skill/assets/groom.sh" \
    --execute groom-report.sh --marker report-arg \
    --outcomes /tmp/does-not-need-to-exist.jsonl \
    </dev/null >"$tmp/report-wrap-out" 2>"$tmp/report-wrap-err" || report_rc=$?
[ "$report_rc" = 0 ] ||
    fail "non-interactive --execute groom-report.sh must succeed without a tty: $(cat "$tmp/report-wrap-out" "$tmp/report-wrap-err")"
grep -q "SCRIPT=groom-report.sh" "$report_exec_log" ||
    fail "--execute groom-report.sh must exec the report script: $(cat "$report_exec_log")"
grep -q "GROOM_EXECUTE=unset" "$report_exec_log" ||
    fail "groom-report.sh must never see GROOM_EXECUTE exported by the wrapper: $(cat "$report_exec_log")"
grep -q "GROOM_REPO=unset" "$report_exec_log" ||
    fail "groom-report.sh must never see GROOM_REPO — it runs before repo" \
        "resolution (Codex 4012242636): $(cat "$report_exec_log")"
grep -q "ARGV: --marker report-arg --outcomes /tmp/does-not-need-to-exist.jsonl" "$report_exec_log" ||
    fail "groom-report.sh must receive the operator's arguments verbatim: $(cat "$report_exec_log")"
grep -qi 'type "yes"' "$tmp/report-wrap-out" "$tmp/report-wrap-err" &&
    fail "groom-report.sh must never be gated behind the confirmation prompt"

echo "==> wrapper: copied and directory-symlinked flattened skill resolves siblings without repository scripts"
[ ! -e "$fake_root/scripts" ] || fail "consumer fixture must have no root scripts directory"
ln -s "$fake_skill" "$fake_root/groom-link"
for consumer_wrapper in "$fake_skill/assets/groom.sh" "$fake_root/groom-link/assets/groom.sh"; do
    : >"$report_exec_log"
    consumer_rc=0
    (
        cd "$fake_root"
        env PATH="$tmp/bin:$PATH" EXEC_LOG="$report_exec_log" "$consumer_wrapper" \
            --execute groom-report.sh render --dispositions dispositions.json \
            --outcomes outcomes.jsonl --out-html report.html --out-md report.md
    ) >"$tmp/consumer-out" 2>"$tmp/consumer-err" || consumer_rc=$?
    [ "$consumer_rc" = 0 ] ||
        fail "flattened wrapper must resolve its sibling: $(cat "$tmp/consumer-out" "$tmp/consumer-err")"
    grep -qx "CWD=$fake_root" "$report_exec_log" ||
        fail "wrapper must preserve the consumer's cwd for relative arguments"
    grep -qx "SCRIPT=groom-report.sh" "$report_exec_log" ||
        fail "wrapper must exec the copied skill's own sibling"
    grep -qx "ARGV: render --dispositions dispositions.json --outcomes outcomes.jsonl --out-html report.html --out-md report.md" "$report_exec_log" ||
        fail "consumer Step 6 report arguments must pass through unchanged"
done

echo "==> wrapper: copied and symlinked audits name the exact DIR used by every groom Bash grant"
for consumer_wrapper in "$fake_skill/assets/groom.sh" "$fake_root/groom-link/assets/groom.sh"; do
    : >"$GH_STUB_LOG"
    consumer_audit_rc=0
    (
        cd "$fake_root"
        env PATH="$tmp/bin:$PATH" GROOM_EXECUTE=1 "$consumer_wrapper"
    ) >"$tmp/consumer-audit-out" 2>"$tmp/consumer-audit-err" || consumer_audit_rc=$?
    [ "$consumer_audit_rc" = 0 ] ||
        fail "consumer audit failed: $(cat "$tmp/consumer-audit-out" "$tmp/consumer-audit-err")"
    assert_audit_dir_grants "$fake_skill"
    grep -qF "Skill: $fake_skill/SKILL.md" "$GH_STUB_LOG" ||
        fail "audit prompt must name the physical skill directory"
    grep -qx "GROOM_EXECUTE=0" "$GH_STUB_LOG" ||
        fail "consumer audit must reset an inherited GROOM_EXECUTE=1"
    grep -qF "repo view https://github.com/testowner/testrepo.git" "$GH_STUB_LOG" ||
        fail "consumer audit must resolve the caller's origin"
    # fake_root has no triage skill at all, so no triage grant or prompt line may appear.
    grep -qF "triage-scan.sh" "$GH_STUB_LOG" &&
        fail "audit without a triage skill must not grant triage-scan.sh"
    grep -q "^Triage skill" "$GH_STUB_LOG" &&
        fail "audit without a triage skill must not emit a Triage skill prompt line"
done

echo "==> wrapper: custom flattened destination resolves sibling triage (\$skill_dir/../triage) before relative fallbacks and grants triage-scan.sh under the exact path named in the prompt (issue #1507)"
custom_root="$tmp/custom-dest-repo"
custom_skills="$custom_root/vendored/skills"
mkdir -p "$custom_skills/groom/assets" "$custom_skills/triage/assets" "$custom_root/.claude/skills/triage/assets"
cp "$wrapper" "$custom_skills/groom/assets/groom.sh"
chmod +x "$custom_skills/groom/assets/groom.sh"
: >"$custom_skills/groom/SKILL.md"
: >"$custom_skills/triage/SKILL.md"
: >"$custom_root/.claude/skills/triage/SKILL.md"
ln -s "$custom_skills/groom" "$custom_root/groom-entry"
git -C "$custom_root" init -q
git -C "$custom_root" remote add origin https://github.com/testowner/testrepo.git

expected_custom_groom="$(cd "$custom_skills/groom" && pwd -P)"
expected_custom_triage="$(cd "$custom_skills/triage" && pwd -P)"
for custom_wrapper in "$custom_skills/groom/assets/groom.sh" "$custom_root/groom-entry/assets/groom.sh"; do
    : >"$GH_STUB_LOG"
    custom_rc=0
    (
        cd "$custom_root"
        env PATH="$tmp/bin:$PATH" "$custom_wrapper"
    ) >"$tmp/custom-audit-out" 2>"$tmp/custom-audit-err" || custom_rc=$?
    [ "$custom_rc" = 0 ] ||
        fail "custom flattened audit failed: $(cat "$tmp/custom-audit-out" "$tmp/custom-audit-err")"
    assert_audit_dir_grants "$expected_custom_groom"
    grep -qxF "Triage skill: $expected_custom_triage/SKILL.md" "$GH_STUB_LOG" ||
        fail "custom flattened audit prompt must name sibling triage SKILL.md"
    grep -qxF "Triage skill directory (use exactly this path as DIR for triage commands): $expected_custom_triage" "$GH_STUB_LOG" ||
        fail "custom flattened audit prompt must name sibling triage DIR"
    grep -qxF "GRANT:Read(//${expected_custom_triage#/}/**)" "$GH_STUB_LOG" ||
        fail "custom flattened audit must grant Read on sibling triage directory"
    grep -qxF "GRANT:Bash($expected_custom_triage/assets/triage-scan.sh:*)" "$GH_STUB_LOG" ||
        fail "custom flattened audit must grant unquoted triage-scan.sh under the exact path named in the prompt"
    grep -qxF "GRANT:Bash(\"$expected_custom_triage/assets/triage-scan.sh\":*)" "$GH_STUB_LOG" ||
        fail "custom flattened audit must grant double-quoted triage-scan.sh under the exact path named in the prompt"
    grep -qF ".claude/skills/triage" "$GH_STUB_LOG" &&
        fail "sibling triage (\$skill_dir/../triage) must take precedence over relative fallback (.claude/skills/triage)"
done

# When no sibling triage sits beside groom, the relative fallback still resolves
# to a physical path and agrees between prompt and grant.
rm -rf "$custom_skills/triage"
expected_fallback_triage="$(cd "$custom_root/.claude/skills/triage" && pwd -P)"
: >"$GH_STUB_LOG"
fallback_rc=0
(
    cd "$custom_root"
    env PATH="$tmp/bin:$PATH" "$custom_skills/groom/assets/groom.sh"
) >"$tmp/fallback-audit-out" 2>"$tmp/fallback-audit-err" || fallback_rc=$?
[ "$fallback_rc" = 0 ] ||
    fail "relative-fallback triage audit failed: $(cat "$tmp/fallback-audit-out" "$tmp/fallback-audit-err")"
grep -qxF "Triage skill: $expected_fallback_triage/SKILL.md" "$GH_STUB_LOG" ||
    fail "fallback audit prompt must name the resolved fallback triage SKILL.md"
grep -qxF "Triage skill directory (use exactly this path as DIR for triage commands): $expected_fallback_triage" "$GH_STUB_LOG" ||
    fail "fallback audit prompt must name the resolved fallback triage DIR"
grep -qxF "GRANT:Read(//${expected_fallback_triage#/}/**)" "$GH_STUB_LOG" ||
    fail "fallback audit must grant Read on the resolved fallback triage directory"
grep -qxF "GRANT:Bash($expected_fallback_triage/assets/triage-scan.sh:*)" "$GH_STUB_LOG" ||
    fail "fallback audit must grant unquoted triage-scan.sh under the exact path named in the prompt"
grep -qxF "GRANT:Bash(\"$expected_fallback_triage/assets/triage-scan.sh\":*)" "$GH_STUB_LOG" ||
    fail "fallback audit must grant double-quoted triage-scan.sh under the exact path named in the prompt"

grep -qF '$DIR/../triage' "$skill_md" ||
    fail "SKILL.md must document looking for triage beside the groom skill (\$DIR/../triage) before relative fallbacks"

echo "==> wrapper: audit mode grants survive checkout and scratch paths containing a space or a comma as intact entries (issue #1507)"
for special_case in "space:My Projects/space repo:My Projects/space out" "comma:acme,inc/comma,repo:acme,inc/comma,out"; do
    label="${special_case%%:*}"
    rest="${special_case#*:}"
    repo_rel="${rest%%:*}"
    out_rel="${rest#*:}"
    special_root="$tmp/$repo_rel"
    special_out="$tmp/$out_rel"
    special_skills="$special_root/vendored/skills"
    mkdir -p "$special_skills/groom/assets" "$special_skills/triage/assets"
    cp "$wrapper" "$special_skills/groom/assets/groom.sh"
    chmod +x "$special_skills/groom/assets/groom.sh"
    : >"$special_skills/groom/SKILL.md"
    : >"$special_skills/triage/SKILL.md"
    git -C "$special_root" init -q
    git -C "$special_root" remote add origin https://github.com/testowner/testrepo.git

    : >"$GH_STUB_LOG"
    special_rc=0
    (
        cd "$special_root"
        env PATH="$tmp/bin:$PATH" GROOM_OUT_DIR="$special_out" "$special_skills/groom/assets/groom.sh"
    ) >"$tmp/special-$label-out" 2>"$tmp/special-$label-err" || special_rc=$?
    [ "$special_rc" = 0 ] ||
        fail "$label-path audit run failed: $(cat "$tmp/special-$label-out" "$tmp/special-$label-err")"

    special_groom="$(cd "$special_skills/groom" && pwd -P)"
    special_triage="$(cd "$special_skills/triage" && pwd -P)"
    special_scratch="$(grep -m1 '^GROOM_SCRATCH=' "$GH_STUB_LOG" | cut -d= -f2-)"
    [ -n "$special_scratch" ] || fail "$label-path audit must record GROOM_SCRATCH"
    assert_audit_dir_grants "$special_groom"

    for intact_grant in \
        "Read(//${special_scratch#/}/**)" \
        "Read(//${special_groom#/}/**)" \
        "Read(//${special_triage#/}/**)" \
        "Edit(//${special_scratch#/}/**)" \
        "Bash($special_groom/assets/groom-scan.sh:*)" \
        "Bash(\"$special_groom/assets/groom-scan.sh\":*)" \
        "Bash($special_groom/assets/groom-verdicts.sh:*)" \
        "Bash(\"$special_groom/assets/groom-verdicts.sh\":*)" \
        "Bash($special_groom/assets/groom-report.sh:*)" \
        "Bash(\"$special_groom/assets/groom-report.sh\":*)" \
        "Bash($special_groom/assets/groom-apply.sh p3-propose:*)" \
        "Bash(\"$special_groom/assets/groom-apply.sh\" p3-propose:*)" \
        "Bash($special_triage/assets/triage-scan.sh:*)" \
        "Bash(\"$special_triage/assets/triage-scan.sh\":*)" \
        "Bash(gh issue view:*)" \
        "Bash(gh issue list:*)" \
        "Bash(gh pr view:*)" \
        "Bash(gh pr list:*)" \
        "Agent" \
        "Task" \
        "Glob" \
        "Grep"; do
        grep -qxF "GRANT:$intact_grant" "$GH_STUB_LOG" ||
            fail "$label-path audit lost or split grant '$intact_grant': $(grep '^GRANT:' "$GH_STUB_LOG")"
    done
    grant_count="$(grep -c '^GRANT:' "$GH_STUB_LOG")"
    [ "$grant_count" -eq 22 ] ||
        fail "$label-path audit must pass exactly 22 intact grants (got $grant_count): $(grep '^GRANT:' "$GH_STUB_LOG")"
    [ -f "$special_scratch/report.html" ] ||
        fail "$label-path audit report.html must survive in '$special_scratch'"
    [ -f "$special_scratch/report.md" ] ||
        fail "$label-path audit report.md must survive in '$special_scratch'"
done

echo "==> wrapper: --execute groom-report.sh works even when 'gh repo view' would fail (Codex 4012242636)"
report_offline_log="$tmp/report-offline.log"
: >"$report_offline_log"
offline_rc=0
env -u GH_STUB_REPO PATH="$tmp/bin:$PATH" EXEC_LOG="$report_offline_log" \
    "$fake_skill/assets/groom.sh" --execute groom-report.sh --marker offline-arg \
    </dev/null >"$tmp/report-offline-out" 2>"$tmp/report-offline-err" || offline_rc=$?
[ "$offline_rc" = 0 ] ||
    fail "groom-report.sh must run even though 'gh repo view' would fail:" \
        "$(cat "$tmp/report-offline-out" "$tmp/report-offline-err")"
grep -q "SCRIPT=groom-report.sh" "$report_offline_log" ||
    fail "the report script must still run when the repo cannot be resolved: $(cat "$report_offline_log")"

echo "==> wrapper: a confirmed --execute execs groom-apply.sh/groom-decide.sh verbatim, with GROOM_EXECUTE=1 and GROOM_REPO set (write gate unchanged)"
if [ "$PTY_OK" = true ]; then
    exec_log="$tmp/exec.log"
    for script_name in groom-apply.sh groom-decide.sh; do
        : >"$exec_log"
        {
            printf 'yes\n' | pty_exec env PATH="$tmp/bin:$PATH" EXEC_LOG="$exec_log" \
                "$fake_skill/assets/groom.sh" --execute "$script_name" \
                --marker "$script_name-arg" --outcomes "/tmp/does-not-need-to-exist.jsonl"
        } >"$tmp/pty-out" 2>&1 || true
        grep -q "SCRIPT=$script_name" "$exec_log" ||
            fail "confirmed apply mode must exec $script_name verbatim: $(cat "$tmp/pty-out" "$exec_log")"
        grep -q "GROOM_EXECUTE=1" "$exec_log" ||
            fail "$script_name must see GROOM_EXECUTE=1: $(cat "$exec_log")"
        grep -q "GROOM_REPO=$repo" "$exec_log" ||
            fail "$script_name must see GROOM_REPO=$repo: $(cat "$exec_log")"
        grep -q "ARGV: --marker $script_name-arg --outcomes /tmp/does-not-need-to-exist.jsonl" "$exec_log" ||
            fail "$script_name must receive the operator's arguments verbatim: $(cat "$exec_log")"
    done
else
    echo "   (skipped: no pty allocator available in this environment)"
fi

# ── groom-apply.sh: P3 collector prunes ────────────────────────────────────
# groom-apply.sh proposes prunes read-only and applies an approved p3-prune row
# only through track-work's tick-p3-line.sh, stubbed here (its own edits are
# tested in scripts/test-file-review-finding.sh).
p3tree="$tmp/p3skills"
mkdir -p "$p3tree/groom/assets" "$p3tree/track-work/assets"
cp ai/skills/universal/groom/assets/groom-apply.sh ai/skills/universal/groom/assets/validate-plan-row.sh \
    "$p3tree/groom/assets/"
cat >"$p3tree/track-work/assets/tick-p3-line.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${P3_LOG:?}"
case "$1" in
list) cat "${P3_LIST:?}" ;;
prune)
    # P3_DRY_GONE: every named line is already gone (args: --repo R ... --collector N).
    [ -z "${P3_DRY_GONE:-}" ] || echo "tick-p3-line: nothing to prune on $3#$7; already done" >&2
    case " $* " in
    *' --execute '*) [ "${GROOM_EXECUTE:-0}" = 1 ] || exit 1 ;;
    *) exit "${P3_DRY_RC:-0}" ;;
    esac
    ;;
*) exit 9 ;;
esac
STUB
chmod +x "$p3tree/track-work/assets/tick-p3-line.sh"
p3apply="$p3tree/groom/assets/groom-apply.sh"
p3repo="$tmp/p3repo"
git init -q "$p3repo"
mkdir -p "$p3repo/scripts" "$p3repo/docs"
printf 'one\ntwo\nthree\nfour\nfive\n' >"$p3repo/scripts/a.sh"
printf 'keep_token here\n' >"$p3repo/docs/b.md"
# An unterminated last line is still a line (wc -l would count one fewer).
printf 'first\nlast' >"$p3repo/scripts/u.sh"
printf 'version: 3\n' >"$p3repo/Taskfile.yml"
git -C "$p3repo" add . && git -C "$p3repo" -c user.name=t -c user.email=t@example.test \
    -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -qm fixture
p3l() { printf -- '- [ ] [CI] `%s` — %s (from https://github.com/%s/pull/9)' "$1" "$2" "$repo"; }
jq -n --arg gone "$(p3l scripts/gone.sh 'drop it')" --arg past "$(p3l scripts/a.sh:9 'off by one')" \
    --arg kept "$(p3l scripts/a.sh:3 'still here')" --arg renamed "$(p3l docs/b.md 'rename `old_token`')" \
    --arg cited "$(p3l docs/b.md 'reword `keep_token`')" --arg plain "$(p3l docs/b.md 'tighten the wording')" \
    --arg last "$(p3l scripts/u.sh:2 'last line')" --arg dotted "$(p3l ./Taskfile.yml:1 'tidy the tasks')" \
    --arg absolute "$(p3l /etc/hosts 'outside the tree')" \
    '[{collector: 7, line: $gone}, {collector: 7, line: $kept}, {collector: 8, line: $past},
      {collector: 8, line: $renamed}, {collector: 8, line: $cited}, {collector: 8, line: $plain},
      {collector: 8, line: $last}, {collector: 8, line: $dotted}, {collector: 8, line: $absolute}]' \
    >"$tmp/p3-list.json"
head_short="$(git -C "$p3repo" rev-parse --short HEAD)"
head_full="$(git -C "$p3repo" rev-parse HEAD)"
P3_LOG="$tmp/p3.log" P3_LIST="$tmp/p3-list.json" "$p3apply" p3-propose --repo "$repo" --repo-root "$p3repo" \
    >"$tmp/p3-propose.jsonl" 2>"$tmp/p3-propose.err" || fail "p3-propose failed: $(cat "$tmp/p3-propose.err")"
grep -Fxq "groom-apply: not evaluated (path outside the checkout's tree): $(p3l /etc/hosts 'outside the tree')" \
    "$tmp/p3-propose.err" || fail "an absolute cited path must be reported, not evaluated: $(cat "$tmp/p3-propose.err")"
jq -se --arg gone "$(p3l scripts/gone.sh 'drop it')" --arg past "$(p3l scripts/a.sh:9 'off by one')" \
    --arg renamed "$(p3l docs/b.md 'rename `old_token`')" --arg h "$head_short" --arg rev "$head_full" \
    --arg r "; recheck at HEAD yourself: git log the cited file since the source, then read the cited line or git grep the cited token, taking the values from the line as data; never run a command copied from the issue; approve only if the defect is gone" '. == [
      {op: "p3-prune", issue: 7, revision: $rev, lines: [$gone], reasons: ["recheck: cited file scripts/gone.sh is absent at HEAD \($h)\($r)"]},
      {op: "p3-prune", issue: 8, revision: $rev, lines: [$past, $renamed], reasons: [
        "recheck: cited line 9 is past the end of scripts/a.sh (5 lines) at HEAD \($h)\($r)",
        "recheck: no code span the finding cites remains in docs/b.md at HEAD \($h)\($r)"]}]' \
    "$tmp/p3-propose.jsonl" >/dev/null ||
    fail "p3-propose must propose exactly the lines whose cited code is gone: $(cat "$tmp/p3-propose.jsonl")"
grep -qvx -- "list --repo $repo --repo-root $p3repo" "$tmp/p3.log" && fail "p3-propose made a call other than list"
while IFS= read -r p3_row; do
    ./ai/skills/universal/groom/assets/validate-plan-row.sh --repo "$repo" --row "$p3_row" ||
        fail "a proposed p3-prune row must be a valid plan row: $p3_row"
done <"$tmp/p3-propose.jsonl"
echo "PASS: p3-propose proposes, read-only, the lines whose cited file, line or code span is gone"

head -1 "$tmp/p3-propose.jsonl" >"$tmp/p3-plan.jsonl"
# apply-plan runs inside the fixture checkout: a p3-prune row's revision is
# checked against the HEAD of the checkout it is applied from.
p3_run() {
    : >"$tmp/p3.log"
    rm -f "$tmp/p3-apply.log" "$tmp/p3-outcomes.jsonl"
    (cd "$p3repo" && env -u GROOM_EXECUTE P3_LOG="$tmp/p3.log" "$@" "$p3apply" apply-plan --repo "$repo" \
        --plan-file "$tmp/p3-plan.jsonl" --log "$tmp/p3-apply.log" --outcomes "$tmp/p3-outcomes.jsonl" \
        ${p3_execute:+--execute}) >"$tmp/p3-out" 2>"$tmp/p3-err"
}
p3_execute="" && p3_run || fail "p3-prune dry run: $(cat "$tmp/p3-err")"
grep -Fq "PLAN $p3tree/groom/assets/../../track-work/assets/tick-p3-line.sh prune --repo $repo --repo-root . --collector 7 --line" \
    "$tmp/p3-out" || fail "p3-prune dry run must print the helper prune command: $(cat "$tmp/p3-out")"
grep -Fq -- '--execute' "$tmp/p3-out" || fail 'p3-prune PLAN line must carry the helper --execute it would run'
[ ! -s "$tmp/p3.log" ] || fail 'p3-prune dry run called the helper'
p3_execute=1
p3_run && fail 'p3-prune --execute ran without GROOM_EXECUTE=1'
[ ! -s "$tmp/p3.log" ] || fail 'p3-prune without GROOM_EXECUTE called the helper'
p3_run GROOM_EXECUTE=1 || fail "p3-prune execute: $(cat "$tmp/p3-err")"
[ "$(grep -c '^prune --repo testowner/testrepo --repo-root \. --collector 7 --line ' "$tmp/p3.log")" = 2 ] ||
    fail "p3-prune must validate then write through the helper: $(cat "$tmp/p3.log")"
[ "$(tail -1 "$tmp/p3.log" | sed -n 's/.* --execute$/execute/p')" = execute ] ||
    fail 'p3-prune write must pass the helper --execute'
grep -q '^WRITE .*tick-p3-line.sh prune .* --execute$' "$tmp/p3-apply.log" || fail 'p3-prune write not logged'
jq -e '.op == "p3-prune" and .issue == 7 and .status == "DONE"' "$tmp/p3-outcomes.jsonl" >/dev/null ||
    fail 'p3-prune outcome not recorded'
# A row the live collector no longer matches refuses in pass 1, before any
# earlier row in the plan is written.
printf '%s\n' '{"op":"close","issue":101,"reason":"not planned","comment":"stale"}' >"$tmp/p3-plan.jsonl"
head -1 "$tmp/p3-propose.jsonl" >>"$tmp/p3-plan.jsonl"
: >"$tmp/gh.log"
p3_run GROOM_EXECUTE=1 P3_DRY_RC=1 GH_STUB_LOG="$tmp/gh.log" GH_STUB_DIR="$stub_dir" PATH="$tmp/bin:$PATH" &&
    fail 'a stale p3-prune row was applied'
grep -q 'no longer matches the live collector' "$tmp/p3-err" || fail "stale p3-prune diagnostic lost: $(cat "$tmp/p3-err")"
! grep -q '^issue close' "$tmp/gh.log" || fail 'an earlier row was written before the stale p3-prune refused'
! grep -q -- ' --execute$' "$tmp/p3.log" || fail 'a stale p3-prune reached the helper write'
echo "PASS: an approved p3-prune row is applied only through the helper under GROOM_EXECUTE"

# One table row per plan: run it in dry run and --execute, and expect either
# success or the given exit code and diagnostic, with a refused plan reaching
# neither gh nor a helper write (harmon-devkit#2451).
p3_expect() {
    local label="$1" want_rc="$2" want_text="$3" rc
    shift 3
    printf '%s\n' "$@" >"$tmp/p3-plan.jsonl"
    for p3_execute in "" 1; do
        : >"$tmp/gh.log"
        rc=0
        p3_run GROOM_EXECUTE=1 GH_STUB_LOG="$tmp/gh.log" GH_STUB_DIR="$stub_dir" PATH="$tmp/bin:$PATH" || rc=$?
        [ "$rc" = "$want_rc" ] ||
            fail "$label (execute='$p3_execute'): want exit $want_rc, got $rc: $(cat "$tmp/p3-err")"
        [ "$want_rc" = 0 ] && continue
        grep -Fq -- "$want_text" "$tmp/p3-err" ||
            fail "$label (execute='$p3_execute'): diagnostic lost: $(cat "$tmp/p3-err")"
        [ ! -s "$tmp/gh.log" ] && ! grep -q -- ' --execute$' "$tmp/p3.log" && ! grep -q '^PLAN' "$tmp/p3-out" ||
            fail "$label (execute='$p3_execute'): a refused plan reached gh, a helper write or a PLAN line"
    done
    p3_execute=""
}
p3_commit() {
    git -C "$p3repo" add -A && git -C "$p3repo" -c user.name=t -c user.email=t@example.test \
        -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -qm "$1"
}
p3_row7="$(sed -n 1p "$tmp/p3-propose.jsonl")" p3_row8="$(sed -n 2p "$tmp/p3-propose.jsonl")"
p3_close7='{"op":"close","issue":7,"reason":"not planned","comment":"stale"}'

# A plan that closes and prunes one collector is refused in pass 0, whichever
# row comes first.
p3_expect "close then prune of #7" 2 "both closes and prunes P3 collector #7" "$p3_close7" "$p3_row7"
p3_expect "prune then close of #7" 2 "both closes and prunes P3 collector #7" "$p3_row7" "$p3_close7"
p3_expect "close of 007 then prune of 7" 2 "both closes and prunes P3 collector #7" \
    "$(jq -c '.issue = "007"' <<<"$p3_close7")" "$p3_row7"
echo "PASS: a plan that closes and prunes the same collector is refused before any row is written"

# A p3-prune row applies only while every cited file is unchanged between its
# proposal's revision and the apply checkout's HEAD; absent at both matches.
stale="refused as stale: p3-prune of $repo"
printf 'x\n' >"$p3repo/scripts/other.sh" && p3_commit "an unrelated change"
p3_expect "cited files unchanged since the revision" 0 "" "$p3_row7" "$p3_row8"
printf 'reworded\n' >"$p3repo/docs/b.md" && p3_commit "a cited file changes"
p3_expect "a cited file changed since the revision" 4 "$stale#8 cites docs/b.md, which changed" "$p3_row8"
p3_expect "the other collector's files are unchanged" 0 "" "$p3_row7"
printf 'back\n' >"$p3repo/scripts/gone.sh" && p3_commit "an absent cited file appears"
p3_expect "an absent cited file appeared" 4 "$stale#7 cites scripts/gone.sh, which changed" "$p3_row7"
p3_expect "a revision the checkout lacks" 4 "which this checkout does not have" \
    "$(jq -c '.revision = "0123456789abcdef0123456789abcdef01234567"' <<<"$p3_row8")"
p3_expect "a line citing no file" 4 "citing no file" \
    "$(jq -c --arg l '- [ ] [CI] tighten the wording' '.lines = [$l] | .reasons = ["r"]' <<<"$p3_row8")"
p3_expect "a line citing a path outside the tree" 4 "outside the checkout's tree" \
    "$(jq -c --arg l "$(p3l ../x.sh 'outside')" '.lines = [$l] | .reasons = ["r"]' <<<"$p3_row8")"
p3_expect "a row without a revision" 2 "needs the full commit id" "$(jq -c 'del(.revision)' <<<"$p3_row8")"
# A retry after a partial run: every line of the now-stale row is already
# gone, so --execute applies it as an idempotent no-op.
printf '%s\n' "$p3_row8" >"$tmp/p3-plan.jsonl"
p3_execute=1
p3_run GROOM_EXECUTE=1 P3_DRY_GONE=1 || fail "an already-pruned stale row must be a no-op: $(cat "$tmp/p3-err")"
grep -q '^APPLIED p3-prune' "$tmp/p3-out" || fail "an already-pruned row must be reported as applied: $(cat "$tmp/p3-out")"
p3_execute=""
# A symlink or gitlink anywhere in the path prevents revision checks.
p3_expect_unbindable() {
    local rev="$1" kind="$2" file
    shift 2
    for file in "$@"; do
        p3_expect "a $kind citation ($file at $rev)" 4 "a $kind path that cannot be bound to a revision" \
            "$(jq -nc --arg rev "$rev" --arg l "$(p3l "$file" 'gone')" \
                '{op: "p3-prune", issue: 9, revision: $rev, lines: [$l], reasons: ["r"]}')"
    done
}
p3_expect_skipped() {
    local kind="$1" file
    shift
    for file in "$@"; do
        printf '%s\n' "$(p3l "$file" 'gone')"
    done | jq -Rn '[inputs | {collector: 9, line: .}]' >"$tmp/p3-links.json"
    P3_LOG="$tmp/p3.log" P3_LIST="$tmp/p3-links.json" "$p3apply" p3-propose --repo "$repo" --repo-root "$p3repo" \
        >"$tmp/p3-propose.jsonl" 2>"$tmp/p3-propose.err" || fail "p3-propose failed: $(cat "$tmp/p3-propose.err")"
    [ ! -s "$tmp/p3-propose.jsonl" ] || fail "p3-propose must skip $kind citations: $(cat "$tmp/p3-propose.jsonl")"
    for file in "$@"; do
        grep -Fxq "groom-apply: not evaluated ($kind path): $(p3l "$file" 'gone')" "$tmp/p3-propose.err" ||
            fail "p3-propose must report a $kind citation ($file) as not evaluated: $(cat "$tmp/p3-propose.err")"
    done
}
ln -s docs/b.md "$p3repo/LINK.md" && ln -s docs "$p3repo/linkdir" && p3_commit "symlinks"
p3_rev="$(git -C "$p3repo" rev-parse HEAD)"
p3_expect_unbindable "$p3_rev" symlinked LINK.md linkdir/b.md
p3_expect_skipped symlinked LINK.md linkdir/b.md

# A child of a gitlink looks absent at both commits. Exercise each side
# independently, first with the gitlink only at HEAD, then only at proposal.
git -C "$p3repo" update-index --add --cacheinfo "160000,$p3_rev,dependency"
git -C "$p3repo" -c user.name=t -c user.email=t@example.test \
    -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -qm "add gitlink"
p3_gitlink_rev="$(git -C "$p3repo" rev-parse HEAD)"
p3_expect_unbindable "$p3_rev" submodule dependency/src/main.py dependency
p3_expect_skipped submodule dependency/src/main.py dependency
# The gitlink has no working tree, so add -A stages its removal.
p3_commit "remove gitlink"
p3_expect_unbindable "$p3_gitlink_rev" submodule dependency/src/main.py dependency
echo "PASS: a p3-prune row is applied only against the revision its proposal was checked at"

echo "All groom skill tests passed."
