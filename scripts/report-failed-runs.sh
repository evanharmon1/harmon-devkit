#!/usr/bin/env bash
# report-failed-runs.sh — keep one rolling issue about unattended workflow runs
# that fail on the default branch.
#
# Run by .github/workflows/report-failed-runs.yml after every finished run of a
# watched workflow. The event only says "look again": each call reads the newest
# runs of every watched workflow, so after a lost event the status is right
# again with the next one. A message about a recovery in between can be missing.
#
# A workflow has two series, because a push and a nightly run can run different
# jobs: "push", and "scheduled" for schedule and repository_dispatch. A run
# counts when it is in a series, on the default branch, and from this repository
# (a fork may name its branch like the default branch). A person watches a
# workflow_dispatch run, so it does not count. The newest run that failed or
# succeeded is the result of its series; a cancelled or skipped run says nothing.
#
# The issue's hidden state line records the result of each series that failed. A
# record changes only through a result with the same or a higher run id, and for
# the same run not through an earlier attempt: an older success, an empty list or
# a missing workflow is no recovery. A record leaves without a success only when
# its workflow is no longer in the watched list.
#
# Everything is read and checked before anything is written. Only a new issue or
# a comment notifies people, so a comment is written when a series starts to
# fail and when the last one has recovered, never for a repeat.
#
# At the same two moments it hands a short plain text to the next step of the
# workflow, as the step outputs `message` and `urgent`. They are written last, so
# there is no message about something that the issue does not show. `urgent` is
# true when a workflow that has just started to fail is marked in the watched
# list, with `# urgent` behind its name.
#
# Usage: report-failed-runs.sh            read the state and write the issue
#        report-failed-runs.sh --watched  print the watched workflow names
#        report-failed-runs.sh --urgent   print those that are marked as urgent
#
# Environment: GH_TOKEN (issues: write, actions: read), GITHUB_REPOSITORY,
# GITHUB_SERVER_URL, DEFAULT_BRANCH, MENTION (a user or org/team, without the
# @), RUN_ID (the run that triggered this one), RETRY_PAUSE (seconds, default 5),
# GITHUB_OUTPUT (without it there are no outputs).
#
# Names, branches and titles from the API are data: they reach jq as values and
# are rendered inside code spans. Must stay portable to bash 3.2 and BSD tools.
set -euo pipefail
cd "$(dirname "$0")/.."

workflow_file=.github/workflows/report-failed-runs.yml

die() {
    echo "::error title=report-failed-runs::$*" >&2
    exit 1
}

