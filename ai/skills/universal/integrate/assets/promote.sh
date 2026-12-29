#!/usr/bin/env bash
# Promote a recorded run through one immediate gate/mutation/readback transaction.
# readiness-gate.sh remains read-only. No retry of the ready mutation is allowed.
# Exit codes: 0 promoted and recorded; 10 gate failed (no mutation);
# 11 indeterminate/invalid inputs/missing sibling (no mutation);
# 12 already non-draft and a promotion is recorded for the requested head;
# no mutation, caller audits the current head. 13 mismatch/writer refusal, undone;
# 14 remote state unknown after one undo; 15 ready command failed, undone.
# 16 promotion precheck refused before mutation; 17 unrecorded non-draft promotion
# (no mutation; caller uses unexplained-promotion reconciliation).
# After mutation: at most ten network reads/writes (five for the fingerprint),
# excluding gates, labels and the optional activity poll (up to 300s).
# 10 × 60s + 10 × 1s kill grace + two writer mutex waits × 15s = 640s.
# The pre-mutation gate uses its own per-read limits. Callers must allow at least
# 640s after it completes, plus gate/runtime overhead in the tool timeout.
# With a table add 300s for polling plus baseline reads, the base check and fresh gates.
# A run killed before exit is exit 14
# (remote state unknown), never a confirmed handoff.
# An exit-0 writer warning about incomplete active-pointer retirement is success.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
if ! support_dir="$(cd "$script_dir/../../dev-flow-support/assets" 2>/dev/null && pwd -P)" ||
    [ ! -r "$support_dir/run-record.mjs" ]; then
    echo 'BLOCKER: missing sibling dev-flow-support/assets/run-record.mjs; indeterminate' >&2
    exit 11
fi
if ! track_work_dir="$(cd "$script_dir/../../track-work/assets" 2>/dev/null && pwd -P)" ||
    [ ! -x "$track_work_dir/lifecycle-labels.sh" ]; then
    echo 'BLOCKER: missing sibling track-work/assets/lifecycle-labels.sh; indeterminate' >&2
    exit 11
fi
lifecycle_sh="$track_work_dir/lifecycle-labels.sh"
timeout_bin=
if command -v timeout >/dev/null 2>&1; then
    timeout_bin=timeout
elif command -v gtimeout >/dev/null 2>&1; then
    timeout_bin=gtimeout
else
    echo 'BLOCKER: timeout (or gtimeout) is required to bound GitHub calls' >&2
    exit 11
fi
run_gh() {
    "$timeout_bin" -k 1 60 gh "$@"
}
gate="$script_dir/readiness-gate.sh"
repo= pr= head= record= slate= session= owner_token= run_id= issue= branch=
takeover=false
writer_command=promote
writer_args=()
gate_args=()
usage() {
    cat >&2 <<'HELP'
Usage: promote.sh --repo OWNER/REPO --pr N --head SHA --record DIR
  --slate ID --session NAME --owner-token TOKEN --run-id ID
  --integration-cap N --remediation-cap N [--integration-exempt-cap N]
  [--integrator-result FILE] [--codex-recheck FILE] [--codex-repo-dir DIR]
  [--allow-edited-root ID]... [--issue N] [--branch BRANCH] [--takeover]
All gate options are forwarded unchanged to readiness-gate.sh check. The record
must be the canonical run directory in the current checkout's common Git dir.
Freeze the PR body and review content throughout this command. Exit 12 requires
a promoted check of an already recorded non-draft PR. Exit 17 instead routes an
unrecorded non-draft promotion to the unexplained-promotion procedure. Neither
exit writes a new promotion record.
HELP
    exit 11
}
while [ "$#" -gt 0 ]; do
    if [ "$1" = --takeover ]; then
        takeover=true
        shift
        continue
    fi
    [ "$#" -ge 2 ] || usage
    case "$1" in
    --slate) slate=$2 ;;
    --session) session=$2 ;;
    --owner-token) owner_token=$2 ;;
    --run-id) run_id=$2 ;;
    --issue) issue=$2 ;;
    --branch) branch=$2 ;;
    --repo)
        repo=$2
        gate_args+=("$1" "$2")
        ;;
    --pr)
        pr=$2
        gate_args+=("$1" "$2")
        ;;
    --head)
        head=$2
        gate_args+=("$1" "$2")
        ;;
    --record)
        record=$2
        gate_args+=("$1" "$2")
        ;;
    --integration-cap | --remediation-cap | --integration-exempt-cap | --integrator-result | --codex-recheck | --codex-repo-dir | --allow-edited-root)
        gate_args+=("$1" "$2")
        ;;
    *) usage ;;
    esac
    shift 2
