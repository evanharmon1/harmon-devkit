#!/usr/bin/env bash
# release-claim.sh — release the claim markers /claim left on an issue, from
# an event instead of a session.
#
# Why: a claim is written by a session, but its release is owed after the
# merge — an event no session is guaranteed to witness (/integrate stops before
# the merge on policy). Without an event-driven release, every claim whose
# session ends before the human merges strands: the assignee, the claim label
# (`agent:*` or `claim:*`), and the claim comment keep advertising an agent mid-flight on work
# that is finished. This script is the release: .github/workflows/
# claim-release.yml runs it on `issues closed` and on `pull_request closed`
# (unmerged), and the backfill runs it by hand. Contract and design record:
# ../references/claim-lifecycle.md.
#
# What it does, in order:
# Vocabulary: the live-claim label is migrating from the harness-named
# `agent:*` family (legacy) to the model-centric `claim:*` family
# (`claim:<family>[:<model>]`, e.g. `claim:claude`). This script recognizes
# BOTH during the rolling transition — a claim record may name either, and the
# legacy `yes` fallback sweeps every live `agent:*` AND `claim:*` label.
#
#   1. Reads the issue (state, labels, assignees) and the assignment timeline.
#      A comment is trusted when EITHER its author_association reads
#      write-shaped (OWNER/MEMBER/COLLABORATOR) OR the timeline proves the
#      author was assigned before this comment's current body version and
#      not unassigned before it — the two are alternatives, not both
#      required: only a write-capable account can be assigned in the first
#      place, so the assignment event is its own proof of write access, and
#      it is what keeps a private-org-membership claimant (whose
#      author_association reads NONE under a degraded token, #477) from
#      being wrongly distrusted. Release comments use the automation
#      identity rules. Comments are attacker-writable on a public repo; a
#      forged `Claiming —` must not shadow the real claim, and a forged
#      `Claim released —` must not suppress its cleanup.
#   2. Finds the latest trusted `Claiming —` comment. None found while live
#      claim markers (an assignee, or a claim:*/agent:* label) survive is the
#      #477 shape — exit 5 so the workflow goes red instead of reading
#      green. None found and no markers survive either, or a later trusted
#      `Claim released —` already superseding it — exit 3 (genuinely
#      unclaimed). With --not-after, a claim NEWER than the triggering event
#      also exits 3: replacement work that reclaimed the issue after the
#      event is not this event's to release.
#   3. Parses the comment's "Claim record" and undoes ONLY what it says the
#      claim added: the claim label (v1 records name it — `agent:*` or
#      `claim:*`; a legacy `yes` falls back to every live `agent:*`/`claim:*`
#      label), the claim author's own assignment, and — only while the issue
#      is still open — restores a displaced label. A claim with no record at all releases by
#      comment only and touches no marker. Record values are data: labels and
#      logins are validated before they become arguments, never executed.
#   4. Re-reads the comments immediately before writing and aborts (exit 3)
#      if the claim of record changed — the fetch-to-write window is where a
#      concurrent re-claim lands.
#   5. Posts the supersede comment ONLY when every marker write succeeded.
#      The comment IS the release — posting it over a surviving marker would
#      tell every future sweep the claim is settled while stale state
#      remains. A partial release exits 4 with no comment, the Actions job
#      goes red, and a re-run retries the whole release.
#
# Usage:
#   release-claim.sh --repo owner/repo --issue N --reason TEXT
#                    [--not-after ISO8601] [--require-closed] [--branch NAME]
#                    [--pr NUMBER] [--idempotency-key SHA256] [--dry-run]
#                    [--reconcile-merged [--expect IDS]]
#
# --reason lands verbatim in the fixed first line:
#   Claim released — <reason>. (Supersedes the claim record above.)
# --not-after is the triggering event's timestamp (e.g. the PR's closed_at):
#   a trusted claim created after it is left alone.
# --pr targets ONLY that specific same-repo delivery PR (even if closed),
#   skipping closing-reference and branch discovery of sibling PRs.
# --reconcile-merged (only `lifecycle-labels.sh close` passes it; needs --pr,
#   --branch and --idempotency-key) finishes a merged delivery whose claim was
#   already released and that the plain handoff proof cannot settle. It applies
#   only when the PR is merged, the issue is closed as completed and GitHub lists
#   the PR as closing it (a closing link survives a reopen, so the reason counts);
#   otherwise the run is exactly the one without the flag. Every part of
#   unproven_part() has to hold; then its only write removes the recorded claim
#   label from that PR. The mode also refuses a claim made after the merge, and
#   trusts a release by the claim's own author that carries the exact key:
#   organization repositories stop trusting it once the claimant is unassigned.
#   Exit 0 = proven and clean (stdout: `RELEASE-VERIFIED <ids>`, never on a dry
#   run), 3 = refused before any write (stderr names the part), 4 = the label
#   did not come off, or the evidence no longer held after that write.
#   GitHub has no conditional label edit, and there is one check per object, not
#   per label: a claim that lands after the check of an object is not seen until
#   all labels of that object are off. With an open sibling PR, one check covers
#   the stage label of two objects: the helper takes it off the PR and the issue.
# --expect IDS proves the full evidence again and never writes; it exits 3 when
#   the claim, the release or the issue state is not the one an earlier run
#   printed, when no release follows the claim, or when the mode does not apply.
#
# Auth: GH_TOKEN with `issues: write` suffices (assignee and label edits are
# ordinary issue writes). No project scope — this script never touches boards;
# see claim-lifecycle.md for why event-driven Status was declined.
#
# Exit: 0 = released: every applicable marker cleared and the supersede
#           comment posted (or fully resolved under --dry-run),
#       1 = markers cleared but the supersede comment failed to post — the
#           release is NOT recorded; safe to re-run,
#       2 = usage/environment error, or a trusted claim whose record is
#           present but unreadable — could not verify, fail closed,
#       3 = nothing to do: no trusted claim on a genuinely unclaimed issue,
#           already superseded, newer than --not-after, or the ground shifted
#           mid-run (stderr says which),
#       4 = partial: a marker write failed; the supersede comment is
#           deliberately NOT posted, so a re-run retries the release instead
#           of reading it as already settled,
#       5 = no trusted claim found, but live claim markers (an assignee, or a
#           claim:*/agent:* label) survive — the #477 shape: an untrusted
#           author_association rather than a genuinely unclaimed issue.
#           Distinct from exit 3 so the workflow goes red instead of green;
#           needs investigation rather than a re-run.
set -euo pipefail

usage() {
    echo "Usage: $0 --repo owner/repo --issue N --reason TEXT [--not-after ISO8601] [--require-closed] [--branch NAME] [--pr NUMBER] [--idempotency-key SHA256] [--reconcile-merged [--expect IDS]] [--dry-run]" >&2
    exit 2
}

repo="${GH_REPO:-}"
issue=""
reason=""
not_after=""
require_closed=0
match_branch=""
pr_number=""
dry_run=0
idempotency_key="" # gitleaks:allow (empty default, no key)
reconcile_merged=0
expected_ids=""
while [ "$#" -gt 0 ]; do
    case "$1" in
    --repo)
        [ "$#" -ge 2 ] || usage
        repo="$2"
        shift 2
        ;;
    --issue)
        [ "$#" -ge 2 ] || usage
        issue="$2"
        shift 2
        ;;
    --reason)
        [ "$#" -ge 2 ] || usage
        reason="$2"
        shift 2
        ;;
    --not-after)
        [ "$#" -ge 2 ] || usage
        not_after="$2"
        shift 2
        ;;
    --require-closed)
        require_closed=1
        shift
        ;;
    --branch)
        [ "$#" -ge 2 ] || usage
        match_branch="$2"
        shift 2
        ;;
    --pr)
        [ "$#" -ge 2 ] || usage
        pr_number="$2"
        shift 2
        ;;
    --idempotency-key)
        [ "$#" -ge 2 ] || usage
        idempotency_key="$2"
        shift 2
        ;;
    --reconcile-merged)
        reconcile_merged=1
        shift
        ;;
    --expect)
        [ "$#" -ge 2 ] && [ -n "$2" ] || usage
        expected_ids="$2"
        shift 2
        ;;
    --dry-run)
        dry_run=1
        shift
        ;;
    -h | --help) usage ;;
    *) usage ;;
    esac
done

[ -n "$repo" ] && [ -n "$issue" ] && [ -n "$reason" ] || usage
pr_number="${pr_number:-}"
if [ -n "$pr_number" ]; then
    case "$pr_number" in
    '' | *[!0-9]* | 0*)
        echo "--pr must be a positive integer, got: $pr_number" >&2
        exit 2
        ;;
    esac
fi
if [ -n "$idempotency_key" ]; then
    [[ "$idempotency_key" =~ ^[a-f0-9]{64}$ ]] && [ -n "$match_branch" ] || {
        echo "--idempotency-key requires a lowercase SHA-256 key and --branch" >&2
        exit 2
    }
fi
if [ "$reconcile_merged" -eq 1 ] && { [ -z "$pr_number" ] || [ -z "$idempotency_key" ]; } ||
    { [ "$reconcile_merged" -eq 0 ] && [ -n "$expected_ids" ]; }; then
    echo "--reconcile-merged requires --pr, --branch and --idempotency-key; --expect requires --reconcile-merged" >&2
    exit 2
fi
case "$issue" in
'' | *[!0-9]*)
    echo "--issue must be a number, got: $issue" >&2
    exit 2
    ;;
esac

owner="${repo%%/*}"
name="${repo#*/}"
if [ -z "$owner" ] || [ -z "$name" ] || [ "$owner" = "$repo" ]; then
    echo "--repo must be owner/repo, got: $repo" >&2
    exit 2
fi

for tool in gh jq; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "$tool is required but not installed" >&2
        exit 2
    }
done

lineage_tmp="$(mktemp -d)"
trap 'rm -rf "$lineage_tmp"' EXIT
any_claiming_file="$lineage_tmp/any-claiming"

# fetch_claim() hands the trusted-author set, the full event timeline, and the
# issue object to jq. All three come from API output and can exceed a Linux
# runner's per-argument MAX_ARG_STRLEN (128 KB) — an issue body alone can be
# large enough — and `--argjson` would fail the whole invocation with
# "Argument list too long". Route them through files instead so input size
# can never fail the jq call.
trusted_json_file="$lineage_tmp/trusted.json"
lineage_timeline_file="$lineage_tmp/timeline.json"
issue_json_file="$lineage_tmp/issue.json"

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Accepts both the legacy harness-named family (`agent:*`) and the
# model-centric family (`claim:*`) during the rolling transition; a bare
# prefix with no segment is rejected either way.
valid_label() {
    case "$1" in
    agent: | claim:) return 1 ;;
    *[!a-zA-Z0-9:._-]*) return 1 ;;
    agent:* | claim:*) return 0 ;;
    *) return 1 ;;
    esac
}