# watched [urgent] — the `workflows:` list of the reporting workflow is the only
# watched list; "urgent" leaves out the names without the mark.
watched() {
    awk -v only="${1:-}" '
        /^[[:space:]]*(#|$)/ { next }
        /^    workflows:[[:space:]]*$/ { on = 1; next }
        on && /^[[:space:]]+- / {
            sub(/^[[:space:]]+- +/, "")
            entry = $0
            if (sub(/^"/, "")) sub(/"[[:space:]]*(#.*)?$/, "")
            else if (sub(/^\047/, "")) sub(/\047[[:space:]]*(#.*)?$/, "")
            else { sub(/[[:space:]]+#.*$/, ""); sub(/[[:space:]]+$/, "") }
            # What stands behind the name, and behind its closing quote.
            comment = substr(entry, length($0) + 1 + (entry ~ /^["\047]/ ? 2 : 0))
            if (only == "" || comment ~ /^[[:space:]]+# urgent[[:space:]]*$/) print
            next
        }
        on { exit }
    ' "$workflow_file"
}

case "${1:-}" in
--watched)
    watched
    exit 0
    ;;
--urgent)
    watched urgent
    exit 0
    ;;
esac

for required in GITHUB_REPOSITORY GITHUB_SERVER_URL DEFAULT_BRANCH MENTION RUN_ID; do
    [ -n "${!required:-}" ] || die "$required is required"
done
repo="$GITHUB_REPOSITORY"

work="$(mktemp -d "${TMPDIR:-/tmp}/report-failed-runs.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# read_json OUT CHECK ARGS... — GET into OUT until CHECK holds, a jq condition
# over the array of returned documents (one per page); three tries.
read_json() {
    local out="$1" check="$2" try
    shift 2
    for try in 1 2 3; do
        [ "$try" = 1 ] || sleep "${RETRY_PAUSE:-5}"
        if gh api --method GET "$@" >"$out" </dev/null &&
            jq -s -e "length > 0 and ($check)" "$out" >/dev/null 2>&1; then
            return 0
        fi
    done
    die "no usable answer from the GitHub API ($*); nothing was changed"
}

run_check='(.id | type) == "number" and (.workflow_id | type) == "number"
    and (.run_attempt | type) == "number" and (.event | type) == "string" and has("conclusion")'

# ── Read ─────────────────────────────────────────────────────────────

watched >"$work/names"
watched urgent >"$work/urgent"
[ -s "$work/names" ] || die "$workflow_file lists no watched workflow"
read_json "$work/event" ".[0] | $run_check" "repos/$repo/actions/runs/$RUN_ID"
read_json "$work/workflows" 'all(.[]; (.workflows | type) == "array")' \
    --paginate "repos/$repo/actions/workflows?per_page=100"
jq -s -e --slurpfile event "$work/event" 'any(.[].workflows[]; .id == $event[0].workflow_id)' \
    "$work/workflows" >/dev/null || die "GitHub does not list the workflow of run $RUN_ID; nothing was changed"

jq -r --rawfile names "$work/names" '
    .workflows[] | select(.name as $name | $names | split("\n") | index([$name])) | .id
' "$work/workflows" >"$work/ids"
: >"$work/runs"
while IFS= read -r id; do
    read_json "$work/list" ".[0].workflow_runs | type == \"array\" and all(.[]; $run_check)" \
        "repos/$repo/actions/workflows/$id/runs" -f "branch=$DEFAULT_BRANCH" -f per_page=100
    cat "$work/list" >>"$work/runs"
done <"$work/ids"

# The lists may lag behind the event, so the triggering run replaces its entry
# or is added. Run ids only grow, also when a workflow's file is renamed.
jq -n --slurpfile lists "$work/runs" --slurpfile event "$work/event" \
    --slurpfile workflows "$work/workflows" --arg branch "$DEFAULT_BRANCH" '
    ([$workflows[].workflows[] | {key: (.id | tostring), value: .name}] | from_entries) as $names
    | [($lists[].workflow_runs[] | select(.id != $event[0].id)), $event[0]]
    | map(select(.head_branch == $branch)
        | select(.repository.id != null and .head_repository.id == .repository.id)
        | (if .event == "push" then "push"
            elif .event == "schedule" or .event == "repository_dispatch" then "scheduled"
            else empty end) as $series
        | {key: "\($names[.workflow_id | tostring]) (\($series))", run: .id,
            attempt: .run_attempt, conclusion, sha: (.head_sha // "none")})
    | sort_by(.key, -.run)
' >"$work/counted"
jq -r '.[] | [(.key | @base64), .run, .attempt, .conclusion // "none"] | @tsv' "$work/counted" >"$work/order"

decided=""
: >"$work/results"
while IFS=$'\t' read -r key run attempt conclusion; do
    [ "$key" != "$decided" ] || continue
    while :; do
        case "$conclusion" in success | failure | timed_out | startup_failure) break ;; esac
        # An attempt that is still running, or was cancelled, leaves the attempt
        # before it in force: re-running a failed run is not a recovery.
        [ "$attempt" -gt 1 ] || continue 2
        attempt=$((attempt - 1))
        read_json "$work/attempt" ".[0] | $run_check" "repos/$repo/actions/runs/$run/attempts/$attempt"
        conclusion="$(jq -r '.conclusion // "none"' "$work/attempt")"
    done
    decided="$key"
    echo '{"jobs": []}' >"$work/jobs"
    [ "$conclusion" = success ] ||
        read_json "$work/jobs" 'all(.[]; (.jobs | type) == "array")' \
            --paginate "repos/$repo/actions/runs/$run/attempts/$attempt/jobs?per_page=100"
    # GitHub fails a run whose job it cancelled itself (no runner, for example),
    # so a run without a failed job names its cancelled ones.
    jq -s -c --argjson run "$run" --argjson attempt "$attempt" --arg conclusion "$conclusion" '
        [.[].jobs[] | {name: (.name // "" | tostring), conclusion}]
        | map(select(.conclusion == "failure" or .conclusion == "timed_out")) as $failed
        | {run: $run, attempt: $attempt, state: (if $conclusion == "success" then "passing" else "failing" end),
            jobs: (if $failed != [] then $failed else map(select(.conclusion == "cancelled")) end)}
    ' "$work/jobs" >>"$work/results"
done <"$work/order"

read_json "$work/issues" 'all(.[]; type == "array")' \
    --paginate "repos/$repo/issues?state=open&creator=github-actions%5Bbot%5D&per_page=100"

# ── Decide ───────────────────────────────────────────────────────────

# The issue is ours by its author and by the marker at the start of a line with
# the state line directly below it, so an issue that only quotes the marker is
# not. The state line is base64, so no name can end the comment; a damaged one
# reads as no records.
jq -n --slurpfile pages "$work/issues" --slurpfile results "$work/results" \
    --slurpfile counted "$work/counted" --rawfile names "$work/names" \
    --rawfile urgent "$work/urgent" --arg repo "$repo" \
    --arg mention "$MENTION" --arg branch "$DEFAULT_BRANCH" \
    --arg base "$GITHUB_SERVER_URL/$repo" --arg source "$workflow_file" '
    "<!-- harmon:failed-runs -->" as $marker
    | def code: gsub("[\\p{C}`]+"; " ") | .[0:100] | "`" + (if test("[^ ]") then . else "?" end) + "`";
    def job_list:
        if . == [] then "none (the run failed before a job could)"
        else (.[0:10] | map((.name | code) + (if .conclusion == "failure" then "" else " (\(.conclusion))" end)) | join(", "))
            + (if length > 10 then " and \(length - 10) more" else "" end)
        end;
    def valid: type == "object" and (.run | type) == "number" and (.attempt | type) == "number" and (.state == "passing"
        or (.state == "failing" and (.sha | type) == "string" and (.jobs | type) == "string"));
    def line: "- \(.name | code) (\(.series)): "
        + (if .state == "failing" then "" else "passed in " end)
        + "[run \(.run)](\($base)/actions/runs/\(.run))"
        + (if .state == "failing" then " at commit [\(.sha[0:12] | code)](\($base)/commit/\(.sha))\n  - failed jobs: \(.jobs)" else "" end);
    def lines: map(line + "\n") | join("");
    # The short text for a chat: names in one line each and cut, at most three
    # jobs and five series. The rest is in the issue.
    def plain: gsub("[\\p{C}\\p{Zl}\\p{Zp}]+"; " ") | .[0:60] | if test("[^ ]") then . else "?" end;
    def some($max; $separator): (.[0:$max] | join($separator))
        + (if length > $max then "\($separator)and \(length - $max) more" else "" end);
    def short_jobs:
        if . == [] then "none (the run failed before a job could)"
        else map((.name | plain) + (if .conclusion == "failure" then "" else " (\(.conclusion))" end)) | some(3; ", ")
        end;
    def short: "\(.name | plain) (\(.series)): \($base)/actions/runs/\(.run)"
        + (if .state == "failing" then "\nFailed jobs: \(.short_jobs)" else "" end);
    def text($title): {title: "\($repo): \($title)", lines: (map(short) | some(5; "\n"))};
    def section($heading): if . == [] then "" else "\n## \($heading)\n\n" + lines end;

    ([$pages[][]
        | select(.user.login == "github-actions[bot]" and .user.type == "Bot" and .pull_request == null)
        | select((.body // "") | test("(^|\n)" + $marker + "\r?\n<!-- harmon:failed-runs:state "))]
        | sort_by(.number) | .[0]) as $issue
    | (($issue.body // "") | gsub("\r"; "")) as $old
    | ([$old | match("<!-- harmon:failed-runs:state ([A-Za-z0-9+/=]+) -->").captures[0].string][0] // ""
        | try (@base64d | fromjson | with_entries(select(.value | valid))) catch {}) as $records
    | ([$results[] as $result | $counted[0][] | select(.run == $result.run)
        | {key, value: ($result + {sha, jobs: ($result.jobs | job_list), short_jobs: ($result.jobs | short_jobs)})}] | from_entries) as $now
    | [$names | split("\n")[] | select(. != "") as $name | ("push", "scheduled") as $series
        | "\($name) (\($series))" as $key | $records[$key] as $was
        | (if $now[$key] == null or ($was != null and (($now[$key] | [.run, .attempt]) < [$was.run, $was.attempt]
                or ($was.state == "passing" and $now[$key].state == "passing")))
            then $was else $now[$key] end)
        | select(.state == "failing" or $was != null)
        | . + {key: $key, name: $name, series: $series, new: ($was.state != "failing"),
            urgent: ($urgent | split("\n") | index([$name]) != null)}] as $series
    | ($series | map(select(.state == "failing"))) as $failing
    | ($series | map(select(.state == "passing"))) as $recovered
    | ($series | map({key, value: (if .state == "failing" then {state, run, attempt, sha, jobs} else {state, run, attempt} end)})
        | from_entries | tojson | @base64) as $state
    | ($marker + "\n<!-- harmon:failed-runs:state \($state) -->\n"
        + "@\($mention): this issue tracks workflows that run unattended on \($branch | code).\n"
        + ($failing | section("Failing")) + ($recovered | section("Recovered"))
        + "\nThe body is rewritten by \($source | code) after every watched run. The issue closes itself"
        + " when nothing in it fails any more. Comments are never touched.\n") as $body
    | ($failing | map(select(.new))) as $new
    | {
        number: $issue.number,
        failing: ($failing | length),
        new: ($new | length),
        changed: (($old | sub("\n+$"; "")) != ($body | sub("\n+$"; ""))),
        create: {title: "(ci): Unattended workflow runs are failing on the default branch", body: $body},
        update: {body: $body},
        close: {state: "closed", state_reason: "completed", body: $body},
        started: {body: "@\($mention): started to fail on \($branch | code):\n\n\($new | lines)"},
        finished: {body: "@\($mention): nothing that is watched fails on \($branch | code) any more.\n\n\($recovered | lines)"},
        # The urgent ones first, so that a cut takes away the others.
        message: (if $new != [] then $new | sort_by(.urgent | not) | text("started to fail on \($branch | plain)")
            elif $issue != null and $failing == [] then $recovered | text("nothing that is watched fails on \($branch | plain) any more")
            else null end),
        urgent: any($new[]; .urgent)
    }
' >"$work/plan" || die "could not work out the state; nothing was changed"

# ── Write ────────────────────────────────────────────────────────────

# send METHOD PATH KEY — the plan's KEY object is the request body.
send() {
    jq -c ".$3" "$work/plan" >"$work/payload"
    gh api --method "$1" "$2" --input "$work/payload" >"$work/answer" || die "could not write the rolling issue ($1 $2)"
}

# hand_over — the message for the next step. It has several lines and holds names
# from outside, so its end is marked by a word that nobody can know before.
hand_over() {
    [ -n "${GITHUB_OUTPUT:-}" ] && [ "$(jq -r '.message != null' "$work/plan")" = true ] || return 0
    local delimiter
    delimiter="end-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    jq -r --arg issue "$GITHUB_SERVER_URL/$repo/issues${number:+/$number}" --arg delimiter "$delimiter" '
        "urgent=\(.urgent)", "message<<\($delimiter)", .message.title, "Details: \($issue)", .message.lines, $delimiter
    ' "$work/plan" >>"$GITHUB_OUTPUT"
}

number="$(jq -r '.number // ""' "$work/plan")"
failing="$(jq -r .failing "$work/plan")"
if [ -z "$number" ] && [ "$failing" -eq 0 ]; then
    echo "Nothing that is watched is failing."
elif [ -z "$number" ]; then
    send POST "repos/$repo/issues" create
    number="$(jq -r '.number | numbers' "$work/answer" 2>/dev/null || true)"
    echo "Opened the rolling issue: $failing failing."
elif [ "$failing" -eq 0 ]; then
    # Close first: a lost all-clear is better than one that outlives its truth.
    send PATCH "repos/$repo/issues/$number" close
    send POST "repos/$repo/issues/$number/comments" finished
    echo "Closed #$number: nothing fails any more."
else
    # Comment first: if the update fails, the next event repeats the message
    # instead of losing it.
    if [ "$(jq -r .new "$work/plan")" -gt 0 ]; then
        send POST "repos/$repo/issues/$number/comments" started
    fi
    if [ "$(jq -r .changed "$work/plan")" = true ]; then
        send PATCH "repos/$repo/issues/$number" update
    fi
    echo "#$number is current: $failing failing."
fi
hand_over
