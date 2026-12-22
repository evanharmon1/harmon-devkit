#!/usr/bin/env bash
# test-release-claim.sh — offline behavioral tests for release-claim.sh's jq
# invocation: large API payloads must flow through jq via file, never argv
# (devkit#866), and a jq failure must be distinguishable from a `gh api`
# failure so it can never masquerade as "could not fetch comments".
set -euo pipefail
cd "$(dirname "$0")/.."

script="$PWD/ai/skills/universal/track-work/assets/release-claim.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub"
cat >"$stub/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = api ]; then
    shift
    path=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --paginate | --slurp) shift ;;
        *) path="$1"; shift ;;
        esac
    done
    case "$path" in
    */timeline)
        [ ! -e "${RC_TIMELINE_FAIL_FLAG:-/nonexistent}" ] || exit 1
        cat "$RC_TIMELINE_FILE"
        ;;
    */comments)
        [ ! -e "${RC_COMMENTS_FAIL_FLAG:-/nonexistent}" ] || exit 1
        if [ -n "${RC_COMMENTS_MALFORMED:-}" ]; then
            printf 'not valid json\n'
        else
            cat "$RC_COMMENTS_FILE"
        fi
        ;;
    *)
        cat "$RC_ISSUE_FILE"
        ;;
    esac
    exit 0
fi
if [ "${1:-}" = issue ] && [ "${2:-}" = view ]; then
    if [ -n "${RC_REOPEN_AFTER_EDIT:-}" ] && grep -q '^gh pr edit' "$RC_LOG"; then
        jq '.state = "OPEN"' "$RC_ISSUE_FILE"
        exit 0
    fi
    cat "$RC_ISSUE_FILE"
    exit 0
fi
if [ "${1:-}" = pr ] && [ "${2:-}" = list ]; then
    if [ -n "${RC_PR_LIST_FILE:-}" ] && [ -e "$RC_PR_LIST_FILE" ]; then
        cat "$RC_PR_LIST_FILE"
    else
        printf '[]\n'
    fi
    exit 0
fi
if [ "${1:-}" = pr ] && [ "${2:-}" = view ]; then
    [ -z "${RC_PR_VIEW_FAIL:-}" ] || exit 1
    pr_num="${3:-}"
    if [ -n "${RC_PR_NULL_LABELS:-}" ] && grep -q '^gh pr edit' "$RC_LOG"; then
        jq '.labels = null' "$RC_PR_DIR/$pr_num.json"
        exit 0
    fi
    if [ -n "${RC_PR_DIR:-}" ] && [ -e "$RC_PR_DIR/$pr_num.json" ]; then
        cat "$RC_PR_DIR/$pr_num.json"
    elif [ -n "${RC_PR_FILE:-}" ] && [ -e "$RC_PR_FILE" ]; then
        cat "$RC_PR_FILE"
    else
        printf '{"number":%s,"state":"OPEN","isCrossRepository":false,"headRefName":"fix/test","labels":[]}\n' "${pr_num:-1}"
    fi
    exit 0
fi
if [ "${1:-}" = pr ] && [ "${2:-}" = edit ]; then
    [ -z "${RC_LOG:-}" ] || printf 'gh %s\n' "$*" >>"$RC_LOG"
    [ -z "${RC_FAIL_PR_EDIT:-}" ] || exit 1
    pr_num="${3:-}"
    target=""
    if [ -n "${RC_PR_DIR:-}" ] && [ -e "$RC_PR_DIR/$pr_num.json" ]; then
        target="$RC_PR_DIR/$pr_num.json"
    elif [ -n "${RC_PR_FILE:-}" ] && [ -e "$RC_PR_FILE" ]; then
        target="$RC_PR_FILE"
    fi
    if [ -n "$target" ] && [ -z "${RC_IGNORE_PR_REMOVE:-}" ]; then
        shift 3
        while [ "$#" -gt 0 ]; do
            case "$1" in
            --remove-label)
                jq --arg l "$2" '.labels |= map(select(.name != $l))' "$target" >"$target.next"
                mv "$target.next" "$target"
                shift 2
                ;;
            *) shift ;;
            esac
        done
    fi
    exit 0
fi
if [ "${1:-}" = issue ] && [ "${2:-}" = comment ]; then
    [ -z "${RC_LOG:-}" ] || printf 'gh %s\n' "$*" >>"$RC_LOG"
    if [ -n "${RC_COMMENT_OUT:-}" ]; then
        cat >"$RC_COMMENT_OUT"
    else
        cat >/dev/null
    fi
    exit 0
fi
if [ "${1:-}" = issue ] && [ "${2:-}" = edit ]; then
    [ -z "${RC_LOG:-}" ] || printf 'gh %s\n' "$*" >>"$RC_LOG"
    [ -z "${RC_FAIL_ISSUE_EDIT:-}" ] || exit 1
    if [ -n "${RC_MUTATE_ISSUE:-}" ]; then
        shift 3
        while [ "$#" -gt 0 ]; do
            case "$1" in
            --remove-label)
                jq --arg l "$2" '.labels |= map(select(.name != $l))' "$RC_ISSUE_FILE" >"$RC_ISSUE_FILE.next"
                mv "$RC_ISSUE_FILE.next" "$RC_ISSUE_FILE"
                shift 2
                ;;
            --add-label)
                jq --arg l "$2" '.labels += [{"name":$l}]' "$RC_ISSUE_FILE" >"$RC_ISSUE_FILE.next"
                mv "$RC_ISSUE_FILE.next" "$RC_ISSUE_FILE"
                shift 2
                ;;
            --remove-assignee)
                jq --arg a "$2" '.assignees |= map(select((.login | ascii_downcase) != ($a | ascii_downcase)))' "$RC_ISSUE_FILE" >"$RC_ISSUE_FILE.next"
                mv "$RC_ISSUE_FILE.next" "$RC_ISSUE_FILE"
                shift 2
                ;;
            *) shift ;;
            esac
        done
    fi
    exit 0
fi
exit 1
STUB
chmod +x "$stub/gh"

issue_file="$tmp/issue.json"
comments_file="$tmp/comments.json"
timeline_file="$tmp/timeline.json"

# A single trusted "Claiming —" comment from a currently-assigned collaborator,
# proven historical via a timeline "assigned" event before the comment's
# updated_at. This is the smallest fixture release-claim.sh can compute a
# verdict from; the large-fixture case pads the timeline and comments page
# around the exact same claim and must reach the exact same decision.
make_issue() {
    cat >"$issue_file" <<'EOF'
{"state":"OPEN","assignees":[{"login":"workerbot"}],"labels":[{"name":"claim:gpt"}]}
EOF
}

make_comment_body() {
    cat <<'EOF'
Claiming — starting implementation on branch fix/test (session test-session).

Preflight (§3):
assignee added by this claim: quoted phrase
`claim:` label added by this claim: quoted phrase
`claim:` label displaced by this claim: quoted phrase
assignee logins owned by this claim chain: quoted phrase
`claim:` label owned by this claim chain: quoted phrase
`claim:` label displaced by this claim chain: quoted phrase
assignee owned by this claim chain: quoted phrase
assignee login owned by this claim chain: quoted phrase
`claim:` model label added by this claim: quoted phrase
`claim:` model label owned by this claim chain: quoted phrase

Claim record (for `/wrap` — undo only what this claim added):
- harness: test
- model: test
- family: gpt
- runtime environment: coder
- session: test-session
- assignee added by this claim: yes
- `claim:` label added by this claim: claim:gpt
- `claim:` label displaced by this claim: none
- assignee logins owned by this claim chain: workerbot
- `claim:` label owned by this claim chain: claim:gpt
- `claim:` label displaced by this claim chain: none
EOF
}

