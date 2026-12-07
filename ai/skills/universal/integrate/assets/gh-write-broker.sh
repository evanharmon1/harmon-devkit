#!/usr/bin/env bash
# gh-write-broker.sh — the integrator's only permitted GitHub writes, each
# validated to post EXACTLY one thing, nothing else configurable.
#
# specs/dev-flow-v2.md's role-write contract: "every permitted external write
# goes through a broker script that validates its one action" — this is that
# broker for the writes ai/agents/integrator.md §4 and §6 make: the
# `@codex review` trigger and an inline-thread reply. Unlike gh-ro.sh (a
# structurally read-only front door that vets and forwards a caller-chosen
# endpoint), this wrapper does not forward a caller-chosen body or endpoint
# shape at all — each subcommand has its own fixed endpoint template and its
# own narrow body source, so there is no argument that could turn "post this
# reply" into "post anything else."
#
# Deliberately NOT a subcommand here: posting a new top-level PR conversation
# comment. specs/dev-flow-v2.md's role-write table authorizes the integrator
# for exactly "the Codex trigger comment; thread replies of given text" —
# a top-level comment is neither; disposing a badged finding with no inline
# thread is the orchestrating skill's own `settle` write (ai/skills/
# universal/integrate/SKILL.md §2), never delegated to this agent (review
# round 2 gauntlet challenge, harmon-devkit#639: an earlier revision of this
# broker carried a `top-level` subcommand that exceeded that boundary).
#
# This script does not, by itself, restrict which tools the dispatching
# harness lets the integrator invoke (ai/agents/integrator.md carries no
# `tools:`/`allowed-tools:` frontmatter — see its own note on why, and on the
# open question that leaves for a harness that cannot enforce this at
# dispatch time). What it does mean: an integrator that follows its own
# instructions, rather than calling `gh api` directly, is mechanically
# narrower than the raw prefix — no method choice, no arbitrary endpoint, no
# arbitrary body beyond what each subcommand below accepts.
#
# Usage:
#   gh-write-broker.sh trigger --repo OWNER/REPO --pr N [--common-state]
#       Requires a reserved cycle in the current checkout's git directory,
#       re-checks the open draft PR and reserved head, posts the hardcoded
#       body, and attaches the created comment. Prints its bare integer id.
#       Adopts one matching post-reservation trigger instead of posting again;
#       multiple matches are an anomaly. Report exit 3 with the trigger id;
#       a re-run adopts it only while reservation and PR state still match.
#   gh-write-broker.sh trigger --finder SLUG --repo OWNER/REPO --pr N
#       Posts the finder's trigger body (from the trusted registry at the
#       PR's merge-base commit) to the PR. The body is resolved from the
#       registry, never from a caller flag — constraint C1.
#   gh-write-broker.sh request-review --finder SLUG --repo OWNER/REPO --pr N
#       Requests the finder's reviewer login (from the trusted registry) as
#       a PR reviewer. For requested-reviewer finders (e.g. copilot-cloud).
#   gh-write-broker.sh reply --repo OWNER/REPO --pr N --comment-id ID --body-file FILE
#       Posts FILE's exact byte content as a reply within that inline review
#       comment's thread.
#
# `reply` takes its body from a FILE, never a flag value or
# stdin freeform text — matching ai/agents/integrator.md §6's own file-based
# posting (never a heredoc: contributor-controlled review text can contain
# any line, including one that would terminate a heredoc early and hand the
# remainder to the shell). The file must exist and be non-empty; this script
# never synthesizes or edits its content.
#
# Exit codes: 2 for a refusal or usage error; 3 when a trigger exists but
# attachment failed; otherwise `gh api`'s own.