valid_model_label() {
    [[ "$1" =~ ^claim:[a-z0-9]+(-[a-z0-9]+)*:[a-z0-9]+(-[a-z0-9]+)*$ ]]
}

model_matches_family_label() {
    model_family="${1%:*}"
    case "$2" in
    claim:*) [ "$model_family" = "$2" ] ;;
    # A legacy alias may be the family marker during migration. Only the fixed
    # pre-registry aliases can prove a model family during event-driven release;
    # a registry-only alias has no trusted snapshot here and therefore fails
    # closed when paired with a model refinement.
    agent:claude-code) [ "$model_family" = claim:claude ] ;;
    agent:codex) [ "$model_family" = claim:gpt ] ;;
    agent:gemini-cli) [ "$model_family" = claim:gemini ] ;;
    agent:kimi-k2) [ "$model_family" = claim:kimi ] ;;
    agent:qwen-code) [ "$model_family" = claim:qwen ] ;;
    agent:*) return 1 ;;
    no | n/a | none | '')
        # A claim may own a model refinement while its required family marker
        # predates the chain. The family is then validation context, not a
        # cleanup target: require that exact marker to remain live.
        jq -e --arg family "$model_family" \
            'any(.labels[]?; .name == $family)' <<<"$issue_json" >/dev/null
        ;;
    *) return 1 ;;
    esac
}

valid_login() {
    case "$1" in
    '' | *[!a-zA-Z0-9-]*) return 1 ;;
    *) return 0 ;;
    esac
}

fetch_timeline() {
    gh api --paginate --slurp "repos/$repo/issues/$issue/timeline" | jq 'add // []'
}

