#!/usr/bin/env bash
# Offline filing tests, including the real metadata checker with stubbed network.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
tmp="$(cd "$tmp" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/skills/track-work/assets" "$tmp/skills/triage/assets" \
    "$tmp/skills/label-registry-support/assets" "$tmp/bin" "$tmp/subdirectory"
cp ai/skills/universal/label-registry-support/assets/label-registry.sh \
    "$tmp/skills/label-registry-support/assets/"
printf '# top-level fixture policy\n' >"$tmp/.devflow.toml"
printf '# incorrect subdirectory policy\n' >"$tmp/subdirectory/.devflow.toml"
cp ai/skills/universal/track-work/assets/file-review-finding.sh \
    ai/skills/universal/track-work/assets/github-remote.sh \
    ai/skills/universal/track-work/assets/parse-issue-markdown.sh \
    ai/skills/universal/track-work/assets/parse-issue-markdown.awk "$tmp/skills/track-work/assets/"
real_checker="$PWD/ai/skills/universal/track-work/assets/check-issue-metadata.sh"
real_receipt="$PWD/ai/skills/universal/track-work/assets/verify-issue-receipt.sh"
real_cat="$(command -v cat)"
git -C "$tmp" init -q
git -C "$tmp" remote add origin https://github.com/owner/repo.git
cp label-registry.json "$tmp/label-registry.json"
script="$tmp/skills/track-work/assets/file-review-finding.sh"
fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}
cat >"$tmp/skills/track-work/assets/check-issue-metadata.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'preflight %s\n' "$*" >>"$FR_CALLS"
printf 'preflight-cwd %s\n' "$PWD" >>"$FR_CALLS"
[ "${FR_SCENARIO:-}" != preflight-fail ] || exit 1
case "$*" in *--agent-authored*) ;; *) exit 9 ;; esac
args=("$@")
while [ "$#" -gt 0 ]; do
    if [ "$1" = --body-file ]; then cp "$2" "$FR_BODY"; fi
    shift
done
if [ "${FR_REAL_PREFLIGHT:-0}" = 1 ]; then
    exec "$FR_REAL_CHECKER" "${args[@]}"
fi
STUB
cat >"$tmp/skills/track-work/assets/verify-issue-receipt.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'receipt %s\n' "$*" >>"$FR_CALLS"
printf 'receipt-cwd %s\n' "$PWD" >>"$FR_CALLS"
if [ "$FR_SCENARIO" = subdirectory ]; then [ "$PWD" = "$FR_ROOT" ] || exit 9; fi
[ "${FR_SCENARIO:-}" != receipt-fail ] || exit 1
if [ "${FR_REAL_RECEIPT:-0}" = 1 ]; then
    exec "$FR_REAL_RECEIPT_CHECKER" "$@"
fi
STUB
cat >"$tmp/skills/triage/assets/triage-apply.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'triage %s\n' "$*" >>"$FR_CALLS"
printf 'triage-cwd %s\n' "$PWD" >>"$FR_CALLS"
if [ "$FR_SCENARIO" = subdirectory ]; then
    [ "$PWD" = "$FR_ROOT" ] || exit 9
    grep -Fxq '# top-level fixture policy' .devflow.toml || exit 9
    printf 'triage-policy top-level\n' >>"$FR_CALLS"
fi
if [ "$1" = work-types ]; then
    printf '%s\n' task bug
    exit 0
fi
if [ "$1" = native-type ]; then
    [ "$FR_SCENARIO" != wrong-type ] || FR_ISSUE_TYPE=Bug
    printf '{"state":"set","name":"%s"}\n' "$FR_ISSUE_TYPE"
    exit 0
fi
[ "${TRIAGE_EXECUTE:-}" = 1 ] || exit 9
[ "${FR_SCENARIO:-}" != triage-fail ] || exit 1
if [[ "$*" == *--reconcile* ]]; then
    [ "$FR_SCENARIO" != reconcile-fail ] || exit 1
    touch "$FR_ROOT/reconciled"
    exit 0
fi
priority=""
while [ "$#" -gt 0 ]; do
    case "$1" in
    --priority-ai) priority="$2" ;;
    --priority) exit 9 ;;
    esac
    shift
done
[ -n "$priority" ] || exit 9
printf '%s\n' "$priority" >"$FR_PRIORITY"
if [ "$FR_OWNER" = organization ]; then
    printf 'storage field:Priority (AI)=%s\n' "$priority" >>"$FR_CALLS"
else
    printf 'storage label:priority-ai:%s\n' "$priority" >>"$FR_CALLS"
fi
STUB
cat >"$tmp/bin/cat" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "$FR_SCENARIO" = snapshot-change ] && [ "$#" -eq 1 ] && [ "$1" = "$FR_DRAFT" ]; then
    "$FR_REAL_CAT" "$@"
    printf '\n## Provenance\n\nSource changed after the snapshot.\n' >>"$FR_DRAFT"
else
    exec "$FR_REAL_CAT" "$@"
fi
STUB
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'gh %s\n' "$*" >>"$FR_CALLS"
printf 'gh-host %s\n' "${GH_HOST-unset}" >>"$FR_CALLS"
case "$1 $2" in
'api repos/owner/repo')
    if [ "$FR_OWNER" = personal ]; then echo User; else echo Organization; fi
    ;;
'api repos/owner/repo/contents/') echo '[]' ;;
'api orgs/owner/issue-types') printf '%s\n' Bug Task Feature ;;
'label list')
    printf '%s\n' bug area:skills layer:logic domain:agent-workflow ai-generated needs-triage \
        impact:medium risk:low complexity:s priority-ai:p0 priority-ai:p1 priority-ai:p2 priority-ai:p3 tier:standard \
        umbrella task
    ;;
'issue list')
    # Search still lists a closed duplicate missing from the open connection.
    if [ "$FR_SCENARIO" = closed-search-hit ]; then
        jq '. + [.[0] | .number = 8 | .state = "CLOSED"]' "$FR_COLLECTORS"
    else
        echo '[]'
    fi
    ;;
'issue create')
    [ "${FR_SCENARIO:-}" != create-fail ] || exit 7
    if [[ "$*" == *'--label umbrella'* ]]; then
        [[ "$*" == *'--label needs-triage'* ]] || exit 8
        jq -n --rawfile b "$FR_BODY" '[{number:42,title:"(P3): Polish open findings in skills",
            body:$b, state:"OPEN",labels:[("umbrella","task","area:skills","needs-triage") | {name:.}]}]' >"$FR_ROOT/new.json"
    fi
    printf '%s\n' 'https://github.com/owner/repo/issues/42'
    ;;
'api --paginate')
    [[ "$*" == *'/comments' ]] || exit 9
    if [ "$FR_SCENARIO" = pointer-present ]; then
        echo '[[{"body":"Please merge the findings here into owner/repo#7 manually. New findings go there."}]]'
    else
        echo '[[]]'
    fi
    ;;
'issue comment') [ "$FR_SCENARIO" != pointer-fail ] || exit 9 ;;
'issue edit')
    case "$*" in
    *--add-label\ needs-triage) ;;
    *--body-file\ *)
        [ "$FR_SCENARIO" != edit-fail ] || exit 1
        # edit-lost models a concurrent last-write-wins edit dropping ours.
        if [[ "$FR_SCENARIO" != *edit-lost ]]; then "$FR_REAL_CAT" "${@: -1}" >"$FR_COLLECTOR_BODY"; fi
        ;;
    *) exit 9 ;;
    esac
    ;;