# Shared with the checker's release command. Reject incomplete/malformed
# pagination instead of treating an unreadable trigger surface as empty.
reservation_trigger_candidates() {
    jq -ce --arg since "$1" '
        if type != "array" or
           any(.[]; type != "array") then error("invalid comment pages")
        else (add // []) end |
        if any(.[]; type != "object" or
            (.body | type != "string") or
            (.created_at | type != "string") or
            (.created_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$") | not) or
            (.id | type != "number") or
            (.user != null and (.user.id | type != "number")))
        then error("invalid comment") else . end |
        map(select(
            (.body | gsub("^[[:space:]]+|[[:space:]]+$"; "")) == "@codex review"
            and .created_at >= $since))'
}

# Shared atomic state writer for the checker and broker.
write_state() {
    local destination=$1 payload=$2 temporary
    mkdir -p "$(dirname "$destination")" || return 1
    temporary=$(mktemp "${destination}.tmp.XXXXXX") || return 1
    if printf '%s\n' "$payload" >"$temporary" && chmod 600 "$temporary" && mv "$temporary" "$destination"; then
        return 0
    fi
    rm -f "$temporary"
    return 1
}

# One timeout primitive for checker reads and broker calls under the cycle lock.
bounded_gh_call() {
    local timeout_command=$1 budget=$2
    shift 2
    "$timeout_command" -k 1 "$budget" "$@"
}

# Returns diagnostic text for a failed state-lock acquisition.
# Never modifies the filesystem, takes a lock, or invokes mkdir.
state_lock_diagnosis() {
    local lock_path=$1
    local system_err=${2:-}
    local parent_err=${3:-}

    if [ -d "$lock_path" ]; then
        local lock_pid lock_mtime lock_now lock_age lock_holder
        lock_pid=$(cat "$lock_path/pid" 2>/dev/null || true)
        lock_mtime=$(stat -c %Y "$lock_path" 2>/dev/null ||
            stat -f %m "$lock_path" 2>/dev/null || true)
        lock_now=$(date -u '+%s')
        lock_age=unknown
        if grep -Eq '^[0-9]+$' <<<"$lock_mtime" &&
            [ "$lock_now" -ge "$lock_mtime" ]; then
            lock_age="$((lock_now - lock_mtime))s"
        fi
        lock_holder=${lock_pid:-unknown}
        printf 'lock-held: holder_pid=%s age=%s; inspect and remove manually only when safe\n' \
            "$lock_holder" "$lock_age"
        return 0
    fi

    local parent ancestor error_class
    parent=$(dirname "$lock_path")
    ancestor="$parent"
    while [ ! -e "$ancestor" ] && [ -n "$ancestor" ] && [ "$ancestor" != "/" ] && [ "$ancestor" != "." ]; do
        ancestor=$(dirname "$ancestor")
    done

    if { [ -e "$lock_path" ] || [ -L "$lock_path" ]; } && [ ! -d "$lock_path" ]; then
        error_class="not-a-directory"
    elif { [ -e "$ancestor" ] || [ -L "$ancestor" ]; } && [ ! -d "$ancestor" ]; then
        error_class="not-a-directory"
    elif [ -d "$ancestor" ] && { [ ! -w "$ancestor" ] || [ ! -x "$ancestor" ]; }; then
        error_class="not-writable"
    elif [ -d "$ancestor" ] && [ -w "$ancestor" ] && [ -x "$ancestor" ] && [ ! -e "$parent" ]; then
        error_class="missing-parent"
    else
        error_class="unknown"
    fi

    local system_msg=""
    if [ -n "$parent_err" ] && [ -n "$system_err" ] && [ "$parent_err" != "$system_err" ]; then
        system_msg="${parent_err}; ${system_err}"
    elif [ -n "$parent_err" ]; then
        system_msg="$parent_err"
    elif [ -n "$system_err" ]; then
        system_msg="$system_err"
    fi
    system_msg=$(printf '%s' "$system_msg" | tr '\n' ' ' | sed -e 's/[[:space:]]*$//')

    if [ -n "$system_msg" ]; then
        printf 'lock-inaccessible: path=%s error_class=%s: %s; inspect path and permissions\n' \
            "$lock_path" "$error_class" "$system_msg"
    else
        printf 'lock-inaccessible: path=%s error_class=%s; inspect path and permissions\n' \
            "$lock_path" "$error_class"
    fi
}

# Sourcing exports only helpers; no broker command or GitHub write runs.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    return 0
fi

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
    cat >&2 <<'EOF'
Usage:
  gh-write-broker.sh trigger --repo OWNER/REPO --pr N [--common-state]
  gh-write-broker.sh trigger --finder SLUG --repo OWNER/REPO --pr N
  gh-write-broker.sh request-review --finder SLUG --repo OWNER/REPO --pr N
  gh-write-broker.sh reply --repo OWNER/REPO --pr N --comment-id ID --body-file FILE

trigger (no --finder) requires a reserved cycle and an open draft on its head,
then posts the hardcoded body, attaches it, and prints the bare integer id.
One matching post-reservation trigger is adopted; multiple matches are refused.
Report exit 3 with the trigger id; a re-run adopts it only while reservation
and PR state still match.
trigger --finder posts the finder's trigger body from the trusted registry.
request-review --finder requests the finder's reviewer from the trusted registry.
reply posts a FILE's exact byte content to one inline thread.
No subcommand accepts a caller-supplied body on the command line.
EOF
    exit 2
}

refuse() {
    printf 'gh-write-broker: refused: %s\n' "$*" >&2
    exit 2
}

command -v gh >/dev/null 2>&1 || refuse "gh is required"
command -v jq >/dev/null 2>&1 || refuse "jq is required"

valid_repo() {
    grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' <<<"$1"
}

valid_uint() {
    grep -Eq '^[1-9][0-9]*$' <<<"$1"
}

valid_slug() {
    grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$' <<<"$1"
}

[ "$#" -gt 0 ] || usage
subcommand=$1
shift

repo=
pr=
comment_id=
body_file=
finder=
common_state=0

while [ "$#" -gt 0 ]; do
    case "$1" in
    --common-state)
        common_state=1
        shift
        ;;
    --repo | --pr | --comment-id | --body-file | --finder)
        [ "$#" -ge 2 ] || usage
        case "$1" in
        --repo) repo=$2 ;;
        --pr) pr=$2 ;;
        --comment-id) comment_id=$2 ;;
        --body-file) body_file=$2 ;;
        --finder) finder=$2 ;;
        esac
        shift 2
        ;;
    *) usage ;;
    esac