timeline_well_formed() {
    jq -e '
        type == "array"
        and all(.[];
            if .event == "assigned" or .event == "unassigned" then
                (.created_at | type == "string"
                    and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
                and (.assignee.login | type == "string")
            elif .event == "unlabeled" then
                (.created_at | type == "string"
                    and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
                and (.label.name | type == "string")
            else true
            end)
    ' <<<"$1" >/dev/null
}

# ── Live issue state ─────────────────────────────────────────────────────────
if ! issue_json="$(gh api "repos/$repo/issues/$issue")"; then
    echo "could not fetch $repo#$issue — cannot verify, treat as unsafe" >&2
    exit 2
fi
issue_state="$(jq -r '.state' <<<"$issue_json")"
# A queued issues-closed event whose issue was reopened before this ran is
# stale: an accidental close/reopen continues the existing claim, and
# releasing it would strip active work.
if [ "$require_closed" -eq 1 ] && [ "$issue_state" != "closed" ]; then
    echo "$repo#$issue is open again — the triggering close event is stale, leaving the claim" >&2
    exit 3
fi
# Trusted CLAIM authors: the repo owner plus every CURRENT assignee — and in
# either case with write-shaped author_association (OWNER, MEMBER, or
# COLLABORATOR, checked per comment in fetch_claim) OR a proven timeline
# assignment (#477: only a write-capable actor can assign an issue in the
# first place, so the `assigned` event is itself the write-access proof
# author_association fails to surface for a private org member). RELEASE
# comments additionally trust github-actions[bot] — this script's own
# supersede comments are authored by it under a workflow's GITHUB_TOKEN, and
# a re-run that could not see them would release the same claim twice.
trusted_json="$(jq --arg owner "$owner" \
    '[$owner] + [.assignees[].login] | map(ascii_downcase) | unique' \
    <<<"$issue_json")"
if ! lineage_timeline="$(fetch_timeline)"; then
    echo "$repo#$issue: claim timeline is unreadable — cannot prove historical claimant trust" >&2
    exit 2
fi
if ! timeline_well_formed "$lineage_timeline"; then
    echo "$repo#$issue: claim timeline is malformed — cannot prove historical claimant trust" >&2
    exit 2
fi

# Read the delivery: the PR, then the issue, because a new claim has to reopen
# the issue first. Labels or assignees that are not there are unreadable.
read_delivery() {
    delivery_pr="$(gh pr view "$pr_number" --repo "$repo" \
        --json number,state,isCrossRepository,headRefName,mergedAt,labels)" &&
        delivery_issue="$(gh issue view "$issue" --repo "$repo" \
            --json state,stateReason,labels,assignees,closedByPullRequestsReferences)" &&
        jq -es 'length == 2 and (.[1].assignees | type == "array")
            and all(.[]; (.labels | type == "array") and all(.labels[]; .name | type == "string"))' \
            <<<"$delivery_pr$delivery_issue" >/dev/null
}
# shellcheck disable=SC2016 # single quotes hold a jq program, not shell
closes_issue='def closes_issue($pr; $repo): (.state | ascii_downcase) == "closed" and .stateReason == "COMPLETED"
    and $pr.state == "MERGED" and $pr.mergedAt != null
    and any(.closedByPullRequestsReferences[]?; .number == $pr.number
        and (.repository.owner.login + "/" + .repository.name | ascii_downcase) == $repo);'
if [ "$reconcile_merged" -eq 1 ]; then
    if ! read_delivery; then
        echo "$repo#$issue: could not read the issue and PR #$pr_number — cannot verify, treat as unsafe" >&2
        exit 2
    fi
    # The one place that decides whether the mode applies.
    merged_at="$(jq -r --argjson pr "$delivery_pr" --arg repo "$(lower "$repo")" \
        "$closes_issue"' if closes_issue($pr; $repo) then $pr.mergedAt else empty end' <<<"$delivery_issue")"
    if [ -z "$merged_at" ]; then
        reconcile_merged=0
        [ -z "$expected_ids" ] || {
            echo "$repo#$issue: PR #$pr_number is not a merged PR that closes the completed issue — nothing to verify" >&2
            exit 3
        }
    elif [ -z "$not_after" ] || [[ "$merged_at" < "$not_after" ]]; then
        not_after="$merged_at"
    fi
fi
# A key counts as a whole: a longer one that starts with it is another key.
own_key=""
[ "$reconcile_merged" -eq 0 ] || own_key="(^|[^[:alnum:]_-])key=$idempotency_key([^[:alnum:]_-]|\$)"

# ── Find the claim (trusted comments only) ───────────────────────────────────
# --paginate --slurp: an array of pages; `add` flattens. The latest trusted
# `Claiming —` comment is the claim of record; a later trusted
# `Claim released —` has already superseded it (the same predicate
# kickoff/retro/implement read). With a cutoff, a claim newer than the
# triggering event refuses (too_new) rather than releasing work the event
# does not cover.
#
# $trusted_json and $lineage_timeline are written to files (never argv — see
# the MAX_ARG_STRLEN note above) and read back with --rawfile + fromjson, so a
# large timeline cannot fail the jq invocation. The caller captures fetch_claim's
# stdout via command substitution, which runs this function in a subshell — a
# plain variable assignment on failure would not survive back to the caller —
# so the failure reason is written to $fetch_claim_error_file instead: "gh"
# (the comments fetch failed — the caller reports "could not fetch comments")
# or jq's own stderr (the jq program failed — the caller must report that
# verbatim, never as a fetch failure).
# shellcheck disable=SC2016 # single quotes hold a jq program, not shell
fetch_claim_error_file="$lineage_tmp/fetch-claim-error"
fetch_claim() {
    : >"$fetch_claim_error_file"
    local comments_raw jq_stderr_file out
    if ! comments_raw="$(gh api --paginate --slurp "repos/$repo/issues/$issue/comments")"; then
        printf 'gh' >"$fetch_claim_error_file"
        return 1
    fi
    # AC 1 of #477: author_association is what the trust gate used to depend
    # on exclusively, and it is exactly the field that reads wrong under a
    # degraded token (a private org member looks like NONE). Logging every
    # value this run actually saw is the evidence the next diagnosis starts
    # from, whichever way the predicate below resolves trust.
    echo "$repo#$issue: comment author_association values seen: $(
        jq -c '[.[][] | .author_association // "(missing)"] | unique' <<<"$comments_raw"
    )" >&2
    # Recorded to a file, not a variable: fetch_claim runs inside a $(...)
    # command substitution (a subshell), so a plain assignment here would
    # never reach the caller. Whether a CURRENT assignee (trusted or not) has
    # posted a Claiming-—-shaped comment tells exit 5 apart from a manually
    # assigned, never-claimed issue (#477 challenge round 2) — a bare
    # assignee with no such comment is plain GitHub triage, not a
    # claim-protocol marker. Scoped to the assignee's own comment, not any
    # comment issue-wide (review round 1): an unrelated public commenter
    # forging a "Claiming —" line on someone else's ordinarily assigned issue
    # must not fail that issue's close. Fed through a file, like the other
    # large inputs above (not `--argjson`, which can exceed MAX_ARG_STRLEN on
    # a large issue body), and fail closed on error: silently leaving
    # $any_claiming_file empty here would make the exit-5 check below fail to
    # parse it and fall through to a benign exit 3 despite surviving claim
    # markers (Codex cloud review, round 1).
    printf '%s' "$issue_json" >"$issue_json_file"
    if ! jq --rawfile issue_raw "$issue_json_file" '
            ($issue_raw | fromjson) as $issue
            | ($issue.assignees // [] | map(.login | ascii_downcase)) as $current
            | [.[][] | select(.body != null) | select(.body | startswith("Claiming —"))
               | select((.user.login | ascii_downcase) as $l | $current | index($l) != null)]
            | length > 0
        ' <<<"$comments_raw" >"$any_claiming_file" 2>"$lineage_tmp/any-claiming-jq-stderr"; then
        printf 'jq failed while evaluating claim-protocol evidence: %s' \
            "$(cat "$lineage_tmp/any-claiming-jq-stderr")" >"$fetch_claim_error_file"
        return 1
    fi
    printf '%s' "$trusted_json" >"$trusted_json_file"
    printf '%s' "$lineage_timeline" >"$lineage_timeline_file"
    jq_stderr_file="$lineage_tmp/fetch-claim-jq-stderr"
    if ! out="$(jq --rawfile trusted_raw "$trusted_json_file" \
        --rawfile timeline_raw "$lineage_timeline_file" \
        --arg owner "$owner" \
        --arg own_key "$own_key" \
        --arg cutoff "$not_after" '
            ($trusted_raw | fromjson) as $trusted
            | ($timeline_raw | fromjson) as $timeline
            | def dl: (.user.login | ascii_downcase);
            def writeauth:
                (.author_association // "") as $a
                | (["OWNER", "MEMBER", "COLLABORATOR"] | index($a)) != null;
            def assigned_through_claim_version:
                dl as $login
                | .updated_at as $version_time
                | ([ $timeline[]
                     | select(.event == "assigned"
                              and (.assignee.login | ascii_downcase) == $login
                              and .created_at < $version_time) ]
                   | last // null) as $assignment
                | $assignment != null
                and ([ $timeline[]
                       | select(.event == "unassigned"
                                and (.assignee.login | ascii_downcase) == $login
                                and .created_at >= $assignment.created_at
                                and .created_at <= $version_time) ]
                     | length == 0);
            # author_association is computed relative to the requesting
            # token: a claimant whose org membership is private reads as
            # NONE under secrets.GITHUB_TOKEN even though they hold write
            # access. Only a write-capable account can be made an assignee,
            # so an assigned timeline event naming the comment author (undone
            # by no later unassigned event before the comment body version)
            # is an equally sufficient proof of that access — an alternative
            # to writeauth, not an additional requirement on it.
            def trusted_authorship: writeauth or assigned_through_claim_version;
            def trusted_claimant:
                (dl as $l | $trusted | index($l) != null) and trusted_authorship;
            def historical_claimant:
                dl != "github-actions[bot]"
                and ((writeauth and dl == ($owner | ascii_downcase))
                     or assigned_through_claim_version);
            def trusted_release:
                (.body | startswith("Claim released —"))
                and (trusted_claimant or dl == "github-actions[bot]");
            add // []
            | map(select(.body != null))
            # own: a release by the author of the claim right before it. Before the
            # latest claim it ends the chain of ownership whatever key it carries;
            # after the latest claim it is evidence, and only with this whole key.
            | . as $all | map((.body | startswith("Claiming —")) and historical_claimant) as $claims
            | [foreach range(length) as $i (null; if $claims[$i] then $all[$i] | dl else . end;
                . as $by | $all[$i] | .own = ($own_key != "" and dl == $by and (.body
                    | startswith("Claim released —") and (test($own_key) or $i < ($claims | rindex(true))))))]
            # Historical claims remain lineage evidence after a partial retry
            # removes their assignee only when the timeline proves that the
            # author remained assigned through the current body version.
            | map(select(trusted_claimant
                         or trusted_release or .own
                         or ((.body | startswith("Claiming —")) and historical_claimant))) as $events
            | ($events
               | map((.body | startswith("Claiming —")) and historical_claimant)
               | rindex(true)) as $ci
            | if $ci == null then {found: false}
              else ([range(0; $ci) as $i
                     | select($events[$i] | trusted_release or .own)
                     | $i] | last // -1) as $release_before
              | ([range($release_before + 1; $ci) as $i
                  | select($events[$i]
                           | ((.body | startswith("Claiming —")) and historical_claimant))
                  | $i] | last // null) as $pi
              | {found: true,
                    id: $events[$ci].id,
                    created: ($events[$ci].created_at // ""),
                    updated: ($events[$ci].updated_at // ""),
                    author: $events[$ci].user.login,
                    body: $events[$ci].body,
                    predecessor:
                        (if $pi == null then null
                         else {id: $events[$pi].id,
                               updated: ($events[$pi].updated_at // ""),
                               author: $events[$pi].user.login,
                               body: $events[$pi].body}
                         end),
                    lineage:
                        ([range($release_before + 1; $ci + 1) as $i
                          | select($events[$i]
                                   | ((.body | startswith("Claiming —"))
                                      and (historical_claimant or $i == $ci)))
                          | {id: $events[$i].id,
                             created: ($events[$i].created_at // ""),
                             updated: ($events[$i].updated_at // ""),
                             author: $events[$i].user.login,
                             body: $events[$i].body}]),
                    too_new: ($cutoff != "" and $events[$ci].created_at >= $cutoff),
                    superseded: ([$events[($ci + 1):][]
                                  | select(.body
                                           | startswith("Claim released —"))]
                                 | length > 0),
                    releases: [$events[($ci + 1):][] | select(.body | startswith("Claim released —"))],
                    later_claim: any($events[($ci + 1):][]; .body | startswith("Claiming —")),
                    latest_release: ([range($ci + 1; $events | length) as $i
                                      | select($events[$i] | trusted_release or .own)
                                      | $events[$i]
                                        + {trusted: ($events[$i] | trusted_release)}] | last // null)}
              end' <<<"$comments_raw" 2>"$jq_stderr_file")"; then
        printf 'jq failed while evaluating the claim of record: %s' "$(cat "$jq_stderr_file")" >"$fetch_claim_error_file"
        return 1
    fi
    printf '%s' "$out"
}

if ! claim_json="$(fetch_claim)"; then
    fetch_claim_error="$(cat "$fetch_claim_error_file")"
    if [ "$fetch_claim_error" = gh ]; then
        echo "could not fetch comments for $repo#$issue — cannot verify, treat as unsafe" >&2
    else
        echo "$repo#$issue: $fetch_claim_error" >&2
    fi
    exit 2
fi

if [ "$(jq -r '.found' <<<"$claim_json")" != "true" ]; then
    # A genuinely unclaimed issue and a claim the trust gate could not prove
    # are indistinguishable from exit 3 alone — the failure mode #477 exists
    # for. A live claim:*/agent:* label is unambiguous claim-protocol
    # evidence on its own; a bare assignee is not (ordinary GitHub triage
    # assigns issues constantly with no /claim involved — challenge round 2
    # caught this: an assignee only counts as a marker alongside proof a
    # Claiming — comment was actually posted here, trusted or not). Either
    # shape surviving with no trusted claim found is the org-repo trust-gap
    # shape, not the benign case: exit distinctly so the workflow goes red
    # instead of reporting a green "nothing to release".
    if jq -e --argjson any_claiming "$(cat "$any_claiming_file")" '
            any(.labels[]?; .name | (startswith("claim:") or startswith("agent:")))
            or (($any_claiming) and (.assignees | length) > 0)
        ' <<<"$issue_json" >/dev/null; then
        echo "$repo#$issue: live claim markers survive (a claim:*/agent:* label, or an assignee alongside a Claiming — comment) but no trusted claim was found — this may be an untrusted author_association rather than a genuinely unclaimed issue; needs investigation" >&2
        exit 5
    fi
    echo "$repo#$issue has no trusted claim comment — nothing to release" >&2
    exit 3
fi
if [ "$(jq -r '.too_new' <<<"$claim_json")" = "true" ]; then
    echo "$repo#$issue: the latest claim postdates the triggering event (--not-after $not_after) — it belongs to newer work, leaving it" >&2
    exit 3
fi
claim_id="$(jq -r '.id' <<<"$claim_json")"
verified_ids="$claim_id:$(jq -r '.latest_release.id // "none"' <<<"$claim_json"):$issue_state"
if [ -n "$expected_ids" ] && [ "$(jq -r '.superseded' <<<"$claim_json")" != true ]; then
    echo "$repo#$issue: no release follows claim $claim_id — nothing to verify, leaving it" >&2
    exit 3
elif [ -n "$expected_ids" ] && [ "$verified_ids" != "$expected_ids" ]; then
    echo "$repo#$issue: expected the released claim $expected_ids, found $verified_ids — something moved, leaving it" >&2
    exit 3
fi
claim_created="$(jq -er '.created | select(type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))' \
    <<<"$claim_json")" ||
    {
        echo "$repo#$issue: claim timestamp is unreadable — cannot prove marker continuity" >&2
        exit 2
    }
claim_author="$(jq -r '.author // empty' <<<"$claim_json")"
claim_lineage_fingerprint="$(jq -c '[.lineage[] | {id, updated}]' <<<"$claim_json")"
claim_author_was_live=0
if jq -e --arg a "$(lower "$claim_author")" \
    'any(.assignees[]?; (.login | ascii_downcase) == $a)' <<<"$issue_json" >/dev/null; then
    claim_author_was_live=1
fi

claim_first="$(jq -r '.body' <<<"$claim_json" | head -n 1)"
claim_branch=""
case "$claim_first" in
*"on branch "*)
    claim_branch="${claim_first#*on branch }"
    claim_branch="${claim_branch%% (session*}"
    ;;
esac

# With --branch (the unmerged-PR path), release only the claim that PR owns:
# the claim's first line names its branch, and a claim for a different
# branch — replacement work claimed before the obsolete PR was closed, say —
# is not this event's to release. Compared as data, exact equality only.
if [ -n "$match_branch" ]; then
    if [ -z "$claim_branch" ] || [ "$claim_branch" != "$match_branch" ]; then
        echo "$repo#$issue: claim of record is for branch '${claim_branch:-unknown}', not '$match_branch' — this close does not own it" >&2
        exit 3
    fi
fi
if [ "$(jq -r '.superseded' <<<"$claim_json")" = "true" ] && [ -z "$idempotency_key" ]; then
    echo "$repo#$issue: latest claim already superseded by a 'Claim released —' comment" >&2
    exit 3
fi
if ! valid_login "$claim_author"; then
    echo "$repo#$issue: claim author '$claim_author' is not a plausible login — refusing to act on it" >&2
    exit 2
fi

# When --pr is supplied, target ONLY that same-repo PR (even if closed) and
# skip sibling closing-reference and branch discovery. Without --pr, track all
# same-repo open delivery PRs so claim labels added or mirrored on delivery
# PRs are cleaned and verified alongside the issue before the supersede comment
# posts.
delivery_prs_json_file="$lineage_tmp/delivery-prs.json"
delivery_pr_numbers_file="$lineage_tmp/delivery-pr-numbers"
: >"$delivery_pr_numbers_file"
printf '[]\n' >"$delivery_prs_json_file"

discover_delivery_prs() {
    local candidates_file="$lineage_tmp/pr-candidates"
    local closing_json branch_json discovery_branch cand pr_json pr_state
    : >"$candidates_file"
    if [ -n "$pr_number" ]; then
        printf '%s\n' "$pr_number" >"$candidates_file"
    else
        if ! closing_json="$(gh issue view "$issue" --repo "$repo" --json closedByPullRequestsReferences)"; then
            echo "$repo#$issue: could not query closing pull requests — cannot verify PR mirror cleanup" >&2
            exit 2
        fi
        jq -r --arg repo "$(lower "$repo")" '
            .closedByPullRequestsReferences[]?
            | select(
                (.repository == null) or
                ((((.repository.owner.login // "") + "/" + (.repository.name // "")) | ascii_downcase) == $repo)
            )
            | .number // empty
        ' <<<"$closing_json" >>"$candidates_file"
        discovery_branch="${match_branch:-$claim_branch}"
        if [ -n "$discovery_branch" ]; then
            if ! branch_json="$(gh pr list --repo "$repo" --state open --head "$discovery_branch" --limit 100 --json number,headRefName,isCrossRepository)"; then
                echo "$repo#$issue: could not query open PRs for branch '$discovery_branch' — cannot verify PR mirror cleanup" >&2
                exit 2
            fi
            jq -r '.[]? | select((.isCrossRepository // false) == false) | .number // empty' <<<"$branch_json" >>"$candidates_file"
        fi
    fi
    : >"$delivery_pr_numbers_file"
    printf '[]\n' >"$delivery_prs_json_file"
    sort -un "$candidates_file" >"$lineage_tmp/pr-candidates-uniq"
    while IFS= read -r cand; do
        [ -n "$cand" ] || continue
        if ! pr_json="$(gh pr view "$cand" --repo "$repo" --json number,state,labels,isCrossRepository,headRefName)"; then
            echo "$repo#$issue: could not inspect PR #$cand — cannot verify PR mirror cleanup" >&2
            exit 2
        fi
        [ "$(jq -r '.isCrossRepository // false' <<<"$pr_json")" = "false" ] || continue
        pr_state="$(jq -r '.state // empty' <<<"$pr_json")"
        if [ "$pr_state" = "OPEN" ] || { [ -n "$pr_number" ] && [ "$cand" = "$pr_number" ]; }; then
            printf '%s\n' "$cand" >>"$delivery_pr_numbers_file"
            jq -c --argjson pr "$pr_json" '. + [$pr]' "$delivery_prs_json_file" >"$delivery_prs_json_file.tmp"
            mv "$delivery_prs_json_file.tmp" "$delivery_prs_json_file"
        fi
    done <"$lineage_tmp/pr-candidates-uniq"
}

discover_delivery_prs

# ── Parse the claim record ───────────────────────────────────────────────────
# Line-anchored on the shared literal "by this claim:" — the keys carry
# backticks and their own colons, so never split on a colon. Values are the
# first token after the anchor, stripped of backticks/quotes and any trailing
# clause ("n/a, repo has no such label" -> "n/a"). Contract:
# ../references/claim-lifecycle.md.
record_present=0
saw_assignee=0
saw_label=0
saw_model_label=0
saw_displaced=0
saw_chain_assignee_set=0
saw_chain_assignee=0
saw_chain_assignee_login=0
saw_chain_label=0
saw_chain_model_label=0
saw_chain_displaced=0
assignee_added=""
label_added=""
model_label_added=""
label_displaced=""
chain_assignee_set=""
chain_assignee_owned=""
chain_assignee_login=""
chain_label_owned=""
chain_model_label_owned=""
chain_label_displaced=""
direct_assignee_added="no"
direct_model_label_added=""
owned_assignees_file="$lineage_tmp/owned-assignees"
omitted_assignees_file="$lineage_tmp/omitted-assignees"
: >"$owned_assignees_file"
: >"$omitted_assignees_file"
extract_value() {
    v="${1#*by this claim:}"
    v="${v%%,*}"
    v="${v//\`/}"
    v="${v//\"/}"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    v="${v%% *}"
    printf '%s' "$v"
}
extract_chain_value() {
    v="${1#*claim chain:}"
    v="${v%%,*}"
    v="${v//\`/}"
    v="${v//\"/}"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    v="${v%% *}"
    printf '%s' "$v"
}

line_value() {
    v="${1#*claim chain:}"
    v="${v#*by this claim:}"
    v="${v//\`/}"
    v="${v//\"/}"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}

# A writer may explain a recorded value after a comma ("n/a, repo has no such
# label"). Drop only that explanation, with the blanks in front of its comma,
# before any other read of the value: a value without a comma passes through
# untouched. An explanation with no value in front of it is unreadable. So is a
# value that still holds a field phrase: line_value would skip to the text after
# the phrase, while the main parser reads the text before it.
without_explanation() {
    local value
    case "$1" in
    *,*)
        value="${1%%,*}"
        value="${value%"${value##*[![:space:]]}"}"
        case "$value" in *'by this claim:'* | *'claim chain:'*) return 1 ;; esac
        [ -n "$(line_value "$value")" ] || return 1
        printf '%s' "$value"
        ;;
    *) printf '%s' "$1" ;;
    esac
}

optional_body_value() {
    local prefix="$1" body="$2"
    awk -v prefix="$prefix" '
        index($0, prefix) == 1 { count++; value = substr($0, length(prefix) + 1) }
        END {
            if (count > 1 || (count == 1 && value == "")) exit 2
            if (count == 1) print value
        }
    ' <<<"$body"
}

# Claim comments may include free-form preflight text. Only the durable record
# suffix grants release authority. A heading-less body yields no record, so
# release fails safe by leaving its live markers untouched.
claim_record_body() {
    awk '
        $0 == "Claim record (for `/wrap` — undo only what this claim added):" { found = 1 }
        found { print }
        END { if (!found) exit 0 }
    ' <<<"$1"
}

canonical_login_set() {
    local value="$1"
    [ "$value" != none ] || return 0
    jq -er --arg value "$value" '
        ($value | split(",")) as $items
        | select(($items | length) > 0 and ($items | length) <= 10)
        | select(all($items[];
            test("^[a-zA-Z0-9]+(-[a-zA-Z0-9]+)*$")
            and . == ascii_downcase))
        | select(($items | sort | unique | join(",")) == $value)
        | $items[]
    ' <<<'null'
}

# v3 writers use the canonical comma form above. During the dependency branch's
# review window, bounded whitespace-separated v3 records were emitted; accept
# those as a read-only transition without allowing new comma records to relax
# canonical ordering or case.
read_login_set() {
    local value="$1" normalized count login
    if [[ "$value" == *,* ]] || [ "$value" = none ]; then
        canonical_login_set "$value"
        return
    fi
    normalized=""
    count=0
    for login in $value; do
        valid_login "$login" && [ "$login" = "$(lower "$login")" ] || return 1
        count=$((count + 1))
        [ "$count" -le 10 ] || return 1
        grep -Fxq "$login" <<<"$normalized" && return 1
        normalized="${normalized}${normalized:+$'\n'}$login"
    done
    [ "$count" -gt 0 ] || return 1
    printf '%s\n' "$normalized" | sort
}

set_has() {
    grep -Fxq "$2" "$1"
}

# Validate the complete trusted claim run, oldest to newest. A v3 leaf may
# retain only targets proven by its immediate predecessor and may add only its
# own direct assignment. Older scalar records are accepted, but their target
# must pass the same proof; their predecessor set is retained instead of being
# discarded by the retired direct-ownership-outranks-inheritance rule.
prove_assignee_lineage() {
    local lineage_json="$1" count i body author direct set_value old_owned old_login target
    local proven="$lineage_tmp/proven" next="$lineage_tmp/next" candidate="$lineage_tmp/candidate"
    : >"$proven"
    count="$(jq '.lineage | length' <<<"$lineage_json")"
    i=0
    while [ "$i" -lt "$count" ]; do
        body="$(claim_record_body "$(jq -r --argjson i "$i" '.lineage[$i].body' <<<"$lineage_json")")"
        author="$(jq -r --argjson i "$i" '.lineage[$i].author | ascii_downcase' <<<"$lineage_json")"
        valid_login "$author" || return 1
        if ! direct="$(optional_body_value '- assignee added by this claim: ' "$body")"; then
            return 1
        fi
        direct="$(without_explanation "$direct")" || return 1
        direct="$(lower "$(line_value "$direct")")"
        case "$direct" in yes | no) ;; *) return 1 ;; esac

        if ! set_value="$(optional_body_value '- assignee logins owned by this claim chain: ' "$body")"; then
            return 1
        fi
        if [ -n "$set_value" ]; then
            set_value="$(line_value "$set_value")"
            if ! read_login_set "$set_value" >"$candidate"; then
                return 1
            fi
            while IFS= read -r target; do
                [ -n "$target" ] || continue
                set_has "$proven" "$target" || { [ "$direct" = yes ] && [ "$target" = "$author" ]; } || return 1
            done <"$candidate"
            if [ "$direct" = yes ] && ! set_has "$candidate" "$author"; then
                return 1
            fi
            while IFS= read -r target; do
                [ -n "$target" ] || continue
                if ! set_has "$candidate" "$target" &&
                    jq -e --arg a "$target" 'any(.assignees[]?; (.login | ascii_downcase) == $a)' \
                        <<<"$issue_json" >/dev/null; then
                    return 1
                fi
                if ! set_has "$candidate" "$target"; then
                    printf '%s\n' "$target" >>"$omitted_assignees_file"
                fi
            done <"$proven"
            sort -u "$candidate" >"$next"
            mv "$next" "$proven"
            i=$((i + 1))
            continue
        fi

        if ! old_owned="$(optional_body_value '- assignee owned by this claim chain: ' "$body")" ||
            ! old_login="$(optional_body_value '- assignee login owned by this claim chain: ' "$body")"; then
            return 1
        fi
        : >"$next"
        if [ -n "$old_owned" ] || [ -n "$old_login" ]; then
            old_owned="$(lower "$(line_value "$old_owned")")"
            old_login="$(lower "$(line_value "$old_login")")"
            case "$old_owned" in
            yes)
                [ -n "$old_login" ] || old_login="$author"
                [ "$old_login" != none ] && valid_login "$old_login" || return 1
                if ! set_has "$proven" "$old_login"; then
                    [ "$direct" = yes ] && [ "$old_login" = "$author" ] || return 1
                fi
                cat "$proven" >"$next"
                ;;
            no)
                [ -z "$old_login" ] || [ "$old_login" = none ] || return 1
                ;;
            *) return 1 ;;
            esac
        fi
        [ "$direct" = yes ] && printf '%s\n' "$author" >>"$next"
        sort -u "$next" >"$proven"
        i=$((i + 1))
    done
    cat "$proven"
}

# Prove family/model cleanup targets across the same trusted lineage. A leaf
# may retain only the predecessor's proven target or initialize ownership with
# the exact label that leaf directly added.
prove_label_lineage() {
    local lineage_json="$1" count i body direct direct_model chain chain_model proven proven_model
    proven=""
    proven_model=""
    count="$(jq '.lineage | length' <<<"$lineage_json")"
    i=0
    while [ "$i" -lt "$count" ]; do
        body="$(claim_record_body "$(jq -r --argjson i "$i" '.lineage[$i].body' <<<"$lineage_json")")"
        direct="$(optional_body_value '- `claim:` label added by this claim: ' "$body")" || return 1
        [ -n "$direct" ] || direct="$(optional_body_value '- claim: label added by this claim: ' "$body")" || return 1
        [ -n "$direct" ] || direct="$(optional_body_value '- `agent:` label added by this claim: ' "$body")" || return 1
        [ -n "$direct" ] || direct="$(optional_body_value '- agent: label added by this claim: ' "$body")" || return 1
        direct="$(without_explanation "$direct")" || return 1
        direct="$(line_value "$direct")"
        direct_model="$(optional_body_value '- `claim:` model label added by this claim: ' "$body")" || return 1
        [ -n "$direct_model" ] || direct_model="$(optional_body_value '- claim: model label added by this claim: ' "$body")" || return 1
        direct_model="$(without_explanation "$direct_model")" || return 1
        chain="$(optional_body_value '- `claim:` label owned by this claim chain: ' "$body")" || return 1
        [ -n "$chain" ] || chain="$(optional_body_value '- claim: label owned by this claim chain: ' "$body")" || return 1
        [ -n "$chain" ] || chain="$(optional_body_value '- `agent:` label owned by this claim chain: ' "$body")" || return 1
        [ -n "$chain" ] || chain="$(optional_body_value '- agent: label owned by this claim chain: ' "$body")" || return 1
        chain="$(without_explanation "$chain")" || return 1
        chain="$(line_value "$chain")"
        chain_model="$(optional_body_value '- `claim:` model label owned by this claim chain: ' "$body")" || return 1
        [ -n "$chain_model" ] || chain_model="$(optional_body_value '- claim: model label owned by this claim chain: ' "$body")" || return 1
        chain_model="$(without_explanation "$chain_model")" || return 1

        # Legacy `yes` proves that its own release may sweep then-live labels,
        # but names no exact target a later structured record may inherit.
        case "$(lower "$direct")" in yes | no | n/a | none | '') direct="" ;; *) valid_label "$direct" || return 1 ;; esac
        case "$(lower "$direct_model")" in no | n/a | none | '') direct_model="" ;; *) valid_model_label "$direct_model" || return 1 ;; esac
        if [ -n "$chain" ]; then
            case "$(lower "$chain")" in
            no | n/a | none) proven="" ;;
            *)
                valid_label "$chain" || return 1
                { [ "$chain" = "$proven" ] || [ "$chain" = "$direct" ]; } || return 1
                proven="$chain"
                ;;
            esac
        else
            proven="$direct"
        fi
        if [ -n "$chain_model" ]; then
            case "$(lower "$chain_model")" in
            no | n/a | none) proven_model="" ;;
            *)
                valid_model_label "$chain_model" || return 1
                { [ "$chain_model" = "$proven_model" ] || [ "$chain_model" = "$direct_model" ]; } || return 1
                model_matches_family_label "$chain_model" "$proven" || return 1
                proven_model="$chain_model"
                ;;
            esac
        else
            proven_model="$direct_model"
        fi
        i=$((i + 1))
    done
    printf '%s\n%s\n' "${proven:-none}" "${proven_model:-none}"
}

# Prove the one displaced-label hand-back target across the same lineage. Old
# direct-only records remain readable, but every structured record must either
# carry the already-proven target unchanged or initialize it by displacing the
# immediate predecessor's proven owned label.
prove_displaced_lineage() {
    local lineage_json="$1" count i body direct chain direct_displaced chain_displaced
    local prior_owned proven_owned proven_displaced expected
    proven_owned=""
    proven_displaced=""
    count="$(jq '.lineage | length' <<<"$lineage_json")"
    i=0
    while [ "$i" -lt "$count" ]; do
        body="$(claim_record_body "$(jq -r --argjson i "$i" '.lineage[$i].body' <<<"$lineage_json")")"
        direct="$(optional_body_value '- `claim:` label added by this claim: ' "$body")" || return 1
        [ -n "$direct" ] || direct="$(optional_body_value '- claim: label added by this claim: ' "$body")" || return 1
        [ -n "$direct" ] || direct="$(optional_body_value '- `agent:` label added by this claim: ' "$body")" || return 1
        [ -n "$direct" ] || direct="$(optional_body_value '- agent: label added by this claim: ' "$body")" || return 1
        direct="$(without_explanation "$direct")" || return 1
        direct="$(line_value "$direct")"
        chain="$(optional_body_value '- `claim:` label owned by this claim chain: ' "$body")" || return 1
        [ -n "$chain" ] || chain="$(optional_body_value '- claim: label owned by this claim chain: ' "$body")" || return 1
        [ -n "$chain" ] || chain="$(optional_body_value '- `agent:` label owned by this claim chain: ' "$body")" || return 1
        [ -n "$chain" ] || chain="$(optional_body_value '- agent: label owned by this claim chain: ' "$body")" || return 1
        direct_displaced="$(optional_body_value '- `claim:` label displaced by this claim: ' "$body")" || return 1
        [ -n "$direct_displaced" ] || direct_displaced="$(optional_body_value '- claim: label displaced by this claim: ' "$body")" || return 1
        [ -n "$direct_displaced" ] || direct_displaced="$(optional_body_value '- `agent:` label displaced by this claim: ' "$body")" || return 1
        [ -n "$direct_displaced" ] || direct_displaced="$(optional_body_value '- agent: label displaced by this claim: ' "$body")" || return 1
        chain_displaced="$(optional_body_value '- `claim:` label displaced by this claim chain: ' "$body")" || return 1
        [ -n "$chain_displaced" ] || chain_displaced="$(optional_body_value '- claim: label displaced by this claim chain: ' "$body")" || return 1
        [ -n "$chain_displaced" ] || chain_displaced="$(optional_body_value '- `agent:` label displaced by this claim chain: ' "$body")" || return 1
        [ -n "$chain_displaced" ] || chain_displaced="$(optional_body_value '- agent: label displaced by this claim chain: ' "$body")" || return 1

        prior_owned="$proven_owned"
        case "$(lower "$direct")" in yes | no | n/a | none | '') direct="" ;; *) valid_label "$direct" || return 1 ;; esac
        if [ -n "$chain" ]; then
            chain="$(without_explanation "$chain")" || return 1
            chain="$(line_value "$chain")"
            case "$(lower "$chain")" in
            no | n/a | none) proven_owned="" ;;
            *)
                valid_label "$chain" || return 1
                { [ "$chain" = "$prior_owned" ] || [ "$chain" = "$direct" ]; } || return 1
                proven_owned="$chain"
                ;;
            esac
        else
            proven_owned="$direct"
        fi

        direct_displaced="$(without_explanation "$direct_displaced")" || return 1
        direct_displaced="$(line_value "$direct_displaced")"
        case "$(lower "$direct_displaced")" in
        none | '') direct_displaced="" ;;
        *) valid_label "$direct_displaced" || return 1 ;;
        esac
        if [ -n "$chain_displaced" ]; then
            chain_displaced="$(without_explanation "$chain_displaced")" || return 1
            chain_displaced="$(line_value "$chain_displaced")"
            case "$(lower "$chain_displaced")" in
            none) chain_displaced="" ;;
            *) valid_label "$chain_displaced" || return 1 ;;
            esac
            expected="$proven_displaced"
            if [ -n "$direct_displaced" ]; then
                [ "$direct_displaced" = "$prior_owned" ] || return 1
                [ -z "$expected" ] || [ "$expected" = "$direct_displaced" ] || return 1
                expected="$direct_displaced"
            fi
            [ "$chain_displaced" = "$expected" ] || return 1
            proven_displaced="$chain_displaced"
        else
            # Direct-only legacy records predate structured chain proof. Keep
            # their established reader behavior without letting a structured
            # successor invent or replace the target.
            proven_displaced="$direct_displaced"
        fi
        i=$((i + 1))
    done
    printf '%s\n' "${proven_displaced:-none}"
}