done
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$pr" =~ ^[1-9][0-9]*$ && "$head" =~ ^[0-9a-f]{40}$ ]] || usage
[ -n "$record" ] && [ -n "$slate" ] && [ -n "$session" ] && [ -n "$owner_token" ] || usage
[[ "$run_id" =~ ^[A-Za-z0-9._-]+$ && "$run_id" != . && "$run_id" != .. ]] || usage
[ -z "$issue" ] || [[ "$issue" =~ ^[1-9][0-9]*$ ]] || usage
[ -z "$branch" ] || git check-ref-format --branch "$branch" >/dev/null 2>&1 || usage
freshness="$script_dir/../../orchestrate/assets/dev-flow-monitor.sh"
if [ ! -r "$freshness" ]; then
    echo 'BLOCKER: missing sibling orchestrate/assets/dev-flow-monitor.sh; indeterminate' >&2
    exit 11
fi
bash "$freshness" check-assets --repo-root "$PWD" || exit 11

# Bind the gate's record to the record the writer will update; no second gate.
common="$(git rev-parse --path-format=absolute --git-common-dir)" || exit 11
canonical="$(cd "$common/dev-flow-v2/runs/$run_id" && pwd -P)" || exit 11
record="$(cd "$record" && pwd -P)" || exit 11
if [ "$record" != "$canonical" ] || ! jq -e --arg id "$run_id" '.run_id == $id' "$record/run.json" >/dev/null; then
    echo 'BLOCKER: gate record and writer run identity differ' >&2
    exit 11
fi

if [ "$takeover" = true ]; then
    # The new writer authorizes the existing owner lock against the original
    # lane issue; the run itself remains terminal and owned by its old slate.
    writer_command=takeover-promote
    binding_url="$(jq -er --argjson pr "$pr" --arg url "https://github.com/$repo/pull/$pr" '
      select(.pr.number == $pr and .pr.url == $url) | .pr.url' "$record/run.json")" || exit 11
    writer_args=(--number "$pr" --url "$binding_url")
fi