done

if [ "$common_state" -eq 1 ]; then
    [ "$subcommand" = trigger ] && [ -z "$finder" ] ||
        refuse "--common-state applies only to the Codex trigger"
fi

[ -n "$repo" ] || usage
[ -n "$pr" ] || usage
valid_repo "$repo" || refuse "invalid repository: $repo"
valid_uint "$pr" || refuse "invalid PR number: $pr"

resolve_profile() {
    local slug=$1
    valid_slug "$slug" || refuse "invalid finder slug: $slug"

    # shellcheck source=trusted-registry.sh
    . "$SCRIPT_DIR/trusted-registry.sh"

    local tmpdir
    tmpdir=$(mktemp -d -t broker-profile-XXXXXX)
    trap 'rm -rf "$tmpdir"' RETURN

    resolve_trusted_registry "$repo" "$pr" "$tmpdir/registry.json" ||
        refuse "cannot resolve trusted registry for $repo#$pr"
    resolve_finder_profile "$tmpdir/registry.json" "$slug" "$tmpdir/profile.json" ||
        refuse "cannot resolve finder profile for slug '$slug'"

    cat "$tmpdir/profile.json"
}

case "$subcommand" in
trigger)
    [ -z "$comment_id" ] && [ -z "$body_file" ] ||
        refuse "trigger takes no --comment-id or --body-file — its body is hardcoded"
    [ -z "$finder" ] || valid_slug "$finder" || refuse "invalid finder slug: $finder"
    state=$(git rev-parse --git-path "integrate-${finder:-codex}/$repo/$pr.json") ||
        refuse "cannot locate cycle state in the current checkout"
    if [ "$common_state" -eq 1 ]; then
        common=$(git rev-parse --git-common-dir) || refuse "cannot locate common Git directory"
        common=$(cd "$common" && pwd -P) || refuse "cannot resolve common Git directory"
        state="$common/integrate-codex/$repo/$pr.json"
    fi
    [ -f "$state" ] || refuse "cycle state is missing: $state"
    # Hold the checker lock through the POST. A release must not observe
    # an empty surface while this broker is about to create its trigger.
    timeout_bin=$(command -v timeout || command -v gtimeout) ||
        refuse "GNU timeout is required (coreutils; gtimeout on macOS)"
    gh_bin=$(command -v gh)
    # Registry resolution also calls this wrapper; no network call under the
    # lock can outlive the normal checker per-call budget.
    gh() {
        bounded_gh_call "$timeout_bin" 60 "$gh_bin" "$@"
    }
    trigger_lock="${state}.lock"
    if ! mkdir_err=$(mkdir "$trigger_lock" 2>&1); then
        diag=$(state_lock_diagnosis "$trigger_lock" "$mkdir_err")
        refuse "cycle state $diag"
    fi
    trap 'rm -f "$trigger_lock/pid"; rmdir "$trigger_lock" 2>/dev/null || true' EXIT
    printf '%s\n' "$$" >"$trigger_lock/pid"
    jq -e --arg repo "$repo" --argjson pr "$pr" '
        .phase == "reserved" and .repo == $repo and .pr == $pr and
        (.head | type == "string" and length > 0)
    ' "$state" >/dev/null || refuse "cycle state is not a matching reservation"
    reserved_head=$(jq -r '.head' "$state")
    if [ -z "$finder" ]; then
        jq -e '.reservation_id != null' "$state" >/dev/null ||
            refuse "legacy reservation has no identity; do not resume this reservation"
        reservation_id=$(jq -er '.reservation_id | select(type == "string" and test("^[0-9a-f]{32}$"))' "$state") ||
            refuse "reservation has no valid identity"
        reserved_at=$(jq -er '.reserved_at | select(type == "string" and length > 0)' "$state") ||
            refuse "reservation has no creation time"
        my_id=$(bounded_gh_call "$timeout_bin" 60 "$SCRIPT_DIR/gh-ro.sh" user --jq .id) ||
            refuse "cannot read the authenticated actor id"
        valid_uint "$my_id" || refuse "invalid authenticated actor id"
        top_level=$(bounded_gh_call "$timeout_bin" 60 "$SCRIPT_DIR/gh-ro.sh" --paginate --slurp "repos/$repo/issues/$pr/comments") ||
            refuse "cannot read existing triggers"
        floor=$(jq -er 'if .trigger_floor == null then "none" else .trigger_floor | select(type == "number" and . >= 0 and floor == .) end' "$state") ||
            refuse "invalid trigger floor"
        scan_since=$reserved_at
        [ "$floor" = none ] || scan_since='1970-01-01T00:00:00Z'
        candidates=$(reservation_trigger_candidates "$scan_since" <<<"$top_level" |
            jq -c --argjson my_id "$my_id" --arg floor "$floor" 'map(select(.user.id == $my_id and ($floor == "none" or .id > ($floor | tonumber))))') ||
            refuse "cannot classify existing triggers"
        candidate_count=$(jq -r 'length' <<<"$candidates")
        case "$candidate_count" in
        0)
            pr_now=$(gh pr view "$pr" --repo "$repo" --json state,isDraft,headRefOid) ||
                refuse "cannot re-read the PR before posting"
            jq -e --arg head "$reserved_head" '
                .state == "OPEN" and .isDraft == true and .headRefOid == $head
            ' <<<"$pr_now" >/dev/null || refuse "PR is not an open draft on the reserved head"
            # Persist intent under the checker lock before an uncertain POST.
            intent_payload=$(jq '.post_intent = true' "$state") && write_state "$state" "$intent_payload" ||
                refuse "cannot persist POST intent; no trigger was sent"
            trigger_id=$(gh api "repos/$repo/issues/$pr/comments" -f body='@codex review' --jq .id)
            ;;
        1)
            intent_payload=$(jq '.post_intent = true' "$state") && write_state "$state" "$intent_payload" ||
                refuse "cannot persist observed trigger; reservation remains unresolved"
            trigger_id=$(jq -r '.[0].id' <<<"$candidates")
            ;;
        *) refuse "anomaly: multiple matching triggers for this reservation" ;;
        esac
        rm -f "$trigger_lock/pid"
        rmdir "$trigger_lock"
        trap - EXIT
        if ! "$SCRIPT_DIR/check-codex-cloud-review.sh" attach --state "$state" \
            --trigger-id "$trigger_id" --reservation-id "$reservation_id" >/dev/null; then
            printf 'gh-write-broker: trigger comment %s exists but attach failed; report it; a re-run adopts it only while reservation and PR state still match\n' "$trigger_id" >&2
            exit 3
        fi
        printf '%s\n' "$trigger_id"
        exit 0
    fi
    profile=$(resolve_profile "$finder")
    mechanism=$(printf '%s' "$profile" | jq -r '.collection.trigger.mechanism')
    [ "$mechanism" = "review-comment" ] ||
        refuse "finder '$finder' uses mechanism '$mechanism', not review-comment — use request-review instead"
    trigger_body=$(printf '%s' "$profile" | jq -r '.collection.trigger.body')
    [ -n "$trigger_body" ] ||
        refuse "finder '$finder' has no trigger body in the registry"
    pr_now=$(gh pr view "$pr" --repo "$repo" --json state,isDraft,headRefOid) ||
        refuse "cannot re-read the PR before posting"
    jq -e --arg head "$reserved_head" '
        .state == "OPEN" and .isDraft == true and .headRefOid == $head
    ' <<<"$pr_now" >/dev/null || refuse "PR is not an open draft on the reserved head"
    intent_payload=$(jq '.post_intent = true' "$state") && write_state "$state" "$intent_payload" ||
        refuse "cannot persist POST intent; no trigger was sent"
    # Do not exec: the EXIT trap must release the lock after the POST.
    gh api "repos/$repo/issues/$pr/comments" -f body="$trigger_body" --jq .id
    ;;