'issue view')
    if [[ "$*" == *'-q .labels[].name'* ]]; then
        printf '%s\n' task umbrella area:skills layer:logic domain:agent-workflow impact:medium \
            risk:low complexity:s "${FR_MARKER:-needs-triage}" tier:standard priority-ai:p3
        exit 0
    fi
    if [ "$3" = 42 ] && [[ "$*" == *'--json state'* ]]; then
        jq --argjson done "$([ -f "$FR_ROOT/reconciled" ] && echo true || echo false)" '.[0] |
            if $done then .labels |= map(select(.name != "needs-triage")) else . end' "$FR_ROOT/new.json"
        exit 0
    fi
    if [ "$3" != 7 ] && [[ "$*" == *'--json state,title,labels,body'* ]]; then
        jq --argjson n "$3" '.[] | select(.number == $n) | .state = "OPEN"' "$FR_COLLECTORS"
        exit 0
    fi
    if [[ "$*" == *'--json state,title,labels,body'* ]]; then
        # body-race edits the collector once, between the first read and the
        # pre-edit re-read; body-churn edits it before every later read.
        views="$(grep -c '^gh issue view .*state,title,labels,body' "$FR_CALLS")"
        if { [ "$FR_SCENARIO" = body-race ] && [ "$views" = 2 ]; } ||
            { [ "$FR_SCENARIO" = body-churn ] && [ "$views" -ge 2 ]; }; then
            RACE="- [ ] [CI] \`docs/race$views.md\` — raced (from https://github.com/owner/repo/pull/11)" awk '
              { print } index($0, "- [ ] [CI] `scripts/x.sh:3`") == 1 { print ENVIRON["RACE"] }
            ' "$FR_COLLECTOR_BODY" >"$FR_COLLECTOR_BODY.race"
            mv "$FR_COLLECTOR_BODY.race" "$FR_COLLECTOR_BODY"
        fi
        # GitHub may return CRLF bodies; the helper must normalize them.
        while IFS= read -r body_line || [ -n "$body_line" ]; do
            printf '%s\r\n' "$body_line"
        done <"$FR_COLLECTOR_BODY" >"$FR_COLLECTOR_BODY.crlf"
        jq --rawfile b "$FR_COLLECTOR_BODY.crlf" --arg scenario "$FR_SCENARIO" --argjson views "$views" '
            .[0] | {state: "OPEN", title, labels, body: $b} |
            if $scenario == "wrong-type" then .labels |= map(select(.name != "task"))
            elif $scenario == "timeout" then .labels += [{name:"Needs-Triage"}]
            else . end' "$FR_COLLECTORS"
        exit 0
    fi
    [ "${FR_SCENARIO:-}" != read-fail ] || exit 1
    priority="$(cat "$FR_PRIORITY")"
    if [ "${FR_SCENARIO:-}" = wrong-priority ]; then priority=p4; fi
    labels='["area:skills","layer:logic","domain:agent-workflow","ai-generated","tier:standard","umbrella"]'
    if [ -s "$FR_ROOT/new.json" ] && [ ! -f "$FR_ROOT/reconciled" ]; then
        labels="$(jq '. + ["needs-triage"]' <<<"$labels")"
    fi
    case "$FR_SCENARIO" in
    pinned-only) labels="$(jq 'map(select(. != "tier:standard")) + ["tier:pinned"]' <<<"$labels")" ;;
    pinned-with-value) labels="$(jq '. + ["tier:pinned"]' <<<"$labels")" ;;
    retired-tier) labels="$(jq 'map(select(. != "tier:standard")) + ["tier:adaptive"]' <<<"$labels")" ;;
    unknown-tier) labels="$(jq 'map(select(. != "tier:standard")) + ["tier:unknown"]' <<<"$labels")" ;;
    inapplicable) labels="$(jq 'map(select(. != "area:skills")) + ["needs-triage"]' <<<"$labels")" ;;
    esac
    if [ "$FR_OWNER" = personal ]; then
        labels="$(jq '. + ["bug","task","impact:medium","risk:low","complexity:s"]' <<<"$labels")"
        labels="$(jq --arg p "priority-ai:$priority" '. + [$p]' <<<"$labels")"
    fi
    jq '{labels: map({name:.})}' <<<"$labels"
    ;;
'api graphql')
    if [[ "$*" == *'issues(first:'* ]]; then
        [[ "$*" == *'--paginate --slurp'* && "$*" == *'states:OPEN, labels:["umbrella"]'* ]] || exit 9
        [[ "$*" == *'labels(first:100) { nodes { name } pageInfo { hasNextPage } }'* ]] || exit 9
        if [ "$FR_SCENARIO" = list-garbage ]; then echo 'not json'; exit 0; fi
        if [ "$FR_SCENARIO" = graph-fail ]; then echo '[{"data":{"repository":null}}]'; exit 0; fi
        jq -ns --arg scenario "$FR_SCENARIO" --slurpfile old "$FR_COLLECTORS" --slurpfile new "$FR_ROOT/new.json" '
            def page($more; $nodes): {data:{repository:{issues:{pageInfo:{hasNextPage:$more},
                nodes:($nodes | map(.labels = {nodes:.labels,pageInfo:{hasNextPage:false}}))}}}};
            (if ($scenario|startswith("race-")) and ($new|length)==0 then [] else $old[0] end) as $existing |
            [page(true; []),page(false; $existing + ($new[0] // []))]'
        exit 0
    fi
    if [[ "$*" == *'issueFields(first:'* ]]; then
        printf '%s\n' '[{"id":"FI","name":"Impact","options":[{"id":"I1","name":"medium"}]},{"id":"FR","name":"Risk","options":[{"id":"R1","name":"low"}]},{"id":"FC","name":"Complexity","options":[{"id":"C1","name":"s"}]}]'
        exit 0
    fi
    priority="$(cat "$FR_PRIORITY")"
    if [ "${FR_SCENARIO:-}" = wrong-priority ]; then priority=p4; fi
    jq -n --arg p "$priority" '{data:{repository:{issue:{issueFieldValues:{
      pageInfo:{hasNextPage:false},nodes:[
        {field:{name:"Impact"},name:"Medium"},{field:{name:"Risk"},name:"Low"},
        {field:{name:"Complexity"},name:"S"},{field:{name:"Priority (AI)"},name:$p}]}}}}}' |
        if [ "${FR_SCENARIO:-}" = unsupported-node ]; then
            jq '.data.repository.issue.issueFieldValues.nodes += [{}, {field:{name:"Text field"},name:null}]'
        else cat; fi
    ;;
*) exit 9 ;;
esac
STUB
chmod +x "$tmp/bin/gh" "$tmp/bin/cat" "$tmp/skills/track-work/assets/"*.sh "$tmp/skills/triage/assets/triage-apply.sh"
cat >"$tmp/draft.md" <<'BODY'
## Problem

Retain the defect and its design constraints.

```markdown
## Provenance
```

## Acceptance criteria

- [ ] [CI] The regression has a verified follow-up
BODY
cp "$tmp/draft.md" "$tmp/base-draft.md"
echo '[]' >"$tmp/collectors.json"
: >"$tmp/collector.md"

run_helper() {
    local rc=0 type_args=() classification_args=(--label "${area_label:-area:skills}") body_args=(--body-file "$tmp/draft.md")
    : >"$tmp/calls"
    : >"$tmp/priority"
    : >"$tmp/new.json"
    rm -f "$tmp/reconciled"
    local work=bug
    # A P3 collector takes the task work type; p3_type=bug builds its refusal.
    [ "$adjudicated" != P3 ] || work="${p3_type:-task}"
    if [ "$owner" = personal ]; then type_args=(--work-type-label "$work"); else
        work="$(printf '%s' "${work:0:1}" | tr '[:lower:]' '[:upper:]')${work:1}"
        type_args=(--issue-type "$work")
    fi
    # A P3 is collected from --file; p3_file= and p3_body=1 build refusal cases.
    if [ "$adjudicated" = P3 ]; then
        body_args=()
        [ -z "${p3_file-scripts/x.sh:3}" ] || body_args+=(--file "${p3_file-scripts/x.sh:3}")
        [ "${p3_body:-0}" = 0 ] || body_args+=(--body-file "$tmp/draft.md")
    fi
    [ "$scenario" != inapplicable ] || classification_args=()
    (
        if [ "${triage_authorization:-set}" = unset ]; then
            unset TRIAGE_EXECUTE
        else
            export TRIAGE_EXECUTE=1
        fi
        env PATH="$tmp/bin:$PATH" FR_OWNER="$owner" FR_SCENARIO="$scenario" \
            FR_CALLS="$tmp/calls" FR_BODY="$tmp/body" FR_PRIORITY="$tmp/priority" FR_ROOT="$tmp" \
            FR_REAL_PREFLIGHT="${real_preflight:-0}" FR_REAL_CHECKER="$real_checker" \
            FR_REAL_RECEIPT="${use_real_receipt:-0}" FR_REAL_RECEIPT_CHECKER="$real_receipt" \
            FR_REAL_CAT="$real_cat" FR_DRAFT="$tmp/draft.md" \
            FR_COLLECTORS="$tmp/collectors.json" FR_COLLECTOR_BODY="$tmp/collector.md" FR_ISSUE_TYPE="$work" \
            "$script" --repo owner/repo --repo-root "$tmp" --owner-type "$owner" \
            --title '(review): Preserve the finding' "${body_args[@]+"${body_args[@]}"}" \
            --source-pr https://github.com/owner/repo/pull/10 --reviewer 'Codex cloud review' \
            --reviewer-priority "$badge" --adjudicated-priority "$adjudicated" \
            --impact medium --risk low --complexity s "${type_args[@]}" \
            "${classification_args[@]+"${classification_args[@]}"}" --label layer:logic --label domain:agent-workflow --label ai-generated \
            "$@"
    ) >"$tmp/out" 2>"$tmp/err" || rc=$?
    printf '%s\n' "$rc"
}
scenario=normal
# P0-P2 file one standalone issue each, unchanged by the P3 collector.
for owner in personal organization; do
    for badge in P0 P1 P2; do
        adjudicated="$badge"
        expected="$(printf '%s' "$adjudicated" | tr '[:upper:]' '[:lower:]')"
        [ "$(run_helper)" = 0 ] || fail "$owner $badge: $(cat "$tmp/err")"
        [ "$(cat "$tmp/out")" = 42 ] || fail 'stdout must contain only issue number'
        grep -q -- "--priority-ai $expected --execute" "$tmp/calls" || fail "wrong mapping for $badge"
        if [ "$owner" = personal ]; then
            grep -Fq "storage label:priority-ai:$expected" "$tmp/calls" || fail 'personal priority is a label'
            grep -q -- '--label impact:medium --label risk:low --label complexity:s' "$tmp/calls" || fail 'personal ratings missing at creation'
        else
            grep -Fq "storage field:Priority (AI)=$expected" "$tmp/calls" || fail 'org priority is a field'
            grep -q -- '--type Bug' "$tmp/calls" || fail 'native type missing at creation'
            ! grep -q -- '--label impact:' "$tmp/calls" || fail 'org ratings must not be labels'
        fi
        grep -Fq 'Source PR: https://github.com/owner/repo/pull/10' "$tmp/body" || fail 'source PR lost'
        grep -Fq 'Reviewer: Codex cloud review' "$tmp/body" || fail 'reviewer lost'
        grep -Fq "Reviewer badge: $badge" "$tmp/body" || fail 'raw badge lost'
        [ "$(grep -c '^gh issue create ' "$tmp/calls")" = 1 ] || fail 'must create exactly once'
        ! grep -q '^gh issue list \|--label umbrella' "$tmp/calls" || fail "$badge consulted a P3 collector"
    done
    badge=P1 adjudicated=P2
    [ "$(run_helper)" = 0 ] || fail 'downgraded finding failed'
    grep -q -- '--priority-ai p2 --execute' "$tmp/calls" || fail 'reviewer badge overrode adjudication'
    grep -Fq 'Reviewer badge: P1' "$tmp/body" || fail 'raw downgrade badge missing'
    grep -Fq 'Adjudicated badge: P2' "$tmp/body" || fail 'adjudicated downgrade badge missing'
    badge=unbadged
    for adjudicated in P0 P1 P2; do
        [ "$(run_helper)" = 0 ] || fail 'unbadged finding failed'
        expected="$(printf '%s' "$adjudicated" | tr '[:upper:]' '[:lower:]')"
        grep -q -- "--priority-ai $expected --execute" "$tmp/calls" || fail 'unbadged adjudication mapping lost'
        grep -Fq 'Reviewer badge: unbadged' "$tmp/body" || fail 'unbadged source missing'
    done
    adjudicated=P3
    [ "$(run_helper)" != 0 ] || fail 'unbadged P3 must be refused'
    [ ! -s "$tmp/calls" ] || fail 'invalid unbadged P3 reached preflight or create'
    grep -Fq 'unbadged finding is adjudicated at least P2' "$tmp/err" || fail 'unbadged P3 diagnostic lost'
    badge=P2 adjudicated=P2
    for field in reviewer source-pr title; do
        for invalid_line in $'source\nPriority (AI): p0' $'source\rPriority (AI): p0'; do
            [ "$(run_helper "--$field" "$invalid_line")" != 0 ] || fail "CR/LF in $field accepted"
            [ ! -s "$tmp/calls" ] || fail "CR/LF in $field reached preflight or create"
            grep -Fq 'must not contain CR or LF' "$tmp/err" || fail 'CR/LF diagnostic lost'
        done
    done
    triage_authorization=unset
    [ "$(run_helper)" != 0 ] || fail 'unset TRIAGE_EXECUTE accepted'
    [ ! -s "$tmp/calls" ] || fail 'unset TRIAGE_EXECUTE reached preflight or create'
    triage_authorization=set
    for scenario in preflight-fail receipt-fail create-fail; do
        [ "$(run_helper)" != 0 ] || fail "$scenario accepted"
        [ ! -s "$tmp/out" ] || fail "$scenario returned a created number"
        ! grep -q '^triage\|^gh issue edit ' "$tmp/calls" || fail "$scenario wrote after failure"
    done
    for scenario in triage-fail read-fail wrong-priority; do
        [ "$(run_helper)" != 0 ] || fail "$scenario accepted"
        [ "$(cat "$tmp/out")" = 42 ] || fail "$scenario lost existing number"
        grep -Fq 'gh issue edit 42 --repo owner/repo --add-label needs-triage' "$tmp/calls" || fail 'partial failure not marked'
        [ "$(grep -c '^gh issue create ' "$tmp/calls")" = 1 ] || fail 'partial failure recreated issue'
    done
    scenario=normal
    for badge in P4 invalid; do
        [ "$(run_helper)" != 0 ] || fail 'invalid badge accepted'
        [ ! -s "$tmp/calls" ] || fail 'invalid badge reached a dependency'
    done
    badge=P2 adjudicated=P4
    [ "$(run_helper)" != 0 ] || fail 'p4 adjudication accepted'
    [ ! -s "$tmp/calls" ] || fail 'invalid adjudication reached a dependency'