resolve_issue_and_branch() {
    local plan_file="$common/dev-flow-v2/slates/$slate/plan.json"
    local lane_json pr_meta repo_lower
    if { [ -z "$issue" ] || [ -z "$branch" ]; } && [ -r "$plan_file" ]; then
        lane_json="$(jq -c --arg rid "$run_id" '
            ([.revisions[-1].plan.lanes[]?, .revisions[-1].plan.retained_lanes[]?.lane]
             | map(select(.run_id == $rid)) | .[0]) // empty
        ' "$plan_file" 2>/dev/null || true)"
        if [ -n "$lane_json" ]; then
            if [ -z "$issue" ]; then
                issue="$(jq -r '(.issue | tostring) | capture("^(?:[^#]+#)?(?<n>[1-9][0-9]*)$") | .n // empty' <<<"$lane_json" 2>/dev/null || true)"
            fi
            if [ -z "$branch" ]; then
                branch="$(jq -r '.branch // empty' <<<"$lane_json" 2>/dev/null || true)"
            fi
        fi
    fi
    if [ -z "$issue" ] && [[ "$run_id" =~ ^run-([1-9][0-9]*)- ]]; then
        issue="${BASH_REMATCH[1]}"
    fi
    if [ -z "$issue" ] || [ -z "$branch" ]; then
        pr_meta="$(run_gh pr view "$pr" --repo "$repo" --json headRefName,closingIssuesReferences 2>/dev/null || true)"
        if [ -n "$pr_meta" ]; then
            if [ -z "$branch" ]; then
                branch="$(jq -r '.headRefName // empty' <<<"$pr_meta" 2>/dev/null || true)"
            fi
            if [ -z "$issue" ]; then
                repo_lower="$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]')"
                issue="$(jq -r --arg r "$repo_lower" '
                    [ .closingIssuesReferences[]?
                      | select(((.repository.owner.login + "/" + .repository.name) | ascii_downcase) == $r)
                      | .number ] | unique | if length == 1 then .[0] else empty end
                ' <<<"$pr_meta" 2>/dev/null || true)"
            fi
        fi
    fi
}

rc=0
verdict="$("$gate" check "${gate_args[@]}")" || rc=$?
printf '%s\n' "$verdict"
if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 1 ] && jq -e '.condition == "pr-not-draft"' <<<"$verdict" >/dev/null 2>&1; then
        if jq -e --arg head "$head" '(.promotion.head == $head) or any(.takeover_history[]?; .kind == "promotion" and .head == $head)' "$record/run.json" >/dev/null; then
            exit 12
        fi
        echo 'BLOCKER: unrecorded promotion; use the unexplained-promotion procedure' >&2
        exit 17
    fi
    if [ "$rc" -eq 1 ]; then
        gate_cond="$(jq -r '.condition // empty' <<<"$verdict" 2>/dev/null || true)"
        case "$gate_cond" in
        checks-failing | changes-requested | codex-not-clean | finder-not-clean | threads-unanswered | threads-new-follow-up | threads-edited-since-reply | merge-ready-behind)
            resolve_issue_and_branch
            if [ -n "$issue" ]; then
                "$lifecycle_sh" unpromote --repo "$repo" --issue "$issue" --pr "$pr" \
                    ${branch:+--branch "$branch"} --skip-cross-repository >&2 || true
            fi
            ;;
        esac
        exit 10
    fi
    exit 11
fi
gate_fingerprint="$(jq -er --arg head "$head" '
  select(.status == "pass" and .condition == "ready" and .head == $head)
  | .fingerprint | select(type == "string" and length > 0)' <<<"$verdict")" || exit 11
# The second fingerprint uses the check's list of status spans and reads none.
status_rules="$(jq -c '.status_rules // []' <<<"$verdict")" || exit 11

# Keep the complete passing verdict for both writer checks, not only its digest.
gate_document="$(mktemp)" || exit 11
trap 'rm -f "$gate_document"' EXIT
printf '%s\n' "$verdict" >"$gate_document"

# Each read is attempted once; failed or malformed evidence routes to undo.
read_scalars() {
    local value
    value="$(run_gh pr view "$pr" --repo "$repo" --json state,isDraft,headRefOid)" || return 1
    jq -e 'type == "object" and (.state | IN("OPEN", "CLOSED", "MERGED")) and
      (.isDraft | type == "boolean") and (.headRefOid | type == "string" and test("^[0-9a-f]{40}$"))' <<<"$value" >/dev/null || return 1
    printf '%s\n' "$value"
}
undo() {
    local snapshot
    # Even a failed mutation may have landed; issue exactly one inverse write.
    run_gh pr ready --undo "$pr" --repo "$repo" >&2 || true
    if snapshot="$(read_scalars)" && jq -e '.state == "OPEN" and .isDraft == true' <<<"$snapshot" >/dev/null; then
        echo "BLOCKER: $reason; confirmed draft on $(jq -r .headRefOid <<<"$snapshot")" >&2
        exit "$undo_code"
    fi
    echo "BLOCKER: $reason; remote state indeterminate after one undo; no second undo" >&2
    exit 14
}
# Rehearse the exact writer mutation before notifying reviewers. The real
# writer repeats every check after the remote mutation; this read-only check
# is only a pre-mutation refusal boundary.
promoted_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || exit 11
if ! node "$support_dir/run-record.mjs" "$writer_command" ${writer_args[@]+"${writer_args[@]}"} --check \
    --slate "$slate" --session "$session" --owner-token "$owner_token" --run-id "$run_id" \
    --head "$head" --fingerprint "$gate_fingerprint" --gate "$gate_document" --at "$promoted_at"; then
    echo 'BLOCKER: promotion precheck refused; no promotion attempted' >&2
    exit 16