# A trusted recordless claim is an ownership boundary, not malformed
# structured provenance. The transaction that follows it cannot inherit any
# cleanup target from it, so release proves only the structured suffix after
# the last such boundary. This preserves strict proof inside that suffix while
# keeping legacy recordless refreshes releasable.
structured_lineage_suffix() {
    jq '
        def has_record_heading:
            any(.body | split("\n")[];
                . == "Claim record (for `/wrap` — undo only what this claim added):");
        .lineage as $lineage
        | ([range(0; $lineage | length) as $i
            | select(($lineage[$i] | has_record_heading) | not)
            | $i] | last // -1) as $boundary
        | .lineage = $lineage[($boundary + 1):]
    ' <<<"$1"
}

# Optional harness/model/family/runtime-environment/session lines are
# operational metadata only. They are deliberately ignored here: release
# authority comes solely from the required "by this claim" fields below, and
# legacy records omit the metadata entirely.
while IFS= read -r line; do
    case "$line" in
    'Claim record (for `/wrap` — undo only what this claim added):') record_present=1 ;;
    *"assignee added by this claim:"*)
        saw_assignee=1
        assignee_added="$(lower "$(extract_value "$line")")"
        ;;
    *"model label added by this claim:"*)
        saw_model_label=1
        model_label_added="$(extract_value "$line")"
        ;;
    *"label added by this claim:"*)
        saw_label=1
        label_added="$(extract_value "$line")"
        ;;
    *"label displaced by this claim:"*)
        saw_displaced=1
        label_displaced="$(extract_value "$line")"
        ;;
    *"assignee logins owned by this claim chain:"*)
        saw_chain_assignee_set=1
        chain_assignee_set="$(line_value "$line")"
        ;;
    *"assignee owned by this claim chain:"*)
        saw_chain_assignee=1
        chain_assignee_owned="$(lower "$(extract_chain_value "$line")")"
        ;;
    *"assignee login owned by this claim chain:"*)
        saw_chain_assignee_login=1
        chain_assignee_login="$(extract_chain_value "$line")"
        ;;
    *"model label owned by this claim chain:"*)
        saw_chain_model_label=1
        chain_model_label_owned="$(extract_chain_value "$line")"
        ;;
    *"label owned by this claim chain:"*)
        saw_chain_label=1
        chain_label_owned="$(extract_chain_value "$line")"
        ;;
    *"label displaced by this claim chain:"*)
        saw_chain_displaced=1
        chain_label_displaced="$(extract_chain_value "$line")"
        ;;
    esac