make_model_comment_body() {
    local family_label="${1:-claim:gpt}" model_label="${2:-claim:gpt:gpt-5}"
    cat <<EOF
Claiming — starting implementation on branch fix/test (session test-session).

Claim record (for \`/wrap\` — undo only what this claim added):
- harness: test
- model: test
- family: gpt
- runtime environment: coder
- session: test-session
- assignee added by this claim: yes
- \`claim:\` label added by this claim: $family_label
- \`claim:\` model label added by this claim: $model_label
- \`claim:\` label displaced by this claim: none
- assignee logins owned by this claim chain: workerbot
- \`claim:\` label owned by this claim chain: $family_label
- \`claim:\` model label owned by this claim chain: $model_label
- \`claim:\` label displaced by this claim chain: none
EOF
}

make_legacy_comment_body() {
    cat <<'EOF'
Claiming — starting implementation on branch fix/test (session test-session).

Preflight (§3):
assignee added by this claim: quoted phrase
label added by this claim: quoted phrase
label displaced by this claim: quoted phrase
assignee owned by this claim chain: quoted phrase
assignee login owned by this claim chain: quoted phrase
label owned by this claim chain: quoted phrase
label displaced by this claim chain: quoted phrase

Claim record (for `/wrap` — undo only what this claim added):
- assignee added by this claim: yes
- `claim:` label added by this claim: claim:gpt
- `claim:` label displaced by this claim: none
EOF
}

# comments/timeline pages are `gh api --paginate --slurp` output: an array
# whose single element is the one page's own array of items.
make_comments_file() {
    local pad_comments="$1"
    jq -n --arg body "$(make_comment_body)" --argjson pad "$pad_comments" '
        [(
            [{id: 1, user: {login: "workerbot"}, author_association: "COLLABORATOR",
              created_at: "2026-01-02T00:00:00Z", updated_at: "2026-01-02T00:00:00Z",
              body: $body}]
            + [range($pad) | {id: (100 + .), user: {login: "rando"},
                               author_association: "NONE",
                               created_at: "2026-01-02T00:00:00Z",
                               body: ("padding comment " * 50)}]
        )]
    ' >"$comments_file"
}

make_timeline_file() {
    local pad_events="$1"
    jq -n --argjson pad "$pad_events" '
        [(
            [{event: "assigned", created_at: "2026-01-01T00:00:00Z",
              assignee: {login: "workerbot"}}]
            + [range($pad) | {event: "labeled", label: {name: ("padding-" * 20)}}]
        )]
    ' >"$timeline_file"
}

run_release() {
    local rc=0
    env PATH="$stub:$PATH" \
        RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
        RC_TIMELINE_FILE="$timeline_file" \
        RC_TIMELINE_FAIL_FLAG="${RUN_TIMELINE_FAIL_FLAG:-}" \
        RC_COMMENTS_FAIL_FLAG="${RUN_COMMENTS_FAIL_FLAG:-}" \
        RC_COMMENTS_MALFORMED="${RUN_COMMENTS_MALFORMED:-}" \
        "$script" --repo test-owner/test-repo --issue 1 --reason "test" --dry-run \
        >"$tmp/out" 2>"$tmp/err" || rc=$?
    printf '%s\n' "$rc"
}

echo "==> 1. a large timeline (>256KB) and comments page (>128KB) reach the same verdict as small fixtures"
make_issue

# Both structured and legacy record grammars must ignore record-shaped phrases
# in the free-form preflight block. The heading-less legacy record remains
# readable under its historical whole-body grammar.
make_comments_file 0
make_timeline_file 0
[ "$(run_release)" = 0 ] || fail "new-format record with quoted preflight phrases must release: $(cat "$tmp/err")"
make_legacy_comments_file() {
    jq -n --arg body "$(make_legacy_comment_body)" '[([{id: 1, user: {login: "workerbot"}, author_association: "COLLABORATOR", created_at: "2026-01-02T00:00:00Z", updated_at: "2026-01-02T00:00:00Z", body: $body}])]' >"$comments_file"
}
make_legacy_comments_file
[ "$(run_release)" = 0 ] || fail "legacy record with quoted preflight phrases must release: $(cat "$tmp/err")"
grep -q 'remove-label claim:gpt' "$tmp/err" || fail "legacy record must retain the expected release plan"

# A heading-less older record keeps its prior behavior (whole-body legacy scan).
make_legacy_comments_file
jq '.[0][0].body |= sub("Claim record \\(for `/wrap` — undo only what this claim added\\):\\n"; "")' "$comments_file" >"$tmp/comments.no-heading"
cp "$tmp/comments.no-heading" "$comments_file"
[ "$(run_release)" = 0 ] || fail "heading-less legacy record behavior changed: $(cat "$tmp/err")"
if grep -Eq -- '--remove-(label|assignee)' "$tmp/err"; then
    fail "heading-less record must leave live markers untouched: $(cat "$tmp/err")"
fi

make_comments_file 0
make_timeline_file 0
[ "$(run_release)" = 0 ] || fail "small fixture should release cleanly: $(cat "$tmp/err")"
cp "$tmp/err" "$tmp/err.small"

make_comments_file 400
make_timeline_file 4000
[ "$(wc -c <"$timeline_file" | tr -d ' ')" -gt 262144 ] || fail "timeline fixture must exceed 256 KB"
[ "$(wc -c <"$comments_file" | tr -d ' ')" -gt 131072 ] || fail "comments fixture must exceed 128 KB"
[ "$(run_release)" = 0 ] || fail "large fixture should release cleanly, not fail on argument size: $(cat "$tmp/err")"
# The #477 author_association diagnostic reports every value it actually saw,
# so it necessarily differs between fixtures once padding comments (NONE) join
# the single real comment (COLLABORATOR) — that line is excluded from the
# verdict comparison; everything else must still match exactly.
grep -v 'author_association values seen' "$tmp/err.small" >"$tmp/err.small.filtered"
grep -v 'author_association values seen' "$tmp/err" >"$tmp/err.filtered"
diff "$tmp/err.small.filtered" "$tmp/err.filtered" >/dev/null || fail "large fixture reached a different verdict than the small fixture"

echo "==> 2. static: the script never passes trusted/timeline through jq argv again"
if grep -q -- '--argjson trusted' "$script" || grep -q -- '--argjson timeline' "$script"; then
    fail "release-claim.sh must not pass \$trusted_json/\$lineage_timeline via --argjson (devkit#866)"
fi

echo "==> 3. a forced jq failure reports jq's own message, not 'could not fetch comments'"
make_comments_file 0
make_timeline_file 0
rc="$(RUN_COMMENTS_MALFORMED=1 run_release)"
[ "$rc" = 2 ] || fail "a jq failure must fail closed with exit 2, got $rc: $(cat "$tmp/err")"
grep -q "could not fetch comments" "$tmp/err" && fail "a jq failure must not masquerade as a fetch failure: $(cat "$tmp/err")"
grep -qi "jq" "$tmp/err" || fail "a jq failure must name jq: $(cat "$tmp/err")"

echo "==> 4. an oversized issue body (>128KB) reaches the same verdict as a small one"
# The #477 any-claiming check feeds $issue_json to jq — a second large input
# alongside the timeline/comments pages above. A long issue body must not
# reintroduce the class of bug #868 just removed for the other two.
jq -n '{state: "OPEN", assignees: [{login: "workerbot"}], labels: [{name: "claim:gpt"}],
        body: ("padding issue body " * 10000)}' >"$issue_file"
[ "$(wc -c <"$issue_file" | tr -d ' ')" -gt 131072 ] || fail "issue fixture must exceed 128 KB"
make_comments_file 0
make_timeline_file 0
[ "$(run_release)" = 0 ] || fail "an oversized issue body must not fail on argument size: $(cat "$tmp/err")"
make_issue

echo "==> 5. a forced failure evaluating claim-protocol evidence fails closed, never falls through to exit 3"
# #477 exit 5 depends on $any_claiming_file being populated; before this test
# was added, an unguarded jq failure there left the file empty and exit-5's
# consumer silently fell through to the benign exit 3 with markers still
# surviving (Codex cloud review, round 1) — the exact bug class #868 removed
# elsewhere in this same function, reintroduced here. Malformed comments
# break this step (it parses the same comments page) before the later
# trusted/timeline step ever runs, so the message below proves it is this
# step's own guard that caught it, not a coincidence of ordering.
make_comments_file 0
make_timeline_file 0
rc="$(RUN_COMMENTS_MALFORMED=1 run_release)"
[ "$rc" = 2 ] || fail "a claim-protocol-evidence jq failure must fail closed with exit 2, got $rc: $(cat "$tmp/err")"
[ "$rc" != 3 ] || fail "a claim-protocol-evidence jq failure must never fall through to the benign exit 3"
grep -qi "claim-protocol evidence" "$tmp/err" || fail "the failure must name what step broke: $(cat "$tmp/err")"

echo "==> 6. an unreachable gh api still reports the original fetch-failure message"
: >"$tmp/comments.fail"
rc="$(RUN_COMMENTS_FAIL_FLAG="$tmp/comments.fail" run_release)"
[ "$rc" = 2 ] || fail "a gh api failure must fail closed with exit 2, got $rc: $(cat "$tmp/err")"
grep -q "could not fetch comments" "$tmp/err" || fail "a gh api failure must report 'could not fetch comments': $(cat "$tmp/err")"

echo "==> 7. claim release removes claim:* and leaves the implementer record in place (#1269)"
# The four implementer values are a record of fact, not a claim marker: the
# release plan removes the claim label and never names a model-* label.
jq -n '{state: "OPEN", assignees: [{login: "workerbot"}],
        labels: ([{name: "claim:gpt"}] + ([("model-family:gpt", "model:sol",
                  "model-version:6.1", "model-effort:high")] | map({name: .})))}' >"$issue_file"
make_comments_file 0
make_timeline_file 0
[ "$(run_release)" = 0 ] || fail "an issue carrying the implementer record must release cleanly: $(cat "$tmp/err")"
grep -qF -- "--remove-label claim:gpt" "$tmp/err" || fail "the release plan must remove claim:gpt: $(cat "$tmp/err")"
if grep -E -- '--remove-label model(-family|-version|-effort)?:' "$tmp/err"; then
    fail "claim release must never remove an implementer label"
fi
make_issue

echo "==> 8. a handoff retry accepts only the exact prior release with its key and cleared markers"
key="$(node -e 'process.stdout.write(require("node:crypto").createHash("sha256").update("test-handoff").digest("hex"))')"
make_issue
jq -n --arg claim "$(make_comment_body)" --arg key "$key" '[[(
    {id: 1, user: {login: "workerbot"}, author_association: "COLLABORATOR",
     created_at: "2026-01-02T00:00:00Z", updated_at: "2026-01-02T00:00:00Z", body: $claim},
    {id: 2, user: {login: "github-actions[bot]"}, author_association: "NONE",
     created_at: "2026-01-03T00:00:00Z", updated_at: "2026-01-03T00:00:00Z",
     body: ("Claim released — plan-revise handoff key=" + $key + ". (Supersedes the claim record above.)")}
)]]' >"$comments_file"
jq -n '[[(
    {event: "assigned", created_at: "2026-01-01T00:00:00Z", assignee: {login: "workerbot"}}
)]]' >"$timeline_file"
cat >"$issue_file" <<'EOF'
{"state":"OPEN","assignees":[],"labels":[]}
EOF
run_idempotent_release() {
    local rc=0
    env PATH="$stub:$PATH" \
        RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
        RC_TIMELINE_FILE="$timeline_file" \
        "$script" --repo test-owner/test-repo --issue 1 \
        --reason "plan-revise handoff key=$key" --branch fix/test \
        --idempotency-key "$key" --dry-run >"$tmp/out" 2>"$tmp/err" || rc=$?
    printf '%s\n' "$rc"
}
[ "$(run_idempotent_release)" = 0 ] || fail "a completed exact handoff release must be an idempotent success: $(cat "$tmp/err")"
grep -q 'idempotent retry' "$tmp/err" || fail "idempotent success must say it verified the prior release"
cat >"$issue_file" <<'EOF'
{"state":"OPEN","assignees":[],"labels":[{"name":"claim:gpt"}]}
EOF
[ "$(run_idempotent_release)" = 3 ] || fail "a surviving claim marker must prevent idempotent success"
grep -q 'cannot be proven complete' "$tmp/err" || fail "partial release refusal must explain the surviving marker"

echo "==> 9. release-claim removes claim labels from issue and every open same-repo delivery PR"
pr_dir="$tmp/prs"
pr_list_file="$tmp/pr-list.json"
rc_log="$tmp/rc.log"
rc_comment="$tmp/rc-comment.txt"
mkdir -p "$pr_dir"
cat >"$issue_file" <<'EOF'
{"state":"OPEN","assignees":[{"login":"workerbot"}],"labels":[{"name":"claim:gpt"},{"name":"claim:gpt:gpt-5"},{"name":"bug"}],"closedByPullRequestsReferences":[{"number":10},{"number":11}]}
EOF
cat >"$pr_list_file" <<'EOF'
[{"number":12,"headRefName":"fix/test","isCrossRepository":false},{"number":13,"headRefName":"fix/test","isCrossRepository":true}]
EOF
cat >"$pr_dir/10.json" <<'EOF'
{"number":10,"state":"OPEN","isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"},{"name":"claim:gpt:gpt-5"},{"name":"stage:integration"}]}
EOF
cat >"$pr_dir/11.json" <<'EOF'
{"number":11,"state":"CLOSED","isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"}]}
EOF
cat >"$pr_dir/12.json" <<'EOF'
{"number":12,"state":"OPEN","isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"}]}
EOF
cat >"$pr_dir/13.json" <<'EOF'
{"number":13,"state":"OPEN","isCrossRepository":true,"headRefName":"fix/test","labels":[{"name":"claim:gpt"}]}
EOF
jq -n --arg claim "$(make_model_comment_body claim:gpt claim:gpt:gpt-5)" '[[(
    {id: 1, user: {login: "workerbot"}, author_association: "COLLABORATOR",
     created_at: "2026-01-02T00:00:00Z", updated_at: "2026-01-02T00:00:00Z", body: $claim}
)]]' >"$comments_file"
: >"$rc_log"
env PATH="$stub:$PATH" \
    RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
    RC_TIMELINE_FILE="$timeline_file" RC_PR_DIR="$pr_dir" \
    RC_PR_LIST_FILE="$pr_list_file" RC_LOG="$rc_log" \
    RC_MUTATE_ISSUE=1 RC_COMMENT_OUT="$rc_comment" \
    "$script" --repo test-owner/test-repo --issue 1 \
    --reason "plan-revise handoff key=$key" --branch fix/test >"$tmp/out" 2>"$tmp/err" ||
    fail "PR mirror release should succeed: $(cat "$tmp/err")"
jq -e '([.labels[].name] | sort) == ["bug"] and (.assignees | length) == 0' "$issue_file" >/dev/null ||
    fail "issue claim labels or assignee not cleared: $(cat "$issue_file")"
jq -e '([.labels[].name] | sort) == ["stage:integration"]' "$pr_dir/10.json" >/dev/null ||
    fail "open PR #10 claim labels not cleared: $(cat "$pr_dir/10.json")"
jq -e '.labels == []' "$pr_dir/12.json" >/dev/null ||
    fail "open branch PR #12 claim labels not cleared: $(cat "$pr_dir/12.json")"
jq -e '.labels | length == 1' "$pr_dir/11.json" >/dev/null || fail "closed PR #11 should stay untouched"
jq -e '.labels | length == 1' "$pr_dir/13.json" >/dev/null || fail "cross-repo PR #13 should stay untouched"
grep -q '^Claim released — ' "$rc_comment" || fail "supersede comment must post after verification"

echo "==> 10. non-sticking PR removal fails exit 4, keeps assignee and withholds comment, then retry finishes"
cat >"$issue_file" <<'EOF'
{"state":"OPEN","assignees":[{"login":"workerbot"}],"labels":[{"name":"claim:gpt"}],"closedByPullRequestsReferences":[{"number":10}]}
EOF
cat >"$pr_dir/10.json" <<'EOF'
{"number":10,"state":"OPEN","isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"}]}
EOF
printf '[]\n' >"$pr_list_file"
jq -n --arg claim "$(make_comment_body)" '[[(
    {id: 1, user: {login: "workerbot"}, author_association: "COLLABORATOR",
     created_at: "2026-01-02T00:00:00Z", updated_at: "2026-01-02T00:00:00Z", body: $claim}
)]]' >"$comments_file"
rm -f "$rc_comment"
rc_fail=0
env PATH="$stub:$PATH" \
    RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
    RC_TIMELINE_FILE="$timeline_file" RC_PR_DIR="$pr_dir" \
    RC_PR_LIST_FILE="$pr_list_file" RC_IGNORE_PR_REMOVE=1 \
    RC_MUTATE_ISSUE=1 RC_COMMENT_OUT="$rc_comment" \
    "$script" --repo test-owner/test-repo --issue 1 \
    --reason "plan-revise handoff key=$key" --branch fix/test >"$tmp/out" 2>"$tmp/err" || rc_fail=$?
[ "$rc_fail" = 4 ] || fail "non-sticking PR write must exit 4 (got $rc_fail): $(cat "$tmp/err")"
[ ! -e "$rc_comment" ] || fail "supersede comment must be withheld on PR verification failure"
jq -e '(.assignees | length) == 1' "$issue_file" >/dev/null ||
    fail "assignee must stay live for trusted retry after PR mirror failure"

env PATH="$stub:$PATH" \
    RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
    RC_TIMELINE_FILE="$timeline_file" RC_PR_DIR="$pr_dir" \
    RC_PR_LIST_FILE="$pr_list_file" RC_MUTATE_ISSUE=1 RC_COMMENT_OUT="$rc_comment" \
    "$script" --repo test-owner/test-repo --issue 1 \
    --reason "plan-revise handoff key=$key" --branch fix/test >"$tmp/out" 2>"$tmp/err" ||
    fail "retry after partial PR failure should complete: $(cat "$tmp/err")"
jq -e '.labels == []' "$pr_dir/10.json" >/dev/null || fail "retry must clear remaining PR #10 label"
jq -e '(.assignees | length) == 0' "$issue_file" >/dev/null || fail "retry must clear assignee"
grep -q '^Claim released — ' "$rc_comment" || fail "retry must post supersede comment"

echo "==> 11. idempotent retry refuses if an open delivery PR still carries a claim label"
jq -n --arg claim "$(make_comment_body)" --arg key "$key" '[[(
    {id: 1, user: {login: "workerbot"}, author_association: "COLLABORATOR",
     created_at: "2026-01-02T00:00:00Z", updated_at: "2026-01-02T00:00:00Z", body: $claim},
    {id: 2, user: {login: "github-actions[bot]"}, author_association: "NONE",
     created_at: "2026-01-03T00:00:00Z", updated_at: "2026-01-03T00:00:00Z",
     body: ("Claim released — plan-revise handoff key=" + $key + ". (Supersedes the claim record above.)")}
)]]' >"$comments_file"
cat >"$issue_file" <<'EOF'
{"state":"OPEN","assignees":[],"labels":[],"closedByPullRequestsReferences":[{"number":10}]}
EOF
cat >"$pr_dir/10.json" <<'EOF'
{"number":10,"state":"OPEN","isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"}]}
EOF
rc_pr_left=0
env PATH="$stub:$PATH" \
    RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
    RC_TIMELINE_FILE="$timeline_file" RC_PR_DIR="$pr_dir" \
    RC_PR_LIST_FILE="$pr_list_file" \
    "$script" --repo test-owner/test-repo --issue 1 \
    --reason "plan-revise handoff key=$key" --branch fix/test \
    --idempotency-key "$key" >"$tmp/out" 2>"$tmp/err" || rc_pr_left=$?
[ "$rc_pr_left" = 3 ] || fail "surviving PR claim label must prevent idempotent success (got $rc_pr_left)"
cat >"$pr_dir/10.json" <<'EOF'
{"number":10,"state":"OPEN","isCrossRepository":false,"headRefName":"fix/test","labels":[]}
EOF
env PATH="$stub:$PATH" \
    RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
    RC_TIMELINE_FILE="$timeline_file" RC_PR_DIR="$pr_dir" \
    RC_PR_LIST_FILE="$pr_list_file" \
    "$script" --repo test-owner/test-repo --issue 1 \
    --reason "plan-revise handoff key=$key" --branch fix/test \
    --idempotency-key "$key" >"$tmp/out" 2>"$tmp/err" ||
    fail "idempotent retry must succeed once both issue and PR are clear"

echo "==> 12. release-claim with explicit --pr clears claim labels on that closed PR without sweeping unrelated closed PRs"
cat >"$issue_file" <<'EOF'
{"state":"OPEN","assignees":[{"login":"workerbot"}],"labels":[{"name":"claim:gpt"}],"closedByPullRequestsReferences":[{"number":10},{"number":11}]}
EOF
cat >"$pr_dir/10.json" <<'EOF'
{"number":10,"state":"CLOSED","isDraft":true,"isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"}]}
EOF
cat >"$pr_dir/11.json" <<'EOF'
{"number":11,"state":"CLOSED","isDraft":true,"isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"}]}
EOF
printf '[]\n' >"$pr_list_file"
jq -n --arg claim "$(make_comment_body)" '[[(
    {id: 1, user: {login: "workerbot"}, author_association: "COLLABORATOR",
     created_at: "2026-01-02T00:00:00Z", updated_at: "2026-01-02T00:00:00Z", body: $claim}
)]]' >"$comments_file"
rm -f "$rc_comment"
: >"$rc_log"
env PATH="$stub:$PATH" \
    RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
    RC_TIMELINE_FILE="$timeline_file" RC_PR_DIR="$pr_dir" \
    RC_PR_LIST_FILE="$pr_list_file" RC_LOG="$rc_log" \
    RC_MUTATE_ISSUE=1 RC_COMMENT_OUT="$rc_comment" \
    "$script" --repo test-owner/test-repo --issue 1 \
    --reason "close cleanup" --branch fix/test --pr 10 >"$tmp/out" 2>"$tmp/err" ||
    fail "explicit --pr cleanup on closed PR #10 should succeed: $(cat "$tmp/err")"
jq -e '.labels == [] and (.assignees | length) == 0' "$issue_file" >/dev/null ||
    fail "issue claim labels or assignee not cleared on explicit --pr close cleanup"
jq -e '.labels == []' "$pr_dir/10.json" >/dev/null ||
    fail "targeted closed PR #10 claim labels not cleared: $(cat "$pr_dir/10.json")"
jq -e '([.labels[].name] | sort) == ["claim:gpt"]' "$pr_dir/11.json" >/dev/null ||
    fail "unrelated closed PR #11 must stay untouched: $(cat "$pr_dir/11.json")"

echo "==> 13. G2: explicit --pr targets only that PR, skipping sibling closing-ref and branch PRs, while no---pr releases all discovered delivery PRs"
cat >"$issue_file" <<'EOF'
{"state":"OPEN","assignees":[{"login":"workerbot"}],"labels":[{"name":"claim:gpt"}],"closedByPullRequestsReferences":[{"number":10},{"number":11}]}
EOF
cat >"$pr_list_file" <<'EOF'
[{"number":10,"headRefName":"fix/test","isCrossRepository":false},{"number":12,"headRefName":"fix/test","isCrossRepository":false}]
EOF
cat >"$pr_dir/10.json" <<'EOF'
{"number":10,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"},{"name":"stage:integration"}]}
EOF
cat >"$pr_dir/11.json" <<'EOF'
{"number":11,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"fix/b","labels":[{"name":"claim:gpt"},{"name":"parked"}]}
EOF
cat >"$pr_dir/12.json" <<'EOF'
{"number":12,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"}]}
EOF
jq -n --arg claim "$(make_comment_body)" '[[(
    {id: 1, user: {login: "workerbot"}, author_association: "COLLABORATOR",
     created_at: "2026-01-02T00:00:00Z", updated_at: "2026-01-02T00:00:00Z", body: $claim}
)]]' >"$comments_file"
rm -f "$rc_comment"
: >"$rc_log"
env PATH="$stub:$PATH" \
    RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
    RC_TIMELINE_FILE="$timeline_file" RC_PR_DIR="$pr_dir" \
    RC_PR_LIST_FILE="$pr_list_file" RC_LOG="$rc_log" \
    RC_MUTATE_ISSUE=1 RC_COMMENT_OUT="$rc_comment" \
    "$script" --repo test-owner/test-repo --issue 1 \
    --reason "pr 10 handoff" --branch fix/test --pr 10 >"$tmp/out" 2>"$tmp/err" ||
    fail "explicit --pr 10 release should succeed: $(cat "$tmp/err")"
jq -e '.labels == [] and (.assignees | length) == 0' "$issue_file" >/dev/null ||
    fail "issue claim labels or assignee not cleared on explicit --pr 10 release"
jq -e '([.labels[].name] | sort) == ["stage:integration"]' "$pr_dir/10.json" >/dev/null ||
    fail "explicit --pr 10 must clear claim:gpt from PR #10 while keeping stage:integration: $(cat "$pr_dir/10.json")"
jq -e '([.labels[].name] | sort) == ["claim:gpt","parked"]' "$pr_dir/11.json" >/dev/null ||
    fail "explicit --pr 10 must leave sibling PR #11 on branch fix/b untouched: $(cat "$pr_dir/11.json")"
jq -e '([.labels[].name] | sort) == ["claim:gpt"]' "$pr_dir/12.json" >/dev/null ||
    fail "explicit --pr 10 must leave branch-matched PR #12 untouched: $(cat "$pr_dir/12.json")"

# Without --pr, all discovered open delivery PRs (#10, #11, #12) are released together.
cat >"$issue_file" <<'EOF'
{"state":"OPEN","assignees":[{"login":"workerbot"}],"labels":[{"name":"claim:gpt"}],"closedByPullRequestsReferences":[{"number":10},{"number":11}]}
EOF
cat >"$pr_dir/10.json" <<'EOF'
{"number":10,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"},{"name":"stage:integration"}]}
EOF
cat >"$pr_dir/11.json" <<'EOF'
{"number":11,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"fix/b","labels":[{"name":"claim:gpt"},{"name":"parked"}]}
EOF
cat >"$pr_dir/12.json" <<'EOF'
{"number":12,"state":"OPEN","isDraft":true,"isCrossRepository":false,"headRefName":"fix/test","labels":[{"name":"claim:gpt"}]}
EOF
rm -f "$rc_comment"
: >"$rc_log"
env PATH="$stub:$PATH" \
    RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
    RC_TIMELINE_FILE="$timeline_file" RC_PR_DIR="$pr_dir" \
    RC_PR_LIST_FILE="$pr_list_file" RC_LOG="$rc_log" \
    RC_MUTATE_ISSUE=1 RC_COMMENT_OUT="$rc_comment" \
    "$script" --repo test-owner/test-repo --issue 1 \
    --reason "no-pr release" --branch fix/test >"$tmp/out" 2>"$tmp/err" ||
    fail "no---pr release across multiple delivery PRs should succeed: $(cat "$tmp/err")"
jq -e '.labels == [] and (.assignees | length) == 0' "$issue_file" >/dev/null ||
    fail "no---pr release must clear issue markers"
jq -e '([.labels[].name] | sort) == ["stage:integration"]' "$pr_dir/10.json" >/dev/null ||
    fail "no---pr release must clear claim:gpt from PR #10: $(cat "$pr_dir/10.json")"
jq -e '([.labels[].name] | sort) == ["parked"]' "$pr_dir/11.json" >/dev/null ||
    fail "no---pr release must clear claim:gpt from PR #11: $(cat "$pr_dir/11.json")"
jq -e '.labels == []' "$pr_dir/12.json" >/dev/null ||
    fail "no---pr release must clear claim:gpt from PR #12: $(cat "$pr_dir/12.json")"

echo "==> 14. a recorded value may carry an explanation after a comma (#2505)"
# The claim skill lets a writer explain a value ("n/a, repo has no such
# label"), and the main parser stops at the comma. The lineage proofs must read
# the same value, or a trusted claim strands its assignee when the issue closes.
why=', registry mismatch, maintainer approved a label-less claim'
reset_record() {
    assignee=yes direct=n/a chain=n/a direct_model=n/a chain_model=n/a
    direct_displaced=none chain_displaced=none
    live_labels='[]' association=COLLABORATOR assigned=true earlier='' state=closed
}
labelled_record() {
    reset_record
    direct=claim:gpt chain=claim:gpt direct_model=claim:gpt:gpt-5 chain_model=claim:gpt:gpt-5
    live_labels='[{"name":"claim:gpt"},{"name":"claim:gpt:gpt-5"},{"name":"bug"}]'
}
explained_body() {
    cat <<EOF
Claiming — starting implementation on branch fix/test (session test-session).

Claim record (for \`/wrap\` — undo only what this claim added):
- harness: test
- family: gpt
- assignee added by this claim: $assignee
- \`claim:\` label added by this claim: $direct
- \`claim:\` model label added by this claim: $direct_model
- \`claim:\` label displaced by this claim: $direct_displaced
- assignee logins owned by this claim chain: workerbot
- \`claim:\` label owned by this claim chain: $chain
- \`claim:\` model label owned by this claim chain: $chain_model
- \`claim:\` label displaced by this claim chain: $chain_displaced
EOF
}
# Release the issue for real against the stub: the writes land in $rc_log
# and $issue_file, the release comment in $rc_comment. A body in $earlier is
# posted as the record before the current one.
run_explained() {
    local rc=0 args=(--repo test-owner/test-repo --issue 1 --reason "issue closed (completed)")
    [ "$state" = open ] || args+=(--require-closed)
    jq -n --arg state "$state" --argjson labels "$live_labels" \
        '{state: $state, assignees: [{login: "workerbot"}], labels: $labels}' >"$issue_file"
    jq -n --arg earlier "$earlier" --arg body "$(explained_body)" --arg association "$association" '
        [[$earlier, $body] | map(select(. != "")) | to_entries[]
         | "2026-01-0\(.key + 2)T00:00:00Z" as $at
         | {id: (.key + 1), user: {login: "workerbot"}, author_association: $association,
            created_at: $at, updated_at: $at, body: .value}] | [.]' >"$comments_file"
    jq -n --argjson assigned "$assigned" '[[
        {event: "assigned", created_at: "2026-01-01T00:00:00Z", assignee: {login: "workerbot"}}
        | select($assigned)
    ]]' >"$timeline_file"
    : >"$rc_log"
    rm -f "$rc_comment"
    env PATH="$stub:$PATH" \
        RC_ISSUE_FILE="$issue_file" RC_COMMENTS_FILE="$comments_file" \
        RC_TIMELINE_FILE="$timeline_file" RC_LOG="$rc_log" \
        RC_MUTATE_ISSUE=1 RC_COMMENT_OUT="$rc_comment" \
        "$script" "${args[@]}" >"$tmp/out" 2>"$tmp/err" || rc=$?
    printf '%s\n' "$rc"
}
expect_label_less_release() {
    [ "$(run_explained)" = 0 ] || fail "$1 must release: $(cat "$tmp/err")"
    jq -e '.assignees == []' "$issue_file" >/dev/null || fail "$1 must remove the claimed assignee"
    grep -q '^Claim released — ' "$rc_comment" || fail "$1 must post the release comment"
    if grep -q -- '--remove-label' "$rc_log"; then
        fail "$1 must not attempt a label removal: $(cat "$rc_log")"
    fi
}
expect_refusal() {
    local rc
    rc="$(run_explained)"
    [ "$rc" = "$2" ] || fail "$1 must stop with exit $2 (got $rc): $(cat "$tmp/err")"
    [ ! -s "$rc_log" ] || fail "$1 must write nothing: $(cat "$rc_log")"
}

# The second explanation repeats a field phrase, which is still only prose. The
# third has a blank in front of its comma.
for explanation in "$why" ', nothing added by this claim: no registry entry' " $why"; do
    for field in assignee direct chain direct_model chain_model direct_displaced chain_displaced; do
        reset_record
        printf -v "$field" '%s' "${!field}$explanation"
        expect_label_less_release "an explained $field value ('$explanation')"
    done
done

# A record that owns no label leaves a live one alone, explained or not.
for explanation in '' "$why"; do
    reset_record
    direct="n/a$explanation" live_labels='[{"name":"claim:gpt"}]'
    expect_label_less_release "a label-less record ('$direct') beside a live claim label"
    jq -e '[.labels[].name] == ["claim:gpt"]' "$issue_file" >/dev/null ||
        fail "a label the record does not own must stay"
done

echo "==> 15. an explained label releases exactly like a bare one"
labelled_release() {
    labelled_record
    direct+="$1" chain+="$1" direct_model+="$1" chain_model+="$1"
    [ "$(run_explained)" = 0 ] || fail "a labelled claim ('$direct') must release: $(cat "$tmp/err")"
    jq -e '.assignees == [] and [.labels[].name] == ["bug"]' "$issue_file" >/dev/null ||
        fail "a labelled claim ('$direct') must clear its own markers only: $(cat "$issue_file")"
    cat "$rc_log" "$rc_comment"
}
# On an open issue the release also restores the label the claim displaced.
displaced_release() {
    reset_record
    direct=claim:gpt chain=claim:gpt
    local taken_over
    taken_over="$(explained_body)"
    reset_record
    earlier="$taken_over" state=open live_labels='[{"name":"claim:claude"},{"name":"bug"}]'
    assignee=no direct=claim:claude chain=claim:claude
    direct_displaced="claim:gpt$1" chain_displaced="claim:gpt$1"
    [ "$(run_explained)" = 0 ] || fail "a takeover of '$direct_displaced' must release: $(cat "$tmp/err")"
    jq -e '.assignees == [] and [.labels[].name] == ["bug", "claim:gpt"]' "$issue_file" >/dev/null ||
        fail "a takeover of '$direct_displaced' must restore the displaced label: $(cat "$issue_file")"
    cat "$rc_log" "$rc_comment"
}
for release in labelled_release displaced_release; do
    "$release" '' >"$tmp/release.bare"
    for explanation in ', added on request' ' , added on request'; do
        "$release" "$explanation" >"$tmp/release.explained"
        diff "$tmp/release.bare" "$tmp/release.explained" >/dev/null ||
            fail "an explanation must not change what $release does ('$explanation')"
    done
done

echo "==> 16. untrusted and malformed explained records are still refused with zero writes"
reset_record
direct="n/a$why" association=NONE assigned=false
expect_refusal "an untrusted explained record" 5
while read -r field value; do
    labelled_record
    printf -v "$field" '%s' "$value$why"
    expect_refusal "a malformed $field value ('$value$why')" 2
done <<'EOF'
assignee yes extra
direct nonsense
direct claim:gpt extra
chain nonsense
chain claim:gpt extra
direct_model claim:gpt:gpt-5 extra
direct_model claim:gpt:gp"t-5
chain_model claim:gpt:gp`t-5
assignee no by this claim: yes
direct n/a by this claim: claim:gpt
direct n/a claim chain: claim:gpt
EOF
# An explanation with no value in front of it is not a value.
for field in assignee direct chain direct_model chain_model; do
    reset_record
    printf -v "$field" '%s' "$why"
    expect_refusal "a $field field that holds only an explanation" 2
done
# An explained label still has to be one that the earlier record owned.
reset_record
owns_nothing="$(explained_body)"
for fields in chain 'direct_displaced chain_displaced'; do
    reset_record
    earlier="$owns_nothing" assignee=no live_labels='[{"name":"claim:gpt"}]'
    for field in $fields; do printf -v "$field" '%s' "claim:gpt$why"; done
    expect_refusal "an explained label in $fields that the earlier record did not own" 2
done

echo "==> 17. a value without a comma keeps the result it had before #2505"
# Each line is a field of a labelled claim, the value put there, the exit code
# and the labels left. The results were recorded by running the script as it was
# before the change, so regenerate them only for an intended contract change.
cat >"$tmp/plain.expected" <<'EOF'
assignee [yes] exit 0, left: bug
assignee ["yes"] exit 0, left: bug
assignee [no] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
assignee [yes extra] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
assignee [ ] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct [claim:gpt] exit 0, left: bug
direct [`claim:gpt`] exit 0, left: bug
direct [claim:"gpt"] exit 0, left: bug
direct [n/a] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct [yes] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct [claim:gpt extra] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct [ ] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
chain [claim:gpt] exit 0, left: bug
chain [`claim:gpt`] exit 0, left: bug
chain [claim:"gpt"] exit 0, left: bug
chain [n/a] exit 0, left: claim:gpt bug
chain [yes] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
chain [claim:gpt extra] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
chain [ ] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct_model [claim:gpt:gpt-5] exit 0, left: bug
direct_model [`claim:gpt:gpt-5`] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct_model [claim:gpt:gp"t-5] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct_model [n/a] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct_model [yes] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct_model [claim:gpt:gpt-5 extra] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct_model [ ] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
chain_model [claim:gpt:gpt-5] exit 0, left: bug
chain_model [`claim:gpt:gpt-5`] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
chain_model [claim:gpt:gp"t-5] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
chain_model [n/a] exit 0, left: bug
chain_model [yes] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
chain_model [claim:gpt:gpt-5 extra] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
chain_model [ ] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct_displaced [none] exit 0, left: bug
direct_displaced [`none`] exit 0, left: bug
direct_displaced [claim:gpt] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
direct_displaced [ ] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
chain_displaced [none] exit 0, left: bug
chain_displaced [`none`] exit 0, left: bug
chain_displaced [claim:gpt] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
chain_displaced [ ] exit 2, left: claim:gpt claim:gpt:gpt-5 bug
EOF
# One background subshell per field, each with its own fixture directory.
plain_results() {
    local field="$1" value rc
    tmp="$tmp/plain.$field"
    mkdir "$tmp"
    issue_file="$tmp/issue" comments_file="$tmp/comments" timeline_file="$tmp/timeline"
    rc_log="$tmp/log" rc_comment="$tmp/comment"
    while IFS= read -r value; do
        labelled_record
        printf -v "$field" '%s' "$value"
        rc="$(run_explained)"
        printf '%s [%s] exit %s, left: %s\n' "$field" "$value" "$rc" \
            "$(jq -r '[.labels[].name] | join(" ")' "$issue_file")"
    done
}
plain_fields='assignee direct chain direct_model chain_model direct_displaced chain_displaced'
for field in $plain_fields; do
    case "$field" in
    assignee) values='yes "yes" no yes~extra ~' ;;
    *_model) values='claim:gpt:gpt-5 `claim:gpt:gpt-5` claim:gpt:gp"t-5 n/a yes claim:gpt:gpt-5~extra ~' ;;
    *_displaced) values='none `none` claim:gpt ~' ;;
    *) values='claim:gpt `claim:gpt` claim:"gpt" n/a yes claim:gpt~extra ~' ;;
    esac
    # "~" stands for a space, so that the list itself can split on spaces.
    tr ' ~' '\n ' <<<"$values" | plain_results "$field" >"$tmp/plain.$field.out" &