done
# P3: one line on the area's collector, created through the real metadata
# checker when none is open, appended once through the same preflight and
# exact-argv receipt, a polish issue reported past N, fenced text ignored.
p3_line() {
    printf -- '- [%s] [CI] `%s` — (review): Preserve the finding (from https://github.com/owner/repo/pull/10)\n' "$1" "$2"
}
open_collectors() {
    jq -n --rawfile b "$tmp/collector.md" --arg t "${1:-(P3): Polish open findings in skills}" --arg extra "${2:-}" \
        '[{number: 7, title: $t, body: $b,
           labels: [("umbrella", "area:skills", "task", $extra) | select(. != "") | {name: .}]}]' \
        >"$tmp/collectors.json"
}
# Portable in-place rewrite (no sed -i): rewrite FILE AWK-PROGRAM.
rewrite() {
    awk "$2" "$1" >"$1.next"
    mv "$1.next" "$1"
}
fence_after() {
    # Wrap ARG2 in a text fence and place it after the line equal to ARG1.
    rewrite "$tmp/collector.md" "{ print } \$0 == \"$1\" { print \"\"; print \"\`\`\`text\"; print \"$2\"; print \"\`\`\`\" }"
}
open_lines() {
    awk '/^- \[ \] \[CI\] /' "$tmp/collector.md" | wc -l | tr -d ' '
}
mismatch="$tmp/mismatch"
git init -q "$mismatch"
git -C "$mismatch" remote add origin https://github.com/someone/else.git
badge=P2 adjudicated=P3 scenario=normal
# Run the real triage planner on the same complete, marked issue in both phases.
for phase in hold release mixed-case; do
    args=(--priority-ai p3 --defer-triage-removal)
    [ "$phase" = hold ] || args=(--reconcile)
    marker=needs-triage
    [ "$phase" != mixed-case ] || marker=Needs-Triage
    env PATH="$tmp/bin:$PATH" FR_OWNER=personal FR_CALLS="$tmp/calls" FR_MARKER="$marker" \
        ai/skills/universal/triage/assets/triage-apply.sh label --repo owner/repo --issue 42 \
        "${args[@]}" >"$tmp/plan" 2>&1 || fail "triage $phase: $(cat "$tmp/plan")"
    if [ "$phase" = hold ]; then
        ! grep -q "would remove 'needs-triage'" "$tmp/plan" || fail 'triage released an unverified collector'
    else
        grep -q "would remove '$marker'" "$tmp/plan" || fail "triage did not release: $(cat "$tmp/plan")"
    fi
done
echo 'PASS: triage holds the marker until separate reconciliation'
sed 's/"value": "needs-triage"/"value": "Needs-Triage"/' label-registry.json >"$tmp/mixed-marker.json"
for action in add remove; do
    rc=0
    env PATH="$tmp/bin:$PATH" FR_OWNER=personal FR_CALLS="$tmp/calls" FR_MARKER=Needs-Triage \
        ai/skills/universal/triage/assets/triage-apply.sh label --repo owner/repo --issue 42 \
        --manifest "$tmp/mixed-marker.json" "--$action" Needs-Triage >"$tmp/plan" 2>&1 || rc=$?
    if [ "$action" = add ]; then
        [ "$rc" = 6 ] && grep -q 'needs-triage is derived' "$tmp/plan" ||
            fail "explicit marker add on a complete issue (exit $rc): $(cat "$tmp/plan")"
    else
        [ "$rc" = 0 ] && grep -q "would remove 'Needs-Triage'" "$tmp/plan" ||
            fail "explicit marker removal (exit $rc): $(cat "$tmp/plan")"
    fi