done <<<"$(claim_record_body "$(jq -r '.body' <<<"$claim_json")")"

if [ "$record_present" -eq 1 ]; then
    # Keep the leaf's direct ownership separate from inherited chain ownership:
    # a cross-account takeover can legitimately own both assignments.
    direct_assignee_added="$assignee_added"
    direct_model_label_added="$model_label_added"
    # A record with a missing or truncated field is unreadable provenance,
    # not a no-op: releasing around it would clear some markers, leave
    # others, and then a supersede comment would block every retry.
    if [ "$saw_assignee" -ne 1 ] || [ "$saw_label" -ne 1 ] || [ "$saw_displaced" -ne 1 ]; then
        echo "$repo#$issue: claim record present but incomplete (missing field lines) — fail closed" >&2
        exit 2
    fi
    if [ -z "$assignee_added" ] || [ -z "$label_added" ] || [ -z "$label_displaced" ]; then
        echo "$repo#$issue: claim record present but a field has no value — fail closed" >&2
        exit 2
    fi
    case "$assignee_added" in
    yes | no) ;;
    *)
        echo "$repo#$issue: claim record present but its assignee line is unreadable ('$assignee_added') — fail closed" >&2
        exit 2
        ;;
    esac
    case "$(lower "$label_added")" in
    yes | no | n/a | none | '') ;;
    *)
        if ! valid_label "$label_added"; then
            echo "$repo#$issue: claim record names an implausible label ('$label_added') — fail closed" >&2
            exit 2
        fi
        ;;
    esac
    if [ "$saw_model_label" -ne "$saw_chain_model_label" ]; then
        echo "$repo#$issue: claim record has incomplete model-label ownership — fail closed" >&2
        exit 2
    fi
    case "$(lower "$model_label_added")" in
    no | n/a | none | '') ;;
    *)
        valid_model_label "$model_label_added" || {
            echo "$repo#$issue: claim record names an implausible model label ('$model_label_added') — fail closed" >&2
            exit 2
        }
        ;;
    esac
    case "$(lower "$label_displaced")" in
    none | '') label_displaced="" ;;
    *)
        if ! valid_label "$label_displaced"; then
            echo "$repo#$issue: claim record names an implausible displaced label ('$label_displaced') — fail closed" >&2
            exit 2
        fi
        ;;
    esac
    chain_record=0
    if [ "$saw_chain_assignee_set" -ne 0 ]; then
        chain_record=1
        if [ "$saw_chain_assignee_set" -ne 1 ] || [ -z "$chain_assignee_set" ] ||
            [ "$saw_chain_assignee" -gt 1 ] || [ "$saw_chain_assignee_login" -ne 0 ] ||
            [ "$saw_chain_label" -ne 1 ] || [ "$saw_chain_displaced" -ne 1 ] ||
            { [ "$saw_model_label" -eq 1 ] && [ "$saw_chain_model_label" -ne 1 ]; }; then
            echo "$repo#$issue: claim record has incomplete or mixed claim-chain ownership — fail closed" >&2
            exit 2
        fi
        if ! read_login_set "$chain_assignee_set" >/dev/null; then
            echo "$repo#$issue: claim-chain assignee set is unreadable ('$chain_assignee_set') — fail closed" >&2
            exit 2
        fi
        if [ "$saw_chain_assignee" -eq 1 ]; then
            case "$chain_assignee_owned:$chain_assignee_set" in
            yes:none | no:none) expected_chain_owned=no ;;
            yes:*) expected_chain_owned=yes ;;
            *)
                echo "$repo#$issue: transitional claim-chain assignee scalar disagrees with its set — fail closed" >&2
                exit 2
                ;;
            esac
            [ "$chain_assignee_owned" = "$expected_chain_owned" ] || {
                echo "$repo#$issue: transitional claim-chain assignee scalar disagrees with its set — fail closed" >&2
                exit 2
            }
        fi
    elif [ "$saw_chain_assignee" -ne 0 ] || [ "$saw_chain_assignee_login" -ne 0 ] ||
        [ "$saw_chain_label" -ne 0 ] || [ "$saw_chain_model_label" -ne 0 ] || [ "$saw_chain_displaced" -ne 0 ]; then
        chain_record=1
        if [ "$saw_chain_assignee" -ne 1 ] || [ "$saw_chain_label" -ne 1 ] || [ "$saw_chain_displaced" -ne 1 ] ||
            [ -z "$chain_assignee_owned" ] || [ -z "$chain_label_owned" ] || [ -z "$chain_label_displaced" ]; then
            echo "$repo#$issue: claim record has incomplete claim-chain ownership — fail closed" >&2
            exit 2
        fi
        case "$chain_assignee_owned" in yes | no) ;; *)
            echo "$repo#$issue: claim-chain assignee ownership is unreadable ('$chain_assignee_owned') — fail closed" >&2
            exit 2
            ;;
        esac
        if [ "$saw_chain_assignee_login" -ne 0 ]; then
            if [ "$saw_chain_assignee_login" -ne 1 ] || [ -z "$chain_assignee_login" ] ||
                { [ "$chain_assignee_owned" = yes ] && { [ "$chain_assignee_login" = none ] || ! valid_login "$chain_assignee_login"; }; } ||
                { [ "$chain_assignee_owned" = no ] && [ "$chain_assignee_login" != none ]; }; then
                echo "$repo#$issue: claim-chain assignee login is unreadable ('$chain_assignee_login') — fail closed" >&2
                exit 2
            fi
        fi
    fi
    if [ "$chain_record" -eq 1 ]; then
        case "$(lower "$chain_label_owned")" in
        no | n/a | none) ;;
        *)
            if ! valid_label "$chain_label_owned"; then
                echo "$repo#$issue: claim-chain ownership names an implausible label ('$chain_label_owned') — fail closed" >&2
                exit 2
            fi
            ;;
        esac
        case "$(lower "$chain_label_displaced")" in
        none) chain_label_displaced="" ;;
        *)
            if ! valid_label "$chain_label_displaced"; then
                echo "$repo#$issue: claim-chain displaced label is implausible ('$chain_label_displaced') — fail closed" >&2
                exit 2
            fi
            ;;
        esac
        case "$(lower "$chain_model_label_owned")" in
        no | n/a | none | '') ;;
        *)
            if ! valid_model_label "$chain_model_label_owned" ||
                ! model_matches_family_label "$chain_model_label_owned" "$chain_label_owned"; then
                echo "$repo#$issue: claim-chain ownership names an implausible model label ('$chain_model_label_owned') — fail closed" >&2
                exit 2
            fi
            ;;
        esac
        # The current leaf, not its author, owns inherited provenance. This is
        # what makes a crashed-session takeover release predecessor markers.
        label_added="$chain_label_owned"
        model_label_added="$chain_model_label_owned"
        label_displaced="$chain_label_displaced"
    fi

    case "$(lower "$direct_model_label_added")" in
    no | n/a | none | '') ;;
    *)
        if ! model_matches_family_label "$direct_model_label_added" "$label_added"; then
            echo "$repo#$issue: direct model label does not refine its owned family label — fail closed" >&2
            exit 2
        fi
        ;;
    esac

    if [ "$chain_record" -eq 1 ]; then
        proof_claim_json="$(structured_lineage_suffix "$claim_json")"
        if ! prove_assignee_lineage "$proof_claim_json" >"$owned_assignees_file"; then
            echo "$repo#$issue: inherited assignee targets lack unambiguous predecessor provenance — fail closed" >&2
            exit 2
        fi
        if ! proven_labels="$(prove_label_lineage "$proof_claim_json")"; then
            echo "$repo#$issue: inherited label targets lack unambiguous predecessor provenance — fail closed" >&2
            exit 2
        fi
        if ! proven_displaced="$(prove_displaced_lineage "$proof_claim_json")"; then
            echo "$repo#$issue: displaced-label target lacks unambiguous predecessor provenance — fail closed" >&2
            exit 2
        fi
        expected_proven_label="$label_added"
        expected_proven_model="$model_label_added"
        case "$(lower "$expected_proven_label")" in no | n/a | none | '') expected_proven_label=none ;; esac
        case "$(lower "$expected_proven_model")" in no | n/a | none | '') expected_proven_model=none ;; esac
        [ "$(sed -n '1p' <<<"$proven_labels")" = "$expected_proven_label" ] &&
            [ "$(sed -n '2p' <<<"$proven_labels")" = "$expected_proven_model" ] ||
            {
                echo "$repo#$issue: current label cleanup targets do not match proven lineage — fail closed" >&2
                exit 2
            }
        expected_proven_displaced="${label_displaced:-none}"
        [ "$proven_displaced" = "$expected_proven_displaced" ] || {
            echo "$repo#$issue: current displaced-label target does not match proven lineage — fail closed" >&2
            exit 2
        }
    elif [ "$direct_assignee_added" = yes ]; then
        printf '%s\n' "$(lower "$claim_author")" >"$owned_assignees_file"
    fi