done
wait
for field in $plain_fields; do cat "$tmp/plain.$field.out"; done >"$tmp/plain.actual"
diff "$tmp/plain.expected" "$tmp/plain.actual" >&2 ||
    fail "a value without a comma changed its result (expected <, actual >)"

# The same holds for an earlier record of the chain, which only the proofs read.
for field in direct direct_displaced; do
    reset_record
    printf -v "$field" '%s' ' '
    blank_record="$(explained_body)"
    reset_record
    earlier="$blank_record"
    expect_label_less_release "a claim after an earlier record with a blank $field value"
done

echo "==> 18. --reconcile-merged needs every part of its evidence, and is off without the flag (#2510)"
rm_key="$(printf 'b%.0s' {1..64})"
# rm_fixture DIR — a merged PR of an organization repository that kept its claim
# label, and an issue that the automation already released.
rm_fixture() {
    mkdir -p "$1/prs"
    : >"$1/writes"
    jq -n '{state: "closed", stateReason: "COMPLETED", assignees: [], labels: [{name: "feature"}, {name: "blocked"}],
        closedByPullRequestsReferences: [{number: 171, repository: {name: "test-repo", owner: {login: "test-owner"}}}]}' \
        >"$1/issue.json"
    jq -n '{number: 171, state: "MERGED", isCrossRepository: false, headRefName: "fix/test",
        mergedAt: "2026-01-05T00:00:00Z", labels: [{name: "blocked"}, {name: "queue"}, {name: "claim:gpt"}]}' \
        >"$1/prs/171.json"
    jq -n '[[{event: "assigned", created_at: "2026-01-01T00:00:00Z", assignee: {login: "workerbot"}},
        {event: "unlabeled", created_at: "2026-01-05T00:00:18Z", label: {name: "claim:gpt"}},
        {event: "unassigned", created_at: "2026-01-05T00:00:19Z", assignee: {login: "workerbot"}}]]' \
        >"$1/timeline.json"
    jq -n --arg body "$(make_comment_body)" 'def at($t): {created_at: $t, updated_at: $t};
        [[{id: 1, user: {login: "workerbot"}, author_association: "MEMBER", body: $body} + at("2026-01-02T00:00:00Z"),
          {id: 2, user: {login: "github-actions[bot]"}, author_association: "NONE",
           body: "Claim released — any wording."} + at("2026-01-05T00:00:20Z")]]' >"$1/comments.json"
}
# rm_run DIR RC TEXT [FLAG...] — compare the exit code and find TEXT in stderr.
rm_run() {
    local dir="$1" want="$2" text="$3" rc=0
    shift 3
    env PATH="$stub:$PATH" RC_ISSUE_FILE="$dir/issue.json" RC_COMMENTS_FILE="$dir/comments.json" \
        RC_TIMELINE_FILE="$dir/timeline.json" RC_PR_DIR="$dir/prs" RC_LOG="$dir/writes" \
        "$script" --repo test-owner/test-repo --issue 1 --reason "test; key=$rm_key" --branch fix/test \
        --pr 171 --idempotency-key "$rm_key" "$@" >"$dir/out" 2>"$dir/err" || rc=$?
    [ "$rc" = "$want" ] || fail "$dir: expected exit $want, got $rc: $(cat "$dir/err")"
    grep -Fq -- "$text" "$dir/err" || fail "$dir: stderr must say '$text': $(cat "$dir/err")"
}
rm_clean() { # DIR — the case wrote nothing
    [ ! -s "$1/writes" ] || fail "$1: a refusal must write nothing: $(cat "$1/writes")"
}
# rm_refuses TEXT [FILE FILTER]... — change the fixture, then expect a refusal.
rm_refuses() {
    local dir="$case_dir" text="$1"
    shift
    rm_fixture "$dir"
    while [ "$#" -gt 0 ]; do
        jq --arg key "$rm_key" "$2" "$dir/$1.json" >"$dir/next"
        mv "$dir/next" "$dir/$1.json"
        shift 2
    done
    rm_run "$dir" 3 "$text" --reconcile-merged
    rm_clean "$dir"
}
rm_proves() {
    local dir="$case_dir"
    rm_fixture "$dir"
    rm_run "$dir" 0 "" --reconcile-merged
    [ "$(cat "$dir/writes")" = "gh pr edit 171 --repo test-owner/test-repo --remove-label claim:gpt" ] ||
        fail "the only write is the recorded label on the named PR: $(cat "$dir/writes")"
    [ "$(cat "$dir/out")" = "RELEASE-VERIFIED 1:2:closed" ] || fail "unexpected proof line: $(cat "$dir/out")"
    : >"$dir/writes"
    rm_run "$dir" 0 "" --reconcile-merged
    rm_run "$dir" 0 "" --reconcile-merged --expect 1:2:closed
    rm_run "$dir" 3 "expected the released claim 1:9:closed" --reconcile-merged --expect 1:9:closed
    rm_clean "$dir"
}
# A dry run and a read without labels prove nothing, so neither prints a proof.
rm_no_false_proof() {
    local dir="$case_dir"
    rm_fixture "$dir"
    rm_run "$dir" 0 "DRY-RUN: gh pr edit 171" --reconcile-merged --dry-run
    [ ! -s "$dir/out" ] || fail "a dry run must not print a proof: $(cat "$dir/out")"
    rm_clean "$dir"
    RC_PR_NULL_LABELS=1 rm_run "$dir" 4 "not proven after the claim label write on PR #171" --reconcile-merged
    [ ! -s "$dir/out" ] || fail "unreadable labels must not print a proof: $(cat "$dir/out")"
}
# The issue is reopened right after the claim label came off: the last read has
# to prove as much as the first one.
rm_reopened_after_write() {
    local dir="$case_dir"
    rm_fixture "$dir"
    RC_REOPEN_AFTER_EDIT=1 rm_run "$dir" 4 "it is no longer a merged PR that closes the completed issue" --reconcile-merged
    [ ! -s "$dir/out" ] || fail "a reopened issue must not get a proof line: $(cat "$dir/out")"
    [ "$(wc -l <"$dir/writes" | tr -d ' ')" = 1 ] || fail "only the label write was made: $(cat "$dir/writes")"
}
# --expect never writes, not even for a claim that was never released.
rm_expect_live_claim() {
    local dir="$case_dir"
    rm_fixture "$dir"
    jq '.[0] |= .[:1]' "$dir/comments.json" >"$dir/next"
    mv "$dir/next" "$dir/comments.json"
    jq '.[0] |= .[:1]' "$dir/timeline.json" >"$dir/next"
    mv "$dir/next" "$dir/timeline.json"
    jq '.assignees = [{login: "workerbot"}] | .labels += [{name: "claim:gpt"}]' "$dir/issue.json" >"$dir/next"
    mv "$dir/next" "$dir/issue.json"
    rm_run "$dir" 3 "no release follows claim 1" --reconcile-merged --expect 1:none:closed
    rm_clean "$dir"
}
# --expect proves everything again where the plain handoff proof would do: here
# the owner made the claim and the release, and the release is edited afterwards.
rm_expect_full_evidence() {
    local dir="$case_dir"
    rm_fixture "$dir"
    jq --arg key "$rm_key" '.[0][0].user.login = "test-owner" | .[0][0].author_association = "OWNER"
        | .[0][0].body |= sub("chain: workerbot"; "chain: test-owner")
        | .[0][1] += {user: {login: "test-owner"}, author_association: "OWNER", body: ("Claim released — key=" + $key + ".")}' \
        "$dir/comments.json" >"$dir/next"
    mv "$dir/next" "$dir/comments.json"
    jq '.labels |= map(select(.name != "claim:gpt"))' "$dir/prs/171.json" >"$dir/next"
    mv "$dir/next" "$dir/prs/171.json"
    rm_run "$dir" 0 "previous branch release verified" --reconcile-merged
    grep -Fxq "RELEASE-VERIFIED 1:2:closed" "$dir/out" || fail "the first proof must be printed: $(cat "$dir/out")"
    rm_run "$dir" 0 "" --reconcile-merged --expect 1:2:closed
    jq '.[0][1].updated_at = "2026-01-06T00:00:00Z"' "$dir/comments.json" >"$dir/next"
    mv "$dir/next" "$dir/comments.json"
    rm_run "$dir" 3 "a release comment was edited" --reconcile-merged --expect 1:2:closed
    # Without --expect the plain proof still succeeds, but proves nothing more.
    rm_run "$dir" 0 "previous branch release verified" --reconcile-merged
    [ ! -s "$dir/out" ] || fail "an edited release must not get a proof line: $(cat "$dir/out")"
    rm_clean "$dir"
}
# rm_release_ends_chain BY SECOND TEXT — a release by the author of the claim
# before it ends the chain, whatever key it carries: a later claim that inherits
# the label across it has no provenance, as after a release by the automation.
# BY released claim 1 with TEXT, and SECOND made claim 2.
rm_release_ends_chain() {
    local dir="$case_dir"
    rm_fixture "$dir"
    jq --arg by "$1" --arg second "$2" --arg text "$3" '.[0] |= [.[0],
        (.[1] + {id: 5, user: {login: $by}, body: ("Claim released — " + $text),
            created_at: "2026-01-03T00:00:00Z", updated_at: "2026-01-03T00:00:00Z"}),
        (.[0] + {id: 6, user: {login: $second}, created_at: "2026-01-04T00:00:05Z", updated_at: "2026-01-04T00:00:05Z"}
            | .body |= (sub("label added by this claim: claim:gpt"; "label added by this claim: no")
                | sub("chain: workerbot"; "chain: " + $second))), .[1]]' \
        "$dir/comments.json" >"$dir/next"
    mv "$dir/next" "$dir/comments.json"
    jq --arg second "$2" '.[0] |= [.[0], (.[2] | .created_at = "2026-01-03T00:00:00Z"),
        (.[0] | .created_at = "2026-01-04T00:00:00Z" | .assignee.login = $second), .[1],
        (.[2] | .assignee.login = $second)]' "$dir/timeline.json" >"$dir/next"
    mv "$dir/next" "$dir/timeline.json"
    rm_run "$dir" 2 "inherited label targets lack unambiguous predecessor provenance" --reconcile-merged
    rm_clean "$dir"
}
# A longer key that starts with the digest is somebody else's: such a comment is
# no release, so the run is the ordinary one, as it is without the flag.
rm_whole_key() {
    local dir="$case_dir"
    rm_fixture "$dir"
    jq --arg key "$rm_key" '.[0][1] += {user: {login: "workerbot"}, body: ("Claim released — key=" + $key + "ffff;")}' \
        "$dir/comments.json" >"$dir/next"
    mv "$dir/next" "$dir/comments.json"
    rm_run "$dir" 0 "" --reconcile-merged --dry-run
    grep -Fq "gh issue comment 1" "$dir/out" || fail "a longer key must not count as a release: $(cat "$dir/out")"
    rm_run "$dir" 3 "no release follows claim 1" --reconcile-merged --expect 1:2:closed
    rm_clean "$dir"
}
rm_off_without_flag() {
    local dir="$case_dir"
    rm_fixture "$dir"
    rm_run "$dir" 3 "claim was superseded but this handoff release cannot be proven complete"
    [ ! -s "$dir/out" ] || fail "without the flag there is no proof line: $(cat "$dir/out")"
    rm_run "$dir" 2 "requires --reconcile-merged" --expect 1:2:closed
    # The claimant's own keyed release stays untrusted here without the flag.
    jq --arg key "$rm_key" '.[0][1] += {user: {login: "workerbot"}, body: ("Claim released — key=" + $key)}' \
        "$dir/comments.json" >"$dir/next"
    mv "$dir/next" "$dir/comments.json"
    rm_clean "$dir"
    rm_run "$dir" 0 "DRY-RUN: gh pr edit 171" --dry-run
    grep -Fq "gh issue comment 1" "$dir/out" || fail "without the flag that claim still reads as unreleased"
    rm_run "$dir" 0 "" --reconcile-merged
    [ "$(wc -l <"$dir/writes" | tr -d ' ')" = 1 ] || fail "with the flag it is a release: $(cat "$dir/writes")"
}
rm_mirror_came_back() {
    local dir="$case_dir"
    rm_fixture "$dir"
    rm_run "$dir" 3 "a claim label came back on the PR" --reconcile-merged --expect 1:2:closed
    rm_clean "$dir"
}
rm_unreadable() {
    local dir="$case_dir"
    rm_fixture "$dir"
    RC_PR_VIEW_FAIL=1 rm_run "$dir" 2 "could not read the issue and PR #171" --reconcile-merged
    rm_clean "$dir"
}