done
for owner in personal organization; do
    echo '[]' >"$tmp/collectors.json"
    real_preflight=1 use_real_receipt=1
    [ "$(run_helper)" = 0 ] || fail "$owner P3 collector create: $(cat "$tmp/err")"
    real_preflight=0 use_real_receipt=0
    grep -q '^gh issue create .*--label needs-triage' "$tmp/calls" || fail 'collector was exposed before triage'
    [ "$(cat "$tmp/out")" = 42 ] || fail 'P3 create must print the new collector number'
    grep -Fq -- '--title (P3): Polish open findings in skills' "$tmp/calls" || fail 'collector title lost'
    grep -Fq -- '--label umbrella' "$tmp/calls" || fail 'collector not labelled umbrella'
    if [ "$owner" = personal ]; then
        grep -q '^gh issue create .*--label task' "$tmp/calls" || fail 'personal collector is not a task'
    else
        grep -q '^gh issue create .*--type Task' "$tmp/calls" || fail 'organization collector is not a Task'
    fi
    grep -q -- '--priority-ai p3 --execute' "$tmp/calls" || fail 'collector Priority (AI) is not p3'
    grep -Fxq -- "$(p3_line ' ' scripts/x.sh:3)" "$tmp/body" || fail 'first P3 line missing from new collector'
    grep -Fxq 'Collector scope: area:skills' "$tmp/body" || fail 'collector scope line missing'
    # Verify carries the recheck recipe as a fenced shell block on the line fields.
    awk '$0 == "```sh" { fenced = 1; next } fenced && $0 == "```" { exit } fenced { print }' "$tmp/body" >"$tmp/verify-cmd"
    grep -Fxq 'git log --oneline <source-PR-head>..HEAD -- <file>  # branch source: <branch>..HEAD' "$tmp/verify-cmd" ||
        fail 'collector Verify lacks the fenced git log recheck'
    grep -Fxq "sed -n '<line>p' <file>  # no line cited: git grep -n -e '<distinctive source token>' -- <file>" \
        "$tmp/verify-cmd" ||
        fail 'collector Verify lacks the fenced cited-line recheck'
    verify_prose="$(tr '\n' ' ' <"$tmp/body")"
    for rule in 'prune a line only once the defect is confirmed gone.' \
        'Pruning stays a groom decision, never the result of one lookup.' \
        'A changed file alone only prompts this recheck.' 'a distinctive source token'; do
        grep -Fq -- "$rule" <<<"$verify_prose" || fail "collector Verify lost: $rule"
    done
    ! grep -Fq 'live only while' <<<"$verify_prose" || fail 'collector Verify kept the prune-on-miss rule'
    # The checker stub re-copies every preflighted body; keep the created one.
    cp "$tmp/body" "$tmp/seed.md"
    awk '/^triage label .*--defer-triage-removal/ { hold = NR }
        /^gh issue view 42 .*--json labels/ { verified = NR }
        /^triage label .*--reconcile/ { release = NR }
        END { exit !(hold && hold < verified && verified < release) }' "$tmp/calls" ||
        fail 'marker removal must follow independent classification read-back'
    for scenario in wrong-priority reconcile-fail; do
        [ "$(run_helper)" != 0 ] && [ "$(cat "$tmp/out")" = 42 ] || fail "$scenario lost new collector"
        [ "$scenario" != wrong-priority ] || ! grep -q -- '--reconcile' "$tmp/calls" ||
            fail 'failed read-back still released collector'
    done
    scenario=normal
    # Each of three creators saw no collector before creating. When #42
    # discovers the other two, prove no creator's line needs a body transfer.
    for first in 7 42; do
        cp "$tmp/seed.md" "$tmp/collector.md"
        open_collectors
        jq --argjson first "$first" '.[0].number = (if $first == 7 then 7 else 53 end) |
            [.[0], (.[0] | .number = 61 | .body |= sub("scripts/x.sh:3"; "docs/third.md"))]' \
            "$tmp/collectors.json" >"$tmp/three.json"
        mv "$tmp/three.json" "$tmp/collectors.json"
        scenario=race-three p3_file=docs/second.md
        [ "$(run_helper)" = 0 ] && [ "$(cat "$tmp/out")" = 42 ] || fail "three creators: $(cat "$tmp/err")"
        [ -f "$tmp/reconciled" ] || fail 'new collector left unclassified'
        ! grep -Eq '^gh issue (edit|close) ' "$tmp/calls" || fail 'a creator transferred or closed a finding'
        jq -es 'add | length == 3 and all(.state != "CLOSED") and
            (map(.body) | join("\n") | contains("scripts/x.sh:3") and contains("docs/second.md") and contains("docs/third.md"))' \
            "$tmp/collectors.json" "$tmp/new.json" >/dev/null || fail 'a creator lost its original line'
        extras=(42 61)
        [ "$first" = 7 ] || extras=(53 61)
        for extra in "${extras[@]}"; do
            grep -q "^gh issue comment $extra .*owner/repo#$first " "$tmp/calls" || fail "missing pointer on $extra"
            grep -Fq "human merge needed for owner/repo#$extra into owner/repo#$first" "$tmp/err" ||
                fail "unreported extra $extra"
        done
        [ "$(grep -c '^gh issue comment ' "$tmp/calls")" = 2 ] || fail 'unexpected pointer count'
    done
    unset p3_file
    scenario=normal
    echo "PASS: $owner concurrent creators retain all lines and point to the lowest open collector"
    # Not this area's P3 collector: a (HUMAN) title, another scope, or a scope
    # line that only appears inside a fence.
    for decoy in human-title other-scope fenced-scope; do
        cp "$tmp/seed.md" "$tmp/collector.md"
        decoy_title=''
        case "$decoy" in
        human-title) decoy_title='(HUMAN): Complete manual setup for repository' ;;
        other-scope) rewrite "$tmp/collector.md" '$0 == "Collector scope: area:skills" { $0 = "Collector scope: area:other" } { print }' ;;
        fenced-scope)
            rewrite "$tmp/collector.md" '$0 == "Collector scope: area:skills" { print "```text"; print; print "```"; next } { print }'
            ;;
        esac
        open_collectors "$decoy_title"
        [ "$(run_helper)" = 0 ] && [ "$(cat "$tmp/out")" = 42 ] || fail "decoy collector adopted: $decoy"
    done
    cp "$tmp/seed.md" "$tmp/collector.md"
    open_collectors
    # The strict parser must never see an unrelated area's broken Markdown.
    jq '. + [.[0] | .number = 9 | .labels[1].name = "area:docs" | .body = "> ## Problem\n"]' \
        "$tmp/collectors.json" >"$tmp/other-area"
    mv "$tmp/other-area" "$tmp/collectors.json"
    [ "$(run_helper)" = 0 ] && [ "$(cat "$tmp/out")" = 7 ] || fail "unrelated area: $(cat "$tmp/err")"
    open_collectors
    scenario=closed-search-hit
    [ "$(run_helper)" = 0 ] && [ "$(cat "$tmp/out")" = 7 ] || fail "closed search hit: $(cat "$tmp/err")"
    ! grep -q '^gh issue list ' "$tmp/calls" || fail 'collector discovery used the stale search index'
    for scenario in graph-fail wrong-type human; do
        [ "$scenario" != human ] || open_collectors '' HuMaN
        [ "$(run_helper)" != 0 ] || fail "$owner adopted $scenario collector"
        ! grep -Eq '^gh issue (create|edit|close) ' "$tmp/calls" || fail "$scenario mutated issue"
    done
    # Vary label case and rendered list syntax on a second-page result.
    scenario=normal area_label=AREA:Skills
    for marker in '-' '*' '+' '1.' '1)'; do
        awk -v marker="$marker" '/^- \[ \] / {sub(/^- \[ \]/, marker " [X]"); $0 = $0 " — fixed in #11"}
            /^Collector scope:/ {sub(/area:skills/, "area:Skills")} {print}' "$tmp/seed.md" >"$tmp/collector.md"
        open_collectors
        jq '.[0].labels[].name |= ascii_upcase' "$tmp/collectors.json" >"$tmp/upper"
        mv "$tmp/upper" "$tmp/collectors.json"
        [ "$(run_helper)" = 0 ] && [ "$(cat "$tmp/out")" = 7 ] || fail "$marker duplicate: $(cat "$tmp/err")"
        ! grep -Eq '^gh issue (create|edit) ' "$tmp/calls" || fail "duplicate for $marker"
    done
    unset area_label
    echo "PASS: $owner direct discovery, stored type and human guard, folded labels and rendered task markers"
    scenario=normal
    cp "$tmp/seed.md" "$tmp/collector.md"
    open_collectors
    # The append runs the real checker on the next body and the real receipt
    # verifier on the exact edit argv before editing.
    p3_file=docs/y.md real_preflight=1 use_real_receipt=1
    [ "$(run_helper)" = 0 ] || fail "$owner P3 append: $(cat "$tmp/err")"
    real_preflight=0 use_real_receipt=0
    [ "$(cat "$tmp/out")" = 7 ] || fail 'P3 append must print the collector number'
    grep -Fq 'verify-issue-receipt: fresh matching receipt' "$tmp/err" || fail 'append edit receipt not verified'
    preflight_at="$(grep -n '^preflight .*--title (P3): Polish open findings in skills' "$tmp/calls" | cut -d: -f1)"
    edit_at="$(grep -n '^gh issue edit 7 .*--body-file' "$tmp/calls" | cut -d: -f1)"
    [ -n "$preflight_at" ] && [ -n "$edit_at" ] && [ "$preflight_at" -lt "$edit_at" ] ||
        fail 'append edit was not preceded by the metadata preflight'
    ! grep -q '^gh issue create \|^triage label ' "$tmp/calls" || fail 'P3 append filed or classified an issue'
    [ "$(grep -c '^gh issue edit 7 .*--body-file' "$tmp/calls")" = 1 ] || fail 'P3 append must edit once'
    [ "$(grep -cFx -- "$(p3_line ' ' docs/y.md)" "$tmp/collector.md")" = 1 ] || fail 'appended line missing'
    [ "$(grep -cFx -- "$(p3_line ' ' scripts/x.sh:3)" "$tmp/collector.md")" = 1 ] || fail 'existing line lost'
    awk -v l="$(p3_line ' ' docs/y.md)" '$0 == l { seen = 1 } /^## Verify/ { exit !seen }' "$tmp/collector.md" ||
        fail 'line not appended inside Acceptance criteria'
    # The same file, finding and source is collected once, ticked or not.
    for state in open ticked; do
        [ "$state" = open ] ||
            rewrite "$tmp/collector.md" 'index($0, "- [ ] [CI] `docs/y.md`") == 1 { $0 = "- [x]" substr($0, 6) } { print }'
        [ "$(run_helper)" = 0 ] || fail "$owner P3 duplicate ($state): $(cat "$tmp/err")"
        ! grep -q '^gh issue edit ' "$tmp/calls" || fail "duplicate ($state) was appended"
        grep -Fq 'already collected in owner/repo#7' "$tmp/err" || fail 'duplicate diagnostic lost'
    done
    grep -Fxq -- "$(p3_line x docs/y.md)" "$tmp/collector.md" || fail 'ticked fixture did not apply'
    p3_file=docs/z.md
    [ "$(run_helper)" = 0 ] || fail "$owner P3 third line: $(cat "$tmp/err")"
    ! grep -q 'polish' "$tmp/err" || fail 'polish reported at or under the default threshold'
    [ "$(run_helper --polish-threshold 1)" = 0 ] || fail "$owner P3 threshold: $(cat "$tmp/err")"
    grep -Fq 'polish issue due for owner/repo#7: 2 open lines exceed threshold 1' "$tmp/err" ||
        fail 'polish issue not reported past the threshold'
    for open in scripts/x.sh:3 docs/z.md; do
        grep -Fxq "file-review-finding: polish line: $(p3_line ' ' "$open")" "$tmp/err" || fail "polish line $open not named"
    done
    ! grep -Fq 'polish line: - [x]' "$tmp/err" || fail 'ticked line named as open'
    [ "$(run_helper --polish-threshold 2)" = 0 ] || fail 'threshold equal to open lines failed'
    ! grep -q 'polish' "$tmp/err" || fail 'polish reported at exactly the threshold'
    # A fence inside Acceptance criteria is outside the authoring profile: the
    # real checker refuses the next body and the collector is never edited.
    cp "$tmp/collector.md" "$tmp/before.md"
    fence_after "$(p3_line ' ' scripts/x.sh:3)" "$(p3_line ' ' docs/v.md)"
    open_collectors
    p3_file=docs/v.md real_preflight=1
    [ "$(run_helper)" != 0 ] || fail 'real checker accepted a fence inside Acceptance criteria'
    ! grep -q '^gh issue edit ' "$tmp/calls" || fail 'refused body still edited the collector'
    # A fenced example criterion in Problem is neither a duplicate nor an open line.
    cp "$tmp/before.md" "$tmp/collector.md"
    fence_after 'lines pass the polish threshold, they become one polish issue.' "$(p3_line ' ' docs/v.md)"
    open_collectors
    [ "$(run_helper --polish-threshold 2)" = 0 ] || fail "$owner fenced example: $(cat "$tmp/err")"
    real_preflight=0
    [ "$(grep -c '^gh issue edit 7 .*--body-file' "$tmp/calls")" = 1 ] || fail 'fenced example counted as collected'
    [ "$(grep -cFx -- "$(p3_line ' ' docs/v.md)" "$tmp/collector.md")" = 2 ] || fail 'rendered v line not appended'
    grep -Fq 'polish issue due for owner/repo#7: 3 open lines exceed threshold 2' "$tmp/err" ||
        fail 'fenced example miscounted as an open line'
    # A fenced Acceptance criteria heading is not the section to append to.
    cp "$tmp/seed.md" "$tmp/collector.md"
    fence_after 'lines pass the polish threshold, they become one polish issue.' '## Acceptance criteria'
    open_collectors
    p3_file=docs/u.md
    [ "$(run_helper)" = 0 ] || fail "$owner fenced heading: $(cat "$tmp/err")"
    awk -v l="$(p3_line ' ' docs/u.md)" '/^## Acceptance criteria$/ { n++ } $0 == l { exit !(n == 2) }' \
        "$tmp/collector.md" || fail 'line appended after the fenced heading'
    [ "$(open_lines)" = 2 ] || fail 'fenced heading append lost or duplicated a line'
    # Every write gate refuses before the edit.
    # A body change between the first read and the edit rebuilds the next
    # body, preflights and verifies it again, then edits the fresh body once.
    scenario=body-race p3_file=docs/q.md
    [ "$(run_helper)" = 0 ] || fail "$owner body race: $(cat "$tmp/err")"
    [ "$(grep -c '^preflight ' "$tmp/calls")" = 2 ] || fail 'body race did not re-run the preflight'
    [ "$(grep -c '^receipt ' "$tmp/calls")" = 2 ] || fail 'body race did not re-verify the receipt'
    [ "$(grep -c '^gh issue edit 7 .*--body-file' "$tmp/calls")" = 1 ] || fail 'body race must edit once'
    grep -Fq '`docs/race2.md`' "$tmp/collector.md" || fail 'body race edit dropped the concurrent line'
    grep -Fxq -- "$(p3_line ' ' docs/q.md)" "$tmp/collector.md" || fail 'body race lost the appended line'
    # A body that keeps changing gives up after the bounded retries.
    scenario=body-churn p3_file=docs/p.md
    [ "$(run_helper)" != 0 ] || fail 'churning collector reported collected'
    ! grep -q '^gh issue edit ' "$tmp/calls" || fail 'churning collector was edited'
    grep -Fq 'changed before each of 3 edits' "$tmp/err" || fail 'churn diagnostic lost'
    scenario=normal
    for scenario in preflight-fail receipt-fail; do
        p3_file=docs/t.md
        [ "$(run_helper)" != 0 ] || fail "$scenario append accepted"
        ! grep -q '^gh issue edit ' "$tmp/calls" || fail "$scenario append still edited"
    done
    scenario=normal
    [ "$(run_helper --repo-root "$mismatch")" != 0 ] || fail 'mismatched remote accepted'
    ! grep -q '^gh ' "$tmp/calls" || fail 'mismatched remote reached GitHub'
    grep -Fq 'has no GitHub remote matching --repo owner/repo' "$tmp/err" || fail 'mismatch diagnostic lost'
    # Only https, http, ssh and scp-like remotes bind; other schemes never do.
    for scheme_url in file:///srv/github.com/owner/repo.git git://github.com/owner/repo.git \
        ftp://github.com/owner/repo.git; do
        scheme_root="$tmp/scheme-${scheme_url%%:*}"
        [ -d "$scheme_root" ] || git init -q "$scheme_root"
        git -C "$scheme_root" remote remove origin 2>/dev/null || true
        git -C "$scheme_root" remote add origin "$scheme_url"
        [ "$(run_helper --repo-root "$scheme_root")" != 0 ] || fail "$scheme_url remote accepted"
        ! grep -q '^gh ' "$tmp/calls" || fail "$scheme_url remote reached GitHub"
    done
    # With GH_HOST unset and gh configured only for another host, every gh
    # call still targets github.com.
    mkdir -p "$tmp/gh-foreign"
    printf 'ghe.example.com:\n    user: someone\n' >"$tmp/gh-foreign/hosts.yml"
    p3_file=docs/s.md
    [ "$(unset GH_HOST && export GH_CONFIG_DIR="$tmp/gh-foreign" && run_helper)" = 0 ] ||
        fail "unset GH_HOST collection: $(cat "$tmp/err")"
    unset p3_file
    grep -q '^gh-host ' "$tmp/calls" || fail 'GH_HOST row made no gh call'
    awk '/^gh-host / && $0 != "gh-host github.com" { bad = 1 } END { exit bad }' "$tmp/calls" ||
        fail 'a gh call left github.com'
    [ "$(export GH_HOST=ghe.example.com && run_helper)" != 0 ] || fail 'foreign GH_HOST accepted'
    [ ! -s "$tmp/calls" ] || fail 'foreign GH_HOST reached a dependency'
    grep -Fq 'supports github.com only' "$tmp/err" || fail 'GH_HOST diagnostic lost'
    scenario=list-garbage
    [ "$(run_helper)" != 0 ] || fail 'non-JSON collector listing accepted'
    ! grep -q '^gh issue create \|^gh issue edit ' "$tmp/calls" || fail 'non-JSON listing led to a write'
    scenario=normal
    open_collectors '' needs-triage
    [ "$(run_helper)" != 0 ] || fail 'needs-triage collector adopted'
    [ "$(cat "$tmp/out")" = 7 ] || fail 'pending replay lost the lowest collector number'
    grep -Fq 'still carries needs-triage' "$tmp/err" || fail 'needs-triage diagnostic lost'
    ! grep -q '^gh issue edit \|^gh issue create ' "$tmp/calls" || fail 'needs-triage collector was written'
    open_collectors
    for scenario in edit-lost edit-fail; do
        p3_file=docs/w.md
        [ "$(run_helper)" != 0 ] || fail "$scenario reported collected"
        [ ! -s "$tmp/out" ] || fail "$scenario printed a collector number"
    done
    grep -Fq 'append failed; re-read it before retrying' "$tmp/err" || fail 'edit failure diagnostic lost'
    scenario=normal
    jq '. + [.[0] | .number = 8]' "$tmp/collectors.json" >"$tmp/two.json"
    mv "$tmp/two.json" "$tmp/collectors.json"
    # A previous creator timed out waiting for #7 and left #8 pending.
    # Once #7 is ready, the extra must not prevent filing or get closed.
    jq '.[1].labels += [{name:"needs-triage"}]' "$tmp/collectors.json" >"$tmp/pending.json"
    mv "$tmp/pending.json" "$tmp/collectors.json"
    scenario=timeout
    [ "$(run_helper)" != 0 ] || fail 'pending lowest collector adopted'
    [ ! -s "$tmp/out" ] || fail 'pending collector reported a finding it did not hold'
    ! grep -Eq '^gh issue (edit|create|close) ' "$tmp/calls" || fail 'pending collector mutated'
    scenario=normal
    [ "$(run_helper)" = 0 ] && [ "$(cat "$tmp/out")" = 7 ] || fail "retry: $(cat "$tmp/err")"
    grep -Fxq -- "$(p3_line ' ' docs/w.md)" "$tmp/collector.md" || fail 'retry did not append to #7'
    grep -q '^gh issue comment 8 .*owner/repo#7 ' "$tmp/calls" || fail 'missing pointer on retry'
    ! grep -Eq '^gh issue (edit 8|close|create) ' "$tmp/calls" || fail 'retry changed the extra'
    scenario=pointer-present
    [ "$(run_helper)" = 0 ] || fail 'existing pointer refused'
    ! grep -Eq '^gh issue (edit|comment|close|create) ' "$tmp/calls" || fail 'retry duplicated a pointer or finding'
    scenario=pointer-fail p3_file=docs/pointer.md
    [ "$(run_helper)" != 0 ] || fail 'failed pointer reported success'
    [ "$(cat "$tmp/out")" = 7 ] && grep -Fxq -- "$(p3_line ' ' "$p3_file")" "$tmp/collector.md" ||
        fail 'failed pointer lost the successful append or its collector number'
    # A concurrent creator kept the sole copy on an extra collector. Replay
    # must find it there, even after a lane ticks the original line.
    scenario=pointer-present p3_file=docs/extra.md
    for state in open ticked pending; do
        original="$(p3_line ' ' "$p3_file")"
        [ "$state" != ticked ] || original="$(p3_line x "$p3_file") — fixed in #20"
        jq --rawfile seed "$tmp/seed.md" --arg line "$original" --arg state "$state" '.[0:2] + [.[0] | .number = 43 |
            if $state == "pending" then .labels += [{name:"Needs-Triage"}] else . end |
            .body = ($seed | sub("## Acceptance criteria"; "## Acceptance criteria\n\n" + $line))]' \
            "$tmp/collectors.json" >"$tmp/replay.json"
        mv "$tmp/replay.json" "$tmp/collectors.json"
        rc="$(run_helper)"
        [ "$(cat "$tmp/out")" = 43 ] || fail "replay $state lost collector #43"
        if [ "$state" = pending ]; then
            [ "$rc" != 0 ] && grep -Fq 'already collected in #43 but it still carries needs-triage; finish its classification first' "$tmp/err" ||
                fail "pending replay reported success or lost its diagnostic: $(cat "$tmp/err")"
        else
            [ "$rc" = 0 ] || fail "replay $state: $(cat "$tmp/err")"
        fi
        ! grep -Eq '^gh issue (edit|comment|close|create) ' "$tmp/calls" || fail "replay $state wrote a duplicate"
    done
    scenario=normal
    unset p3_file
    # Refused before any dependency runs.
    for refusal in no-file backtick body threshold two-areas no-area human bug-type; do
        args=()
        case "$refusal" in
        no-file) p3_file= ;;
        backtick) p3_file='a`b' ;;
        body) p3_body=1 ;;
        threshold) args=(--polish-threshold 0) ;;
        two-areas) args=(--label area:other) ;;
        no-area) scenario=inapplicable ;;
        human) args=(--label human) ;;
        bug-type) p3_type=bug ;;
        esac
        [ "$(run_helper "${args[@]+"${args[@]}"}")" != 0 ] || fail "$owner P3 $refusal accepted"
        [ ! -s "$tmp/calls" ] || fail "$owner P3 $refusal reached a dependency"
        unset p3_file p3_body p3_type
        scenario=normal
    done
    grep -Fq 'requires the task work type' "$tmp/err" || fail 'work-type diagnostic lost'
    adjudicated=P2
    for args in '--file scripts/x.sh' '--polish-threshold 3'; do
        # shellcheck disable=SC2086 # deliberate split into flag and value
        [ "$(run_helper $args)" != 0 ] || fail "P2 accepted P3-only $args"
        [ ! -s "$tmp/calls" ] || fail "P2 with $args reached a dependency"
    done
    adjudicated=P3