fi

# ── Decide the marker writes ─────────────────────────────────────────────────
labels_to_remove=""
owned_label_candidates=""
append_owned_candidate() {
    case "$(lower "$1")" in
    no | n/a | none | yes | '') return 0 ;;
    esac
    if ! grep -Fqx "$1" <<<"$owned_label_candidates"; then
        owned_label_candidates="$owned_label_candidates$1"$'\n'
    fi
}
if [ "$record_present" -eq 1 ]; then
    case "$(lower "$label_added")" in
    no | n/a | none | '') ;;
    yes)
        # Legacy record: it does not say which label, so take the live ones —
        # both vocabularies, since a `yes` record predates the rename and the
        # live label could be either family.
        while IFS= read -r l; do
            [ -n "$l" ] || continue
            case "$l" in
            agent:* | claim:*)
                if valid_label "$l"; then
                    if ! grep -Fqx "$l" <<<"$labels_to_remove"; then
                        labels_to_remove="$labels_to_remove$l"$'\n'
                    fi
                    append_owned_candidate "$l"
                fi
                ;;
            esac
        done <<<"$(jq -r '.labels[].name' <<<"$issue_json")"
        while IFS= read -r l; do
            [ -n "$l" ] || continue
            case "$l" in
            agent:* | claim:*)
                if valid_label "$l"; then
                    append_owned_candidate "$l"
                fi
                ;;
            esac
        done <<<"$(jq -r '.[].labels[]?.name' "$delivery_prs_json_file")"
        ;;
    *)
        append_owned_candidate "$label_added"
        # v1 record names the label; remove it only if it is still applied.
        if jq -e --arg l "$label_added" '.labels[] | select(.name == $l)' \
            <<<"$issue_json" >/dev/null; then
            labels_to_remove="$label_added"$'\n'
        fi
        ;;
    esac