request-review)
    [ -n "$finder" ] || refuse "request-review requires --finder"
    [ -z "$comment_id" ] && [ -z "$body_file" ] ||
        refuse "request-review takes no --comment-id or --body-file"
    profile=$(resolve_profile "$finder")
    mechanism=$(printf '%s' "$profile" | jq -r '.collection.trigger.mechanism')
    [ "$mechanism" = "requested-reviewer" ] ||
        refuse "finder '$finder' uses mechanism '$mechanism', not requested-reviewer — use trigger instead"
    reviewer_login=$(printf '%s' "$profile" | jq -r '.collection.trigger.reviewer_login')
    [ -n "$reviewer_login" ] ||
        refuse "finder '$finder' has no reviewer_login in the registry"
    requested_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    gh api "repos/$repo/pulls/$pr/requested_reviewers" \
        -f "reviewers[]=$reviewer_login" --jq '.users[].login' >/dev/null
    printf '%s\n' "$requested_at"
    ;;
reply)
    [ -n "$comment_id" ] || usage
    valid_uint "$comment_id" || refuse "invalid comment ID: $comment_id"
    [ -n "$body_file" ] || usage
    [ -f "$body_file" ] || refuse "--body-file $body_file does not exist"
    [ -s "$body_file" ] || refuse "--body-file $body_file is empty"
    exec gh api "repos/$repo/pulls/$pr/comments/$comment_id/replies" -F body=@"$body_file"
    ;;
*)
    usage
    ;;
esac