rm_pids=()
rm_case() {
    local dir="$tmp/rm-${#rm_pids[@]}"
    mkdir -p "$dir"
    (
        trap - EXIT
        case_dir="$dir"
        "$@"
    ) >"$dir/log" 2>&1 &
    rm_pids+=("$!")
}
rm_case rm_proves
rm_case rm_off_without_flag
rm_case rm_mirror_came_back
rm_case rm_unreadable
rm_case rm_no_false_proof
rm_case rm_reopened_after_write
rm_case rm_expect_live_claim
rm_case rm_expect_full_evidence
rm_case rm_release_ends_chain 'github-actions[bot]' workerbot "any wording."
for second in workerbot other; do
    rm_case rm_release_ends_chain workerbot "$second" "key=$rm_key;"
    rm_case rm_release_ends_chain workerbot "$second" "key=${rm_key//b/c}; for another branch"
    rm_case rm_release_ends_chain workerbot "$second" "by hand, without a key."
done
rm_case rm_whole_key
# Not a merged PR that closes the completed issue: the mode is off, the old refusal stays.
old_refusal="claim was superseded but this handoff release cannot be proven complete"
rm_case rm_refuses "$old_refusal" issue '.stateReason = "NOT_PLANNED"'
rm_case rm_refuses "$old_refusal" issue 'del(.stateReason)'
rm_case rm_refuses "$old_refusal" issue '.state = "open"'
rm_case rm_refuses "$old_refusal" issue '.closedByPullRequestsReferences = []'
rm_case rm_refuses "$old_refusal" issue '.closedByPullRequestsReferences[0].repository.name = "other"'
rm_case rm_refuses "$old_refusal" prs/171 '.state = "CLOSED" | .mergedAt = null'
rm_case rm_refuses "a claim label is live on the issue" issue '.labels += [{name: "claim:gpt"}]' timeline '.[0] |= .[:1]'
rm_case rm_refuses "an assignee of the claim is still assigned" issue '.assignees = [{login: "workerbot"}]' timeline '.[0] |= .[:1]'
rm_case rm_refuses "the PR is not from this repository" prs/171 '.isCrossRepository = true'
rm_case rm_refuses "the PR has another head branch" prs/171 '.headRefName = "fix/other"'
rm_case rm_refuses "claim of record is for branch" comments '.[0][0].body |= sub("fix/test"; "fix/other")'
rm_case rm_refuses "it belongs to newer work" comments '.[0] += [.[0][0] + {id: 3, created_at: "2026-01-06T00:00:00Z", updated_at: "2026-01-06T00:00:00Z"}]' \
    timeline '.[0] += [{event: "assigned", created_at: "2026-01-05T12:00:00Z", assignee: {login: "workerbot"}}]'
rm_case rm_refuses "the claim does not predate the merge" comments '.[0][0].updated_at = "2026-01-05T00:00:10Z"'
rm_case rm_refuses "a release comment was edited" comments '.[0][1].updated_at = "2026-01-06T00:00:00Z"'
rm_case rm_refuses "no release by the automation after the merge" comments '.[0][1] += {created_at: "2026-01-04T00:00:00Z", updated_at: "2026-01-04T00:00:00Z"}'
rm_case rm_refuses "no release by the automation after the merge" \
    comments '.[0][1] += {user: {login: "test-owner"}, author_association: "OWNER", body: ("Claim released — key=" + $key)}'
rm_case rm_refuses "carries a claim label the record does not name" prs/171 '.labels += [{name: "claim:claude"}]'
rm_case rm_refuses "carries a claim label the record does not name" comments '.[0][0].body |= (sub("claim: claim:gpt"; "claim: yes") | split("\n") | map(select(contains("owned by this claim chain") or contains("displaced by this claim chain") | not)) | join("\n"))'
for i in "${!rm_pids[@]}"; do
    wait "${rm_pids[$i]}" || fail "reconcile case $i: $(cat "$tmp/rm-$i/log")"
done

echo "ALL PASS"