done
echo 'PASS: P3 findings collect once per area collector and report a due polish issue'
grouping="$(sed -n '/^- \*\*`converged`\*\*/,/^- \*\*`diverging`\*\*/p' ai/skills/universal/integrate/SKILL.md | tr '\n' ' ')"
for rule in 'split out each adjudicated P3' '--adjudicated-priority P3' 'its own `--file`' \
    'never invent a `--file`' 'omit `priority_ai`' \
    'If all findings are P3 and each cites a path, skip the grouped issue' \
    'Group only the remaining P0–P2 findings'; do
    grep -Fq -- "$rule" <<<"$grouping" || fail "grouped filing lost: $rule"
done
echo 'PASS: mixed and all-P3 integration filing instructions'
for guide in ai/skills/universal/{integrate,review,track-work}/SKILL.md ai/schemas/README.md; do
    rules="$(tr -d '`' <"$guide" | tr -s '[:space:]' ' ')"
    grep -Fq 'For P3 collector filings, omit priority_ai' <<<"$rules" || fail "$guide lost the collector exception"
    grep -Fq 'owner/repo#<n>' <<<"$rules" || fail "$guide lost cross-repository collector references"
done
cmp ai/schemas/adjudication.schema.json ai/skills/universal/dev-flow-support/assets/schemas/adjudication.schema.json
grep -Fq 'For P3 collector filings, omit priority_ai' ai/schemas/adjudication.schema.json ||
    fail 'adjudication description lost the collector exception'