fi

for owned_model_label in "$direct_model_label_added" "$model_label_added"; do
    case "$(lower "$owned_model_label")" in
    no | n/a | none | '') continue ;;
    esac
    append_owned_candidate "$owned_model_label"
    if jq -e --arg l "$owned_model_label" '.labels[] | select(.name == $l)' \
        <<<"$issue_json" >/dev/null &&
        ! grep -Fqx "$owned_model_label" <<<"$labels_to_remove"; then
        labels_to_remove="$labels_to_remove$owned_model_label"$'\n'
    fi
done

assignees_to_remove="$lineage_tmp/assignees-to-remove"
: >"$assignees_to_remove"
while IFS= read -r owned; do
    [ -n "$owned" ] || continue
    if jq -e --arg a "$owned" 'any(.assignees[]?; (.login | ascii_downcase) == $a)' \
        <<<"$issue_json" >/dev/null; then
        printf '%s\n' "$owned" >>"$assignees_to_remove"
    fi
done <"$owned_assignees_file"

# A plan writer may have released the claim successfully and then lost the
# local plan commit. Accept a retry only when the exact branch still owns the
# latest claim, its recorded release carries this idempotency key, and every
# claim marker is already absent. A newer claim or a partial release remains a
# refusal for the caller to report and reconcile.
already_released=0
reconcile=0
if [ "$(jq -r '.superseded' <<<"$claim_json")" = "true" ]; then
    release_body="$(jq -r '.latest_release.body // empty' <<<"$claim_json")"
    if [ -z "$idempotency_key" ] || ! grep -Fq "key=$idempotency_key" <<<"$release_body" ||
        [ -n "$expected_ids" ] ||
        [ "$(jq -r '.latest_release.trusted' <<<"$claim_json")" != true ] ||
        [ -s "$assignees_to_remove" ] ||
        jq -e 'any(.labels[]?; .name | startswith("claim:") or startswith("agent:"))' \
            <<<"$issue_json" >/dev/null ||
        jq -e 'any(.[].labels[]?; .name | startswith("claim:") or startswith("agent:"))' \
            "$delivery_prs_json_file" >/dev/null; then
        if [ "$reconcile_merged" -eq 0 ]; then
            echo "$repo#$issue: claim was superseded but this handoff release cannot be proven complete" >&2
            exit 3
        fi
        reconcile=1
    fi
    already_released=$((1 - reconcile))
fi

restore_displaced=""
displaced_note=""
if [ -n "$label_displaced" ]; then
    if [ "$issue_state" = "open" ]; then
        restore_displaced="$label_displaced"
    else
        # Restoring another agent's label onto a closed issue would recreate
        # the exact stale-marker state this release exists to remove.
        displaced_note="skipped restoring \`$label_displaced\` — the issue is closed"
    fi
fi

# ── Re-bind the claim immediately before writing ─────────────────────────────
# The fetch-to-write window is where a concurrent re-claim lands, and the
# markers converge (same account, same label), so only the comment stream can
# show it. Order matters: re-read the ISSUE first — a close-then-reopen would
# sneak past --require-closed judged on the first read, and an unassignment
# changes who is trusted — then rebuild the trust list from that fresh read,
# and only then re-bind the claim under it. Compared on id AND updated_at:
# an EDITED claim comment keeps its id, and acting on the stale body parsed
# earlier would honour a record its author just corrected.
if ! recheck_issue="$(gh api "repos/$repo/issues/$issue")"; then
    echo "$repo#$issue: pre-write issue re-read failed — cannot verify, treat as unsafe" >&2
    exit 2
fi
if [ "$(jq -r '.state' <<<"$recheck_issue")" != "$issue_state" ]; then
    echo "$repo#$issue: issue state changed between read and write — leaving it for the next event" >&2
    exit 3
fi
trusted_json="$(jq --arg owner "$owner" \
    '[$owner] + [.assignees[].login] | map(ascii_downcase) | unique' \
    <<<"$recheck_issue")"
if ! lineage_timeline="$(fetch_timeline)"; then
    echo "$repo#$issue: pre-write timeline is unreadable — cannot prove claim lineage" >&2
    exit 2
fi
if ! timeline_well_formed "$lineage_timeline"; then
    echo "$repo#$issue: pre-write timeline is malformed — cannot prove claim lineage" >&2
    exit 2
fi
if ! recheck_json="$(fetch_claim)"; then
    fetch_claim_error="$(cat "$fetch_claim_error_file")"
    if [ "$fetch_claim_error" = gh ]; then
        echo "$repo#$issue: pre-write re-read failed — cannot verify, treat as unsafe" >&2
    else
        echo "$repo#$issue: pre-write $fetch_claim_error" >&2
    fi
    exit 2
fi
recheck_id="$(jq -r 'if .found then (.id | tostring) else "" end' <<<"$recheck_json")"
recheck_updated="$(jq -r '.updated // ""' <<<"$recheck_json")"
claim_updated="$(jq -r '.updated // ""' <<<"$claim_json")"
if [ "$recheck_id" != "$claim_id" ] ||
    [ "$recheck_updated" != "$claim_updated" ] ||
    [ "$(jq -c '[.lineage[] | {id, updated}]' <<<"$recheck_json")" != "$claim_lineage_fingerprint" ]; then
    echo "$repo#$issue: the claim of record changed between read and write — leaving it for the next event" >&2
    exit 3
fi
if [ "$already_released" -eq 1 ]; then
    recheck_release_id="$(jq -r '.latest_release.id // empty' <<<"$recheck_json")"
    release_id="$(jq -r '.latest_release.id // empty' <<<"$claim_json")"
    discover_delivery_prs
    if [ "$(jq -r '.superseded' <<<"$recheck_json")" != true ] || [ "$recheck_release_id" != "$release_id" ] ||
        ! jq -e 'all(.labels[]?; .name | (startswith("claim:") or startswith("agent:")) | not)' <<<"$recheck_issue" >/dev/null ||
        ! jq -e 'all(.[].labels[]?; .name | (startswith("claim:") or startswith("agent:")) | not)' "$delivery_prs_json_file" >/dev/null; then
        echo "$repo#$issue: prior release changed or claim markers reappeared — leaving it for reconciliation" >&2
        exit 3
    fi
    echo "$repo#$issue: previous branch release verified; idempotent retry" >&2
    [ "$reconcile_merged" -eq 1 ] || exit 0
    # Success either way; the full evidence only decides about the proof line.
    reconcile=1
fi
if [ "$reconcile" -eq 0 ] && [ "$(jq -r '.superseded' <<<"$recheck_json")" = "true" ]; then
    echo "$repo#$issue: a release appeared before marker cleanup — leaving it for reconciliation" >&2
    exit 3
fi
if [ "$claim_author_was_live" -eq 1 ] &&
    [ "$(lower "$claim_author")" != "$(lower "$owner")" ] &&
    ! jq -e --arg a "$(lower "$claim_author")" \
        'any(.assignees[]?; (.login | ascii_downcase) == $a)' <<<"$recheck_issue" >/dev/null; then
    echo "$repo#$issue: the current claimant was unassigned between read and write — leaving it for the next event" >&2
    exit 3
fi
while IFS= read -r omitted; do
    [ -n "$omitted" ] || continue
    if jq -e --arg a "$omitted" 'any(.assignees[]?; (.login | ascii_downcase) == $a)' \
        <<<"$recheck_issue" >/dev/null; then
        echo "$repo#$issue: an omitted predecessor assignee became live before write — leaving it for the next event" >&2
        exit 3
    fi
done < <(sort -u "$omitted_assignees_file")

# Marker presence plus comment lineage cannot distinguish continuous ownership
# from a removal followed by an independent same-value re-add. Immediately
# before destructive writes, prove that every assignee/family/model cleanup
# target stayed uninterrupted since the current trusted leaf committed. The
# transaction producer proves inherited continuity up to that leaf; this check
# extends the same invariant from the leaf to cleanup time.
marker_continuous_since_leaf() {
    local kind="$1" marker="$2" timeline="$3"
    jq -e --arg kind "$kind" --arg marker "$(lower "$marker")" --arg since "$claim_created" '
        all(.[];
            if $kind == "assignee" and .event == "unassigned"
                and (.assignee.login | ascii_downcase) == $marker then
                .created_at < $since
            elif $kind == "label" and .event == "unlabeled"
                and (.label.name | ascii_downcase) == $marker then
                .created_at < $since
            else true
            end)
    ' <<<"$timeline" >/dev/null
}

if [ -s "$assignees_to_remove" ] || [ -n "$labels_to_remove" ]; then
    cleanup_timeline="$lineage_timeline"
    while IFS= read -r cleanup_assignee; do
        [ -n "$cleanup_assignee" ] || continue
        if ! marker_continuous_since_leaf assignee "$cleanup_assignee" "$cleanup_timeline"; then
            echo "$repo#$issue: assignee '$cleanup_assignee' lacks uninterrupted ownership through cleanup — leaving markers untouched" >&2
            exit 3
        fi
    done <"$assignees_to_remove"
    while IFS= read -r cleanup_label; do
        [ -n "$cleanup_label" ] || continue
        if ! marker_continuous_since_leaf label "$cleanup_label" "$cleanup_timeline"; then
            echo "$repo#$issue: label '$cleanup_label' lacks uninterrupted ownership through cleanup — leaving markers untouched" >&2
            exit 3
        fi
    done <<<"$labels_to_remove"
fi

# ── Execute ──────────────────────────────────────────────────────────────────
run_write() {
    if [ "$dry_run" -eq 1 ]; then
        # To stderr: callers redirect the wrapped command's stdout to
        # /dev/null, which would swallow the plan line this exists to show.
        echo "DRY-RUN: $*" >&2
        return 0
    fi
    "$@"
}