fi
resolve_issue_and_branch
if [ -z "$issue" ] || [ -z "$branch" ]; then
    echo 'BLOCKER: cannot resolve issue or branch for lifecycle-labels promote precheck; no promotion attempted' >&2
    exit 16
fi
if ! "$lifecycle_sh" promote --check --repo "$repo" --issue "$issue" --pr "$pr" --branch "$branch" \
    --check-result "$gate_document" --head "$head" --skip-cross-repository >&2; then
    echo 'BLOCKER: promotion label precheck refused; no promotion attempted' >&2
    exit 16
fi
# Keep every PR run on this head, including older runs of the same workflow.
list_runs() {
    "$timeout_bin" -k 1 "${1:-60}" gh api --paginate --slurp "repos/$repo/actions/runs?head_sha=$head&per_page=100" |
        jq -ce --arg head "$head" '
          [.[].workflow_runs[]] as $rows | ($rows | length) as $n |
          if length == 0 or $n >= 1000 or any(.[]; .total_count != $n or (.workflow_runs | type != "array"))
            or ($rows | unique_by(.id) | length) != $n or
            any($rows[]; .head_sha != $head or (.event | type != "string") or
              (.id | type != "number") or (.run_attempt | type != "number"))
          then error("incomplete workflow run list") else
            $rows | map(select(.event | IN("pull_request","pull_request_target"))) | INDEX(.id)
          end'
}
notice_ids() {
    run_gh api --paginate --slurp "repos/$repo/$1" |
        jq -ce 'select(length > 0 and all(.[]; type == "array")) | add | map(.id) | select(all(.[]; type == "number"))'
}
poll_runs() {
    local start end sample left result
    start=$(date +%s) || return 1
    end=$((start + 300))
    reason='no complete run list before deadline'
    while (($(date +%s) + 10 < end)); do
        sleep 10 || return 1
        sample=$(date +%s) || return 1
        left=$((end - sample))
        ((left > 0)) || break
        list_runs "$((left < 60 ? left : 60))" >"$activity.next" || continue
        result="$(jq -ce --slurpfile old "$activity.runs" --slurpfile seen "$activity.seen" --slurpfile gate "$gate_document" '
          . as $runs | [to_entries[] | select($old[0][.key] == null) | .value] as $new |
          if any($seen[0] | to_entries[]; $runs[.key].run_attempt != .value.run_attempt) or any($new[]; .run_attempt != 1)
          then {error:"run vanished or restarted"} else
            {error:first(($new[] | if (.path as $p | $gate[0].expected_activity.workflows | index($p) == null)
              then "unlisted workflow \(.path)" elif .status == "completed" and (.conclusion | IN("success","skipped") | not)
              then "\(.path) ended with \(.conclusion)" else empty end), null),
             waiting:any($new[]; .status != "completed"), runs:[$new[] | "\(.path) \(.id)"]} end' "$activity.next")" || return 1
        mv "$activity.next" "$activity.seen" || return 1
        (($(date +%s) < end)) || break
        reason=$(jq -r '.error // (if .waiting then "runs still going at deadline" else "no complete run list before deadline" end)' <<<"$result")
        jq -e '.error == null' <<<"$result" >/dev/null || return 1
        ((sample >= start + 30)) || continue
        jq -e '.waiting == false' <<<"$result" >/dev/null || continue
        run_summary=$(jq -r '.runs | join(", ")' <<<"$result")
        return
    done
    return 1
}
block_activity() {
    echo "BLOCKER: $1; no promotion attempted" >&2
    exit 16
}
activity= full_fingerprint=
if jq -e '.expected_activity' "$gate_document" >/dev/null; then
    conflict=$(jq -r '.activity_conflict // empty' "$gate_document")
    [ -z "$conflict" ] || block_activity "required finder $conflict matches a listed notice actor or lacks completion.actor_id in the finder list under [stage.integration]"
    activity_base=$(jq -er '.activity_base | select(test("^[0-9a-fA-F]{40}$"))' "$gate_document") || block_activity 'cannot read activity base'
    paths=$(jq -r '.expected_activity.workflows[]' "$gate_document") || block_activity 'cannot read workflow paths'
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        content=$(run_gh api "repos/$repo/contents/$path?ref=$activity_base" --jq '.content | @base64d') || block_activity "cannot read workflow at base for $path"
        if ! awk '
          {sub(/#.*/, ""); if ($0 ~ /^[[:space:]]*$/) next}
          block && /^[[:space:]]*-[[:space:]]+/ {sub(/^[[:space:]]*-[[:space:]]+/, ""); if (ready($0)) found=1; next}
          {block = /^[[:space:]]*types:[[:space:]]*$/}
          /^[[:space:]]*types:[[:space:]]*\[.*\][[:space:]]*$/ {
            sub(/^[^[]*\[/, ""); sub(/\][[:space:]]*$/, ""); n=split($0,a,","); for(i=1;i<=n;i++) if(ready(a[i])) found=1}
          function ready(s) {return s ~ /^[[:space:]]*(ready_for_review|"ready_for_review"|\047ready_for_review\047)[[:space:]]*$/}
          END {exit !found}' <<<"$content"; then
            block_activity "ready_for_review not declared at base in a form that is understood for $path"
        fi
    done <<<"$paths"
    work=$(mktemp -d) || block_activity 'cannot create baseline directory'
    activity=$work/activity
    trap 'rm -f "$gate_document" && rm -rf "$work"' EXIT
    list_runs >"$activity.runs" || block_activity 'cannot read workflow run baseline'
    cp "$activity.runs" "$activity.seen" || block_activity 'cannot save workflow run baseline'
    reviews='[]' comments='[]'
    if jq -e '.expected_activity.notices | length > 0' "$gate_document" >/dev/null; then
        reviews=$(notice_ids "pulls/$pr/reviews") || block_activity 'cannot read review baseline'
        comments=$(notice_ids "issues/$pr/comments") || block_activity 'cannot read comment baseline'
    fi
    printf '%s\n' "$reviews" "$comments" | jq -s --slurpfile gate "$gate_document" \
        '{expected_activity:$gate[0].expected_activity,old:{review:.[0],comment:.[1]}}' >"$activity" || block_activity 'cannot save notice baseline'
fi
ready_rc=0
run_gh pr ready "$pr" --repo "$repo" >&2 || ready_rc=$?
undo_code=13
reason='post-promotion readback mismatch or unknown'
if [ "$ready_rc" -ne 0 ]; then
    reason="ready command failed (exit $ready_rc)"
    undo_code=15
fi
scalars="$(read_scalars)" || undo
if ! jq -e --arg head "$head" '.state == "OPEN" and .isDraft == false and .headRefOid == $head' <<<"$scalars" >/dev/null; then
    undo
fi
read_fingerprint() {
    fingerprint="$("$gate" fingerprint --repo "$repo" --pr "$pr" --status-rules "$status_rules" ${activity:+--promotion-activity "$activity"})" || return 1
    jq -e --arg fp "$gate_fingerprint" '.status == "fingerprint" and .fingerprint == $fp' <<<"$fingerprint" >/dev/null || return 1
    [ -z "$activity" ] || full_fingerprint="$(jq -er '.full_fingerprint | select(length > 0)' <<<"$fingerprint")"
}
if [ -n "$activity" ]; then
    [ "$ready_rc" -eq 0 ] || undo
    poll_runs || undo
    reason='base moved or head and base could not be confirmed after polling'
    "$gate" behind --repo "$repo" --pr "$pr" | jq -e --arg head "$head" '.head == $head' >/dev/null || undo
    reason='post-promotion readback mismatch or unknown'
fi
read_fingerprint || undo
# This read MUST follow the fingerprint, which deliberately excludes the head.
scalars="$(read_scalars)" || undo
jq -e --arg head "$head" '.state == "OPEN" and .isDraft == false and .headRefOid == $head' <<<"$scalars" >/dev/null || undo
if [ "$ready_rc" -ne 0 ]; then
    reason="ready command failed (exit $ready_rc)"
    undo_code=15
    undo
fi
[ -z "$activity" ] || promoted_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || undo
if ! node "$support_dir/run-record.mjs" "$writer_command" ${writer_args[@]+"${writer_args[@]}"} \
    --slate "$slate" --session "$session" --owner-token "$owner_token" --run-id "$run_id" \
    --head "$head" --fingerprint "$gate_fingerprint" --gate "$gate_document" --at "$promoted_at"; then
    # Accept only an exact lost-response success, including the submitted time.
    if ! jq -e --arg head "$head" --arg fp "$gate_fingerprint" --arg at "$promoted_at" '
      (.outcome == "ready-for-review" and .promotion ==
      {head:$head,gate_fingerprint:$fp,promoted_at:$at}) or
      any(.takeover_history[]?; .kind == "promotion" and .head == $head and
        .gate_fingerprint == $fp and .at == $at)' "$record/run.json" >/dev/null; then
        reason='promotion record write refused'
        undo
    fi
fi
check_promoted_gate() {
    local out_file="$1" gate_rc=0 cond="" verdict=""
    verdict="$("$gate" promoted "${gate_args[@]}")" || gate_rc=$?
    cond="$(jq -r '.condition // empty' <<<"$verdict" 2>/dev/null || true)"
    if [ "$gate_rc" -ne 0 ] || ! jq -e --arg head "$head" \
        'type == "object" and .status == "pass" and .condition == "promoted" and .head == $head and (.fingerprint | type == "string" and length > 0)' \
        <<<"$verdict" >/dev/null 2>&1; then
        promoted_fail_cond="${cond:-exit $gate_rc}"
        return 1
    fi
    if [ -n "$activity" ] && ! jq -e --arg full "$full_fingerprint" '.fingerprint == $full' <<<"$verdict" >/dev/null; then
        promoted_fail_cond=content-moved
        return 1
    fi
    if [ -n "$out_file" ]; then
        printf '%s\n' "$verdict" >"$out_file"
    fi
    return 0
}
verify_promoted_gate() {
    check_promoted_gate "$1" && return 0
    # Moved content earns one more check if the filtered digest still matches the draft.
    [ -n "$activity" ] && [ "$promoted_fail_cond" = content-moved ] &&
        read_fingerprint && check_promoted_gate "$1"
}
abort_post_record_readiness() {
    local reason_msg="$1" withdrawn="readiness withdrawn"
    "$lifecycle_sh" unpromote --repo "$repo" --issue "$issue" --pr "$pr" \
        --branch "$branch" --skip-cross-repository >&2 ||
        withdrawn='UNPROMOTE FAILED: remove merge-ready by hand'
    echo "BLOCKER: promotion recorded, but ${reason_msg}; ${withdrawn}" >&2
    exit 11
}
promoted_gate_document="$(mktemp)" || exit 11
trap 'rm -f "$gate_document" "$promoted_gate_document"; if [ -n "$activity" ]; then rm -rf "$work"; fi' EXIT
promoted_fail_cond=""
if ! verify_promoted_gate "$promoted_gate_document"; then
    abort_post_record_readiness "fresh promoted gate check failed ($promoted_fail_cond)"
fi
if ! "$lifecycle_sh" promote --repo "$repo" --issue "$issue" --pr "$pr" --branch "$branch" \
    --check-result "$promoted_gate_document" --head "$head" --skip-cross-repository >&2; then
    abort_post_record_readiness "lifecycle-labels.sh promote failed to apply or verify merge-ready"
fi
if ! verify_promoted_gate ""; then
    abort_post_record_readiness "post-label promoted gate check failed ($promoted_fail_cond)"
fi
if [ -n "$activity" ]; then printf 'Expected activity: notices [%s], runs [%s]\n' "$(jq -r '.notices | join(", ")' <<<"$fingerprint")" "$run_summary" >&2; fi
printf 'Promoted and recorded %s#%s at %s\n' "$repo" "$pr" "$head"