badge=P2 adjudicated=P2
# Exercise the helper's exact preflight argv and generated body against the
# real checker. Only GitHub/network and the post-preflight writer are stubbed;
# all receipts remain in the throwaway target checkout.
real_preflight=1 scenario=normal badge=P2 adjudicated=P2
for owner in personal organization; do
    for provenance in absent present; do
        cp "$tmp/base-draft.md" "$tmp/draft.md"
        if [ "$provenance" = present ]; then
            # A fenced heading must not be mistaken for the real heading.
            printf '\n## pRoVeNaNcE ###\n\nExisting provenance.\n' >>"$tmp/draft.md"
        fi
        [ "$(run_helper)" = 0 ] || fail "real metadata checker: $owner provenance $provenance: $(cat "$tmp/err")"
        grep -Fq 'Source PR:' "$tmp/body" || fail 'real preflight lost provenance'
        echo "PASS: real metadata checker $owner provenance $provenance"
    done
done
# Verify the actual local receipt against the exact generated body and argv.
cp "$tmp/base-draft.md" "$tmp/draft.md"
real_preflight=1 use_real_receipt=1 owner=personal scenario=normal
[ "$(run_helper)" = 0 ] || fail "real receipt: $(cat "$tmp/err")"
grep -Fq 'verify-issue-receipt: fresh matching receipt' "$tmp/err" || fail 'real receipt verifier did not run'
echo 'PASS: real preflight receipt matches the generated draft and create argv'
scenario=snapshot-change
[ "$(run_helper)" = 0 ] || fail "source snapshot: $(cat "$tmp/err")"
grep -Fq 'Source changed after the snapshot.' "$tmp/draft.md" || fail 'snapshot race fixture did not change the source'
! grep -Fq 'Source changed after the snapshot.' "$tmp/body" || fail 'changed source leaked into the filed snapshot'
echo 'PASS: structure and receipt use the copied body after the source changes'
use_real_receipt=0
cp "$tmp/base-draft.md" "$tmp/draft.md"
real_preflight=0 owner=organization scenario=unsupported-node
[ "$(run_helper)" = 0 ] || fail "unsupported org field node: $(cat "$tmp/err")"
echo 'PASS: organization readback ignores unsupported field nodes'
for owner in personal organization; do
    scenario=inapplicable
    [ "$(run_helper --inapplicable area)" != 0 ] || fail 'inapplicable axis reported complete'
    [ "$(cat "$tmp/out")" = 42 ] || fail 'inapplicable axis lost the existing issue'
    grep -Fq 'inapplicable axes still need classification' "$tmp/err" || fail 'inapplicable completion diagnostic lost'
    grep -Fq 'gh issue edit 42 --repo owner/repo --add-label needs-triage' "$tmp/calls" || fail 'inapplicable issue not marked'
    if [ "$owner" = organization ]; then
        grep -Fq 'triage native-type --repo owner/repo --issue 42' "$tmp/calls" || fail 'inapplicable org skipped Type readback'
        grep -Fq 'issueFieldValues(first: 50)' "$tmp/calls" || fail 'inapplicable org skipped field readback'
    fi
done
scenario=normal owner=personal
[ "$(run_helper --milestone 'Milestone 3')" = 0 ] || fail 'milestone filing failed'
grep -Fq -- '--milestone Milestone 3' "$tmp/calls" || fail 'milestone was not forwarded'
echo 'PASS: inapplicable filing stays visible after readbacks; milestone is forwarded'
real_preflight=1 owner=personal scenario=subdirectory badge=P2 adjudicated=P2
[ "$(run_helper --repo-root "$tmp/subdirectory")" = 0 ] || fail "subdirectory root: $(cat "$tmp/err")"
for consumer in preflight receipt triage; do
    grep -Fxq "$consumer-cwd $tmp" "$tmp/calls" || fail "$consumer did not observe top-level cwd"