marker_failed=0
released_lines=""
note() { released_lines="$released_lines- $1"$'\n'; }
remove_claim_label_from() {
    local target_kind="$1" target_num="$2" l="$3"
    run_write gh "$target_kind" edit "$target_num" --repo "$repo" --remove-label "$l" >/dev/null
}

# Print the first part of the reconcile evidence that does not hold, or nothing.
# The delivery is read after the comments; see read_delivery.
unproven_part() {
    local owned
    # A legacy `yes` record names no label, so it cannot own one on the PR.
    owned="$([ "$(lower "$label_added")" = yes ] || printf '%s' "$owned_label_candidates")"
    jq -r --arg repo "$(lower "$repo")" --arg branch "$match_branch" --arg key "$own_key" \
        --argjson pr "$delivery_pr" --argjson issue "$delivery_issue" \
        --arg ids "$verified_ids" --arg expected "$expected_ids" \
        --arg owned "$owned" --rawfile assigned "$owned_assignees_file" "$closes_issue"'
        def claims: [.labels[].name | select(startswith("claim:") or startswith("agent:"))];
        def need($holds; $part): if $holds then empty else $part end;
        [need($issue | closes_issue($pr; $repo); "it is no longer a merged PR that closes the completed issue"),
         need(($issue | claims) == []; "a claim label is live on the issue"),
         need(all($issue.assignees[].login | ascii_downcase; IN($assigned | split("\n")[]) | not);
              "an assignee of the claim is still assigned"),
         need($pr.isCrossRepository == false; "the PR is not from this repository"),
         need($pr.headRefName == $branch; "the PR has another head branch"),
         need("\(.id):\(.latest_release.id):closed" == $ids and (.later_claim | not);
              "a newer claim or release appeared"),
         need(.created < $pr.mergedAt and .updated < $pr.mergedAt; "the claim does not predate the merge"),
         need(all(.releases[]; .updated_at == .created_at); "a release comment was edited"),
         need((.author | ascii_downcase) as $claimant | any(.releases[]; (.user.login | ascii_downcase) as $by
              | ($by == "github-actions[bot]" and .created_at >= $pr.mergedAt)
                or ($by == $claimant and (.body | test($key))));
              "no release by the automation after the merge, or by the claimant with this key"),
         need(($pr | claims) - ($owned | split("\n")) == []; "the PR carries a claim label the record does not name"),
         need($expected == "" or ($pr | claims) == []; "a claim label came back on the PR")
        ][0] // empty' <<<"$recheck_json"
}
if [ "$reconcile" -eq 1 ]; then
    refusal=3
    if ! read_delivery || ! unproven="$(unproven_part)"; then
        unproven="the evidence is unreadable"
        refusal=2
    fi
    if [ -n "$unproven" ]; then
        [ "$already_released" -eq 0 ] || exit 0
        echo "$repo#$issue: claim was superseded but this delivery cannot be reconciled with PR #$pr_number: $unproven" >&2
        exit "$refusal"
    fi
    mirrors="$(jq -r '.labels[].name | select(startswith("claim:") or startswith("agent:"))' <<<"$delivery_pr")"
    while IFS= read -r l; do
        [ -z "$l" ] || remove_claim_label_from pr "$pr_number" "$l" || marker_failed=1
    done <<<"$mirrors"
    [ "$dry_run" -eq 0 ] || exit 0
    # After a write the same evidence has to hold again, now without a claim label.
    expected_ids="$verified_ids"
    if [ -n "$mirrors" ] && { [ "$marker_failed" -eq 1 ] || ! read_delivery ||
        ! unproven="$(unproven_part)" || [ -n "$unproven" ]; }; then
        echo "$repo#$issue: not proven after the claim label write on PR #$pr_number: ${unproven:-the write or the read after it failed} — re-run to retry" >&2
        exit 4
    fi
    echo "RELEASE-VERIFIED $verified_ids"
    exit 0
fi

if [ -n "$labels_to_remove" ]; then
    while IFS= read -r l; do
        [ -n "$l" ] || continue
        if remove_claim_label_from issue "$issue" "$l"; then
            note "\`$l\` label: removed"
        else
            marker_failed=1
            echo "$repo#$issue: failed to remove label '$l'" >&2
        fi
    done <<<"$labels_to_remove"
elif [ "$record_present" -eq 1 ]; then
    note "claim label: none to remove (the claim record says the claim did not add one, or it is already gone)"
fi

if [ -s "$delivery_pr_numbers_file" ] && [ -n "$owned_label_candidates" ]; then
    while IFS= read -r pr_num; do
        [ -n "$pr_num" ] || continue
        while IFS= read -r l; do
            [ -n "$l" ] || continue
            [ "$l" != "$restore_displaced" ] || continue
            if jq -e --argjson n "$pr_num" --arg l "$l" \
                'any(.[] | select(.number == $n) | .labels[]?; .name == $l)' "$delivery_prs_json_file" >/dev/null; then
                if remove_claim_label_from pr "$pr_num" "$l"; then
                    note "PR #$pr_num \`$l\` label: removed"
                else
                    marker_failed=1
                    echo "$repo#$issue: failed to remove label '$l' from PR #$pr_num" >&2
                fi
            fi
        done <<<"$owned_label_candidates"
    done <"$delivery_pr_numbers_file"
fi

if [ -n "$restore_displaced" ]; then
    if run_write gh issue edit "$issue" --repo "$repo" --add-label "$restore_displaced" >/dev/null; then
        note "displaced label \`$restore_displaced\`: restored"
    else
        marker_failed=1
        echo "$repo#$issue: failed to restore displaced label '$restore_displaced'" >&2
    fi
fi
if [ -n "$displaced_note" ]; then
    note "$displaced_note"
fi

# Verify by re-reading BOTH the issue and every discovered delivery PR (either
# the single explicit --pr target or all open delivery PRs) before touching
# assignees so a non-sticking label write preserves the trusted assignment
# interval for retry.
if [ "$dry_run" -eq 0 ] && [ "$marker_failed" -eq 0 ] &&
    { [ -n "$labels_to_remove" ] || [ -n "$restore_displaced" ] || [ -s "$delivery_pr_numbers_file" ]; }; then
    if ! post_issue_json="$(gh api "repos/$repo/issues/$issue")"; then
        marker_failed=1
        echo "$repo#$issue: post-write issue re-read failed — cannot confirm claim label removal" >&2
    else
        while IFS= read -r l; do
            [ -n "$l" ] || continue
            [ "$l" != "$restore_displaced" ] || continue
            if jq -e --arg l "$l" 'any(.labels[]?; .name == $l)' <<<"$post_issue_json" >/dev/null; then
                marker_failed=1
                echo "$repo#$issue: label '$l' still present on issue after removal" >&2
            fi
        done <<<"$owned_label_candidates"
        if [ -n "$restore_displaced" ] &&
            ! jq -e --arg l "$restore_displaced" 'any(.labels[]?; .name == $l)' <<<"$post_issue_json" >/dev/null; then
            marker_failed=1
            echo "$repo#$issue: displaced label '$restore_displaced' missing on issue after restore" >&2
        fi
    fi
    while IFS= read -r pr_num; do
        [ -n "$pr_num" ] || continue
        if ! post_pr_json="$(gh pr view "$pr_num" --repo "$repo" --json number,state,labels)"; then
            marker_failed=1
            echo "$repo#$issue: post-write re-read of PR #$pr_num failed — cannot confirm claim label removal" >&2
            continue
        fi
        while IFS= read -r l; do
            [ -n "$l" ] || continue
            [ "$l" != "$restore_displaced" ] || continue
            if jq -e --arg l "$l" 'any(.labels[]?; .name == $l)' <<<"$post_pr_json" >/dev/null; then
                marker_failed=1
                echo "$repo#$issue: label '$l' still present on PR #$pr_num after removal" >&2
            fi
        done <<<"$owned_label_candidates"
    done <"$delivery_pr_numbers_file"
fi

# Assignee LAST among the marker writes, so a failed earlier write leaves the
# assignment in place. Once assignee removal succeeds, a retry can still trust
# the exact historical claim body through its proven assignment interval; do
# not manufacture a new assignment interval as compensation.
assignee_order="$lineage_tmp/assignee-order"
claim_author_lower="$(lower "$claim_author")"
{
    grep -Fvx "$claim_author_lower" "$assignees_to_remove" || true
    grep -Fx "$claim_author_lower" "$assignees_to_remove" || true
} >"$assignee_order"
if [ -s "$assignee_order" ]; then
    while IFS= read -r assignee_to_remove; do
        [ -n "$assignee_to_remove" ] || continue
        if [ "$marker_failed" -eq 1 ]; then
            note "assignee \`$assignee_to_remove\`: left in place — an earlier write failed and an assignment keeps the retry trusted"
        elif run_write gh issue edit "$issue" --repo "$repo" --remove-assignee "$assignee_to_remove" >/dev/null; then
            note "assignee \`$assignee_to_remove\`: removed"
        else
            marker_failed=1
            echo "$repo#$issue: failed to remove assignee '$assignee_to_remove'" >&2
        fi
    done <"$assignee_order"
elif [ "$record_present" -eq 1 ]; then
    note "assignee: left in place (the proven ownership set is empty or its members are already gone)"
fi

if [ "$record_present" -eq 0 ]; then
    note "no claim record survived in the claim comment — markers left untouched; this comment alone records the release"
fi

# The supersede comment is posted ONLY when every marker write succeeded: a
# release comment over a surviving marker reads as settled to every sweep,
# and a re-run would exit 3 instead of retrying the failed write.
if [ "$marker_failed" -eq 1 ]; then
    echo "$repo#$issue: partial release — supersede comment withheld; re-run to retry the failed writes" >&2
    exit 4
fi

body="Claim released — $reason. (Supersedes the claim record above.)

Released by claim-release automation:
$released_lines"

if [ "$dry_run" -eq 1 ]; then
    echo "DRY-RUN: gh issue comment $issue --repo $repo --body-file - <<BODY"
    printf '%s\n' "$body"
    echo "BODY"
elif ! printf '%s\n' "$body" | gh issue comment "$issue" --repo "$repo" --body-file - >/dev/null; then
    echo "$repo#$issue: failed to post the supersede comment — the release is NOT recorded; re-run to retry" >&2
    exit 1
fi

echo "$repo#$issue: claim released"