done
grep -Fxq 'triage-policy top-level' "$tmp/calls" || fail 'triage used a subdirectory policy'
echo 'PASS: subdirectory root uses the top-level checker, receipt, triage and policy'
real_preflight=0
for owner in personal organization; do
    for scenario in pinned-only retired-tier unknown-tier; do
        [ "$(run_helper)" != 0 ] || fail "$scenario must not count as an actual Tier"
        grep -Fq 'derived Tier unavailable' "$tmp/err" || fail 'missing Tier diagnostic lost'
        [ "$(cat "$tmp/out")" = 42 ] || fail 'missing Tier lost the existing issue number'
        grep -Fq 'gh issue edit 42 --repo owner/repo --add-label needs-triage' "$tmp/calls" || fail 'missing Tier not marked incomplete'
    done
    scenario=pinned-with-value
    [ "$(run_helper)" = 0 ] || fail "pin plus Tier must verify: $(cat "$tmp/err")"
done
echo 'PASS: pinned-only is incomplete; pinned plus an active Tier verifies'
# The no-manifest fallback still distinguishes the pin from the Tier value.
mv "$tmp/label-registry.json" "$tmp/label-registry.backup.json"
scenario=pinned-only
[ "$(run_helper)" != 0 ] || fail 'fallback counted tier:pinned as an actual Tier'
scenario=pinned-with-value
[ "$(run_helper)" = 0 ] || fail 'fallback rejected pin plus Tier'
mv "$tmp/label-registry.backup.json" "$tmp/label-registry.json"
scenario=normal
# --repo-root must point outside the fixture checkout for this refusal case.
nonrepo="$(mktemp -d)"
[ "$(run_helper --repo-root "$nonrepo")" != 0 ] || fail 'non-checkout root accepted'
rmdir "$nonrepo"
grep -Fq -- '--repo-root must be inside a Git checkout' "$tmp/err" || fail 'non-checkout diagnostic lost'
[ ! -s "$tmp/calls" ] || fail 'non-checkout reached a dependency'

# tick-p3-line.sh: list, tick and prune collector lines, with its own gh stub.
p3="$tmp/p3"
mkdir -p "$p3/bin"
cp ai/skills/universal/track-work/assets/tick-p3-line.sh "$tmp/skills/track-work/assets/"
tick="$tmp/skills/track-work/assets/tick-p3-line.sh"
git init -q "$p3/repo"
git -C "$p3/repo" remote add origin https://github.com/owner/repo.git
git -C "$p3/repo" checkout -q -b feat/p3
git -C "$p3/repo" -c user.name=Fixture -c user.email=fixture@example.com \
    -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -qm 'test: empty fixture' --allow-empty
cat >"$p3/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'gh %s\n' "$*" >>"$TP_CALLS"
crlf() { while IFS= read -r l || [ -n "$l" ]; do printf '%s\r\n' "$l"; done <"$1"; }
view() {
    crlf "$TP_BODY" >"$TP_BODY.crlf"
    jq -n --rawfile b "$TP_BODY.crlf" --arg t "$TP_TITLE" \
        --arg scenario "$TP_SCENARIO" '{number: 7, state: "OPEN", title: $t,
          labels: [{name: "Umbrella"}, {name: "AREA:Skills"}], body: $b} |
          if $scenario == "pending" then .labels += [{name:"Needs-Triage"}] else . end'
}
case "$1 $2" in
'issue list')
    view | jq -s --rawfile b "$TP_OTHER" '. + [
      {number: 8, state: "OPEN", title: "(P3): Polish open findings in docs",
       labels: [{name: "umbrella"}, {name: "area:docs"}], body: $b},
      {number: 9, state: "OPEN", title: "(epic): Not a collector", labels: [{name: "umbrella"}], body: $b}]'
    ;;
'issue view')
    # race edits the collector once, between the first read and the pre-edit
    # re-read; churn edits it before every later read.
    n="$(grep -c '^gh issue view' "$TP_CALLS")"
    if { [ "$TP_SCENARIO" = race ] && [ "$n" = 2 ]; } || { [ "$TP_SCENARIO" = churn ] && [ "$n" -ge 2 ]; }; then
        RACE="- [ ] [CI] \`docs/race$n.md\` — raced (from #30)" awk '
          { print } index($0, "- [x] [CI] `docs/c.md`") == 1 { print ENVIRON["RACE"] }
        ' "$TP_BODY" >"$TP_BODY.race"
        mv "$TP_BODY.race" "$TP_BODY"
    fi
    view
    ;;
'issue edit') [ "$TP_SCENARIO" = edit-lost ] || cp "${@: -1}" "$TP_BODY" ;;
'pr view')
    jq -n --arg s "$TP_PR_STATE" --arg h "$TP_PR_HEAD" --arg c "$TP_PR_CROSS" --arg f "$TP_PR_FILES" \
        '{state: $s, headRefName: $h, isCrossRepository: ($c == "true"), files: ($f | split(" ") | map({path: .}))}'
    ;;
*) exit 9 ;;
esac
STUB
chmod +x "$p3/bin/gh" "$tick"
line_a='- [ ] [CI] `scripts/a.sh:3` — first (from https://github.com/owner/repo/pull/10)'
line_b='- [ ] [CI] `docs/b.md` — second (from https://github.com/owner/repo/pull/11)'
# A literal backslash must match as itself, never as an escape.
line_bs='- [ ] [CI] `docs/c.md` — match `\d+` not `\n` (from https://github.com/owner/repo/pull/12)'
cat >"$p3/seed.md" <<BODY
## Problem

Open P3 review findings, for example:

\`\`\`markdown
- [ ] [CI] \`fake.sh\` — fenced example (from #1)
\`\`\`

## Acceptance criteria

$line_a
$line_b
$line_bs
- [ ] [HUMAN] Confirm the wording by hand
- [x] [CI] \`docs/c.md\` — done (from #12)

## Verify

Recheck each line.

## Provenance

Collector scope: area:skills
Priority (AI): p3
BODY
sed '/^Collector scope:/d' "$p3/seed.md" >"$p3/other.md"
awk -v a="$line_a" 'index($0, "- [") != 1 || $0 == a' "$p3/seed.md" >"$p3/single.md"
# A nested item under the pruned line would be orphaned (under line_a, the
# first item) or silently reparented onto the previous item (under line_b).
LINE="$line_a" awk '{ print } $0 == ENVIRON["LINE"] { print "  - [ ] child step" }' "$p3/seed.md" >"$p3/nested.md"
LINE="$line_b" awk '{ print } $0 == ENVIRON["LINE"] { print "  - [ ] child step" }' "$p3/seed.md" >"$p3/reparent.md"
# The same child after a blank line, or after a continuation line, of line_b.
LINE="$line_b" awk '{ print } $0 == ENVIRON["LINE"] { print ""; print "  - [ ] child step" }' \
    "$p3/seed.md" >"$p3/blank.md"
LINE="$line_b" awk '{ print } $0 == ENVIRON["LINE"] { print "  continued text"; print "  - [ ] child step" }' \
    "$p3/seed.md" >"$p3/continuation.md"
tp_run() {
    : >"$p3/calls"
    local rc=0
    env -u GH_HOST -u GROOM_EXECUTE PATH="$p3/bin:$PATH" TP_CALLS="$p3/calls" TP_BODY="$p3/body.md" \
        TP_OTHER="$p3/other.md" TP_TITLE="$tp_title" TP_SCENARIO="$tp_scenario" TP_PR_STATE="$tp_pr_state" \
        TP_PR_HEAD="$tp_pr_head" TP_PR_CROSS="$tp_pr_cross" TP_PR_FILES="$tp_pr_files" ${tp_host:+"GH_HOST=$tp_host"} \
        ${tp_groom:+GROOM_EXECUTE=1} "$tick" "$@" --repo owner/repo --repo-root "$p3/repo" \
        >"$p3/out" 2>"$p3/err" || rc=$?
    echo "$rc"
}
tp_reset() {
    cp "$p3/seed.md" "$p3/body.md"
    tp_title='(P3): Polish open findings in skills' tp_scenario="" tp_pr_state=OPEN tp_pr_head=feat/p3
    tp_pr_cross=false tp_pr_files='scripts/a.sh docs/b.md docs/c.md' tp_host="" tp_groom=""
}
tp_edits() { grep -c '^gh issue edit 7 --repo owner/repo --body-file ' "$p3/calls" || true; }
ticked_a="- [x]${line_a#- \[ \]} — fixed in #20"
printf '%s\n' "$line_a" >"$p3/line-a.txt"
printf '%s\n%s\n' "$line_a" "$line_b" >"$p3/two-lines.txt"

tp_reset
[ "$(tp_run list)" = 0 ] || fail "p3 list: $(cat "$p3/err")"
jq -e --arg a "$line_a" --arg b "$line_b" --arg c "$line_bs" \
    '. == [{collector: 7, line: $a}, {collector: 7, line: $b}, {collector: 7, line: $c}]' \
    "$p3/out" >/dev/null || fail "p3 list must hold only the rendered open P3 lines: $(cat "$p3/out")"
grep -Fq 'skipped owner/repo#8' "$p3/err" || fail 'a collector without a scope line was not reported'
grep -Fq 'not a P3 line: - [ ] [HUMAN] Confirm the wording by hand' "$p3/err" || fail 'a non-P3 open item was not reported'
[ "$(tp_edits)" = 0 ] || fail 'p3 list wrote'
echo 'PASS: tick-p3-line list reads the open P3 lines of scoped collectors'

tp_scenario=pending
[ "$(tp_run list)" = 0 ] && jq -e '. == []' "$p3/out" >/dev/null || fail 'listed a pending collector'
[ "$(tp_run tick --collector 7 --line "$line_a" --pr 20)" != 0 ] && [ "$(tp_edits)" = 0 ] ||
    fail 'ticked a pending collector'
for marker in '-' '*' '+' '1.' '1)'; do
    tp_reset
    alt="$marker${line_a#-}"
    sed -e "s/^- \\[ \\] \\[CI\\] \`scripts/$marker [ ] [CI] \`scripts/" \
        -e 's/Collector scope: area:skills/COLLECTOR SCOPE: Area:SKILLS/' "$p3/seed.md" >"$p3/body.md"
    [ "$(tp_run list)" = 0 ] && jq -e --arg l "$alt" '.[0].line == $l' "$p3/out" >/dev/null ||
        fail "$marker list: $(cat "$p3/err")"
    # Exercise proposal, row validation and revision binding with the real helpers.
    if [ "$marker" = '1)' ]; then
        groom="$PWD/ai/skills/universal/groom/assets/groom-apply.sh"
        env PATH="$p3/bin:$PATH" TP_CALLS="$p3/calls" TP_BODY="$p3/body.md" TP_OTHER="$p3/other.md" \
            TP_TITLE="$tp_title" TP_SCENARIO="" "$groom" p3-propose --repo owner/repo --repo-root "$p3/repo" \
            >"$p3/prune.jsonl" || fail 'groom proposal failed'
        jq -e --arg l "$alt" '.issue == 7 and (.lines | index($l) != null)' "$p3/prune.jsonl" >/dev/null ||
            fail 'groom dropped an ordered task'
        (cd "$p3/repo" && "$groom" apply-plan --repo owner/repo --plan-file "$p3/prune.jsonl" --log "$p3/groom.log") ||
            fail 'groom rejected its own proposal'
    fi
    [ "$(tp_run prune --collector 7 --line "$alt")" = 0 ] || fail "$marker prune: $(cat "$p3/err")"
    [ "$(tp_run tick --collector 7 --line "$alt" --pr 20)" = 0 ] || fail "$marker tick: $(cat "$p3/err")"
    grep -Fxq -- "$marker${ticked_a#-}" "$p3/body.md" || fail "$marker changed during tick"
done

tp_reset
[ "$(tp_run tick --collector 7 --line-file "$p3/line-a.txt" --pr 20 --dry-run)" = 0 ] ||
    fail "tick dry run: $(cat "$p3/err")"
grep -Fxq "would tick: $ticked_a" "$p3/out" || fail 'tick dry run did not show the ticked line'
[ "$(tp_edits)" = 0 ] || fail 'tick dry run edited'
[ "$(tp_run tick --collector 7 --line-file "$p3/line-a.txt" --pr 20)" = 0 ] || fail "tick: $(cat "$p3/err")"
[ "$(tp_edits)" = 1 ] || fail 'tick must edit once'
LINE="$line_a" DONE="$ticked_a" awk '$0 == ENVIRON["LINE"] { $0 = ENVIRON["DONE"] } { print }' \
    "$p3/seed.md" | cmp -s - "$p3/body.md" || fail 'tick changed more than its line'
[ "$(tp_run tick --collector 7 --line "$line_a" --pr 20)" = 0 ] || fail "tick re-run: $(cat "$p3/err")"
[ "$(tp_edits)" = 0 ] || fail 'tick re-run edited again'
grep -Fq 'already done' "$p3/err" || fail 'tick re-run diagnostic lost'
tp_reset
tp_scenario=race
[ "$(tp_run tick --collector 7 --line "$line_bs" --pr 20)" = 0 ] || fail "tick race: $(cat "$p3/err")"
[ "$(tp_edits)" = 1 ] || fail 'tick race must edit once'
grep -Fq '`docs/race2.md`' "$p3/body.md" || fail 'tick race dropped the concurrent line'
grep -Fxq -- "- [x]${line_bs#- \[ \]} — fixed in #20" "$p3/body.md" || fail 'tick race lost the backslash line tick'
for case in other-branch closed-pr cross-repo file-not-changed missing-line ticked-line human-line two-line-file \
    not-p3 foreign-host churn edit-lost; do
    tp_reset
    args=(--line "$line_a") why='is not an open or merged same-repository pull request'
    case "$case" in
    other-branch) tp_pr_head=feat/other ;;
    closed-pr) tp_pr_state=CLOSED ;;
    cross-repo) tp_pr_cross=true ;;
    file-not-changed) tp_pr_files='docs/b.md' why='does not change scripts/a.sh' ;;
    missing-line)
        args=(--line '- [ ] [CI] `docs/none.md` — absent (from #1)') tp_pr_files='docs/none.md'
        why='must be open exactly once'
        ;;
    ticked-line) args=(--line "$ticked_a") why='must be an open P3 line' ;;
    human-line) args=(--line '- [ ] [HUMAN] Confirm the wording by hand') why='must be an open P3 line' ;;
    two-line-file) args=(--line-file "$p3/two-lines.txt") why='exactly one line' ;;
    not-p3) tp_title='(epic): Not a collector' why='is not an open P3 collector' ;;
    foreign-host) tp_host=example.com why='github.com only' ;;
    churn) tp_scenario=churn why='changed before each of 3 edits' ;;
    edit-lost) tp_scenario=edit-lost why='tick unverified' ;;
    esac
    [ "$(tp_run tick --collector 7 "${args[@]}" --pr 20)" != 0 ] || fail "tick $case accepted"
    grep -Fq "$why" "$p3/err" || fail "tick $case refused for another reason: $(cat "$p3/err")"
    [ "$case" = edit-lost ] || [ "$(tp_edits)" = 0 ] || fail "tick $case edited the collector"
done
echo 'PASS: tick-p3-line tick marks one P3 line fixed in a same-repository PR that changes its file'

# File -> tick -> refile: the filing helper still reads a ticked line as collected.
tp_reset
cp "$tmp/seed.md" "$p3/body.md"
tp_pr_files='scripts/x.sh'
[ "$(tp_run tick --collector 7 --line "$(p3_line ' ' scripts/x.sh:3)" --pr 20)" = 0 ] ||
    fail "round-trip tick: $(cat "$p3/err")"
cp "$p3/body.md" "$tmp/collector.md"
open_collectors
owner=personal badge=P2 adjudicated=P3 scenario=normal p3_file=scripts/x.sh:3
[ "$(run_helper)" = 0 ] || fail "refile after tick: $(cat "$tmp/err")"
grep -Fq 'already collected in owner/repo#7' "$tmp/err" || fail 'a ticked line was not read as collected'
! grep -q '^gh issue edit ' "$tmp/calls" || fail 'refiling a ticked finding appended a duplicate'
grep -Fq -- "— fixed in #20" "$tmp/collector.md" || fail 'the round-trip tick lost its pull request reference'
echo 'PASS: a finding ticked fixed in a PR is not appended again when refiled'

tp_reset
[ "$(tp_run prune --collector 7 --line "$line_a" --line "$line_bs")" = 0 ] || fail "prune dry run: $(cat "$p3/err")"
grep -Fxq "would prune: $line_a" "$p3/out" || fail 'prune dry run did not name the line'
[ "$(tp_edits)" = 0 ] || fail 'prune without --execute edited'
[ "$(tp_run prune --collector 7 --line "$line_a" --execute)" != 0 ] || fail 'prune ran without GROOM_EXECUTE'
[ "$(tp_edits)" = 0 ] || fail 'prune without GROOM_EXECUTE edited'
tp_groom=1
[ "$(tp_run prune --collector 7 --line "$line_a" --line "$line_bs" --execute)" = 0 ] || fail "prune: $(cat "$p3/err")"
[ "$(tp_edits)" = 1 ] || fail 'prune must edit once'
grep -Fxv -e "$line_a" -e "$line_bs" "$p3/seed.md" | cmp -s - "$p3/body.md" || fail 'prune changed more than its lines'
[ "$(tp_run prune --collector 7 --line "$line_a" --execute)" = 0 ] || fail "prune re-run: $(cat "$p3/err")"
[ "$(tp_edits)" = 0 ] || fail 'prune re-run edited again'
cp "$p3/single.md" "$p3/body.md"
[ "$(tp_run prune --collector 7 --line "$line_a" --execute)" != 0 ] || fail 'prune emptied Acceptance criteria'
grep -Fq "groom's close op" "$p3/err" || fail "emptying prune diagnostic lost: $(cat "$p3/err")"
[ "$(tp_edits)" = 0 ] || fail 'an emptying prune edited the collector'
for case in nested:"$line_a" reparent:"$line_b" blank:"$line_b" continuation:"$line_b"; do
    for mode in dry-run execute; do
        cp "$p3/${case%%:*}.md" "$p3/body.md"
        [ "$(tp_run prune --collector 7 --line "${case#*:}" $([ "$mode" = dry-run ] || echo --execute))" != 0 ] ||
            fail "prune (${case%%:*}, $mode) moved a nested item"
        grep -Fq 'holds an indented or non-task line' "$p3/err" ||
            fail "nested-item prune (${case%%:*}, $mode) refused for another reason: $(cat "$p3/err")"
        [ "$(tp_edits)" = 0 ] || fail "a nested-item prune (${case%%:*}, $mode) edited the collector"
    done
done
echo 'PASS: tick-p3-line prune removes only approved lines under GROOM_EXECUTE and never empties the section'
printf 'ALL PASS: review filing mapping, provenance, owner storage, and failure propagation\n'
