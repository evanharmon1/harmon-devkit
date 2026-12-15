#!/usr/bin/env bash
# File one authorized review follow-up. triage-apply owns Priority (AI), Tier
# and organization rating fields; personal creation supplies the three labels.
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: file-review-finding.sh --repo OWNER/REPO --repo-root PATH
  --owner-type personal|organization --title TITLE --body-file PATH
  --source-pr SOURCE --reviewer SOURCE --reviewer-priority P0|P1|P2|P3|unbadged
  --adjudicated-priority P0|P1|P2|P3 --impact V --risk V --complexity V
  [--work-type-label LABEL | --issue-type TYPE] [--label LABEL]...
  [--inapplicable AXIS]... [--milestone MILESTONE]
P3: as above with --adjudicated-priority P3 --file PATH [--polish-threshold N],
  and without --body-file.

Supply complete agent-authored classification, including ai-generated and all
required label axes. The metadata checker validates owner type and vocabulary.
SOURCE names the PR URL, or the branch when the local round precedes a PR.
Reviewer priority comes from the finding text, never integration's null record.
Priority (AI) is the lowercase adjudicated priority; unbadged + P3 is refused.
Requires workflow authorization and TRIAGE_EXECUTE=1; never sets that approval.
Stdout: created issue number, including on a post-create failure. Non-zero means
unfinished filing: retain that number and resolve the blocker, never recreate.

An adjudicated P3 is not filed on its own. Its line "- [ ] [CI] `PATH` — TITLE
(from SOURCE)" goes to the one open collector for its single area:* label: the
issue labelled umbrella and that area whose title starts "(P3): " and whose
rendered Provenance holds "Collector scope: <area label>"; fenced text never
counts. P3 requires the task work type and refuses --label human. A line
already there, ticked or not, is not appended again; the append is preflighted
and its exact edit receipt verified. A collector still labelled needs-triage is
a blocker. New collectors carry umbrella and needs-triage through verification.
If first creates race, the later writer verifies its finding on the earliest
collector and closes its own unchanged duplicate. Stdout is the winning number
on success or the newly created number on a post-create failure.
When its open lines number more than N (default 10), stderr reports that a
polish issue is due and names every open line.
HELP
}

die() {
    echo "file-review-finding: $*" >&2
    exit 2
}

asset_dir="$(cd "$(dirname "$0")" && pwd -P)"
. "$asset_dir/github-remote.sh"
triage="$asset_dir/../../triage/assets/triage-apply.sh"
repo="" root="" owner_type="" title="" body="" source_pr="" reviewer=""
reviewer_priority="" adjudicated_priority="" impact="" risk="" complexity=""
work_type="" issue_type="" milestone="" file="" threshold=""
labels=() inapplicable=()
while [ "$#" -gt 0 ]; do
    case "$1" in
    --help)
        usage
        exit 0
        ;;
    --repo | --repo-root | --owner-type | --title | --body-file | --source-pr | --reviewer | \
        --reviewer-priority | --adjudicated-priority | --impact | --risk | --complexity | \
        --work-type-label | --issue-type | --label | --inapplicable | --milestone | --file | \
        --polish-threshold)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die "missing value for $1"
        case "$1" in
        --repo) repo="$2" ;;
        --repo-root) root="$2" ;;
        --owner-type) owner_type="$2" ;;
        --title) title="$2" ;;
        --body-file) body="$2" ;;
        --source-pr) source_pr="$2" ;;
        --reviewer) reviewer="$2" ;;
        --reviewer-priority) reviewer_priority="$2" ;;
        --adjudicated-priority) adjudicated_priority="$2" ;;
        --impact) impact="$2" ;;
        --risk) risk="$2" ;;
        --complexity) complexity="$2" ;;
        --work-type-label) work_type="$2" ;;
        --issue-type) issue_type="$2" ;;
        --label) labels+=("$2") ;;
        --inapplicable) inapplicable+=("$2") ;;
        --milestone) milestone="$2" ;;
        --file) file="$2" ;;
        --polish-threshold) threshold="$2" ;;
        esac
        shift 2
        ;;
    *) die "unknown argument: $1" ;;
    esac
done
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "expected --repo OWNER/REPO"
# An adjudicated P3 is collected, not filed: one line on its area's collector.
collect=0
[ "$adjudicated_priority" != P3 ] || collect=1
if [ "$collect" = 1 ]; then
    [ -d "$root" ] && [ -z "$body" ] || die "a P3 finding takes --repo-root and --file, not --body-file"
else
    [ -d "$root" ] && [ -f "$body" ] || die "readable --repo-root and --body-file required"
    [ -z "$file$threshold" ] || die "--file and --polish-threshold apply only to an adjudicated P3"
fi
root="$(git -C "$root" rev-parse --show-toplevel 2>/dev/null)" ||
    die "--repo-root must be inside a Git checkout"
[ -n "$title" ] && [ -n "$source_pr" ] && [ -n "$reviewer" ] &&
    [ -n "$impact" ] && [ -n "$risk" ] && [ -n "$complexity" ] || die "missing required filing inputs"
case "$source_pr$reviewer$title" in
*$'\r'* | *$'\n'*) die "--source-pr, --reviewer and --title must not contain CR or LF" ;;
esac
case "$reviewer_priority" in P0 | P1 | P2 | P3 | unbadged) ;; *) die "invalid reviewer priority" ;; esac
case "$adjudicated_priority" in
P0) priority_ai=p0 ;;
P1) priority_ai=p1 ;;
P2) priority_ai=p2 ;;
P3) priority_ai=p3 ;;
*) die "invalid adjudicated priority" ;;
esac
if [ "$reviewer_priority" = unbadged ] && [ "$priority_ai" = p3 ]; then
    die "an unbadged finding is adjudicated at least P2; unbadged + P3 is invalid"
fi
if [ "$collect" = 1 ]; then
    case "$file" in
    '' | *$'\r'* | *$'\n'* | *'`'*) die "a P3 finding requires a one-line --file without backticks" ;;
    esac
    threshold="${threshold:-10}"
    [[ "$threshold" =~ ^[1-9][0-9]*$ ]] || die "--polish-threshold must be a positive integer"
    # --repo is OWNER/REPO and the remote binding is to github.com, so every
    # collector read and write must go to github.com as well.
    [ "${GH_HOST:-github.com}" = github.com ] ||
        die "P3 collection supports github.com only; GH_HOST is $GH_HOST"
    # Pin it, so no gh call or child helper falls back to another configured host.
    export GH_HOST=github.com
    # The collector is agent work of the task type, never a human item.
    work_type="$(printf '%s' "$work_type" | tr '[:upper:]' '[:lower:]')"
    case "$owner_type:$work_type:$issue_type" in
    personal:task: | organization::Task) ;;
    *) die "a P3 collector requires the task work type (--work-type-label task or --issue-type Task)" ;;
    esac
    area=""
    for i in "${!labels[@]}"; do
        label="$(printf '%s' "${labels[$i]}" | tr '[:upper:]' '[:lower:]')"
        labels[$i]="$label"
        case "$label" in
        human) die "a P3 collector is agent work; --label human is refused" ;;
        area:*)
            [ -z "$area" ] || die "a P3 finding needs exactly one area:* label"
            area="$label"
            ;;
        esac
    done
    [ -n "$area" ] || die "a P3 finding needs exactly one area:* label"
fi
case "$owner_type" in
personal)
    [ -n "$work_type" ] && [ -z "$issue_type" ] || die "personal filing requires only --work-type-label"
    labels+=("$work_type" "impact:$impact" "risk:$risk" "complexity:$complexity")
    ;;
organization)
    [ -n "$issue_type" ] && [ -z "$work_type" ] || die "organization filing requires only --issue-type"
    ;;
*) die "invalid --owner-type" ;;
esac
[ "${TRIAGE_EXECUTE:-0}" = 1 ] || die "filing requires workflow-authorized TRIAGE_EXECUTE=1"

# Resolve input before changing directory; receipts and classification both use
# the validated target checkout. No command string is ever evaluated.
[ "$collect" = 1 ] || body="$(cd "$(dirname "$body")" && pwd -P)/$(basename "$body")"
cd "$root"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/file-review-finding.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# Full metadata preflight for a draft title and body; every create and the
# collector's body edit run it, then verify their exact argv's receipt.
preflight() {
    local metadata=(--repo "$repo" --repo-root . --owner-type "$owner_type"
        --title "$1" --body-file "$2" --agent-authored)
    if [ "$owner_type" = personal ]; then
        metadata+=(--work-type-label "$work_type")
    else
        metadata+=(--issue-type "$issue_type" --impact "$impact" --risk "$risk" --complexity "$complexity")
    fi
    for label in "${labels[@]+"${labels[@]}"}"; do
        # --work-type-label already supplies this label to the checker.
        if [ "$owner_type" = personal ] && [ "$label" = "$work_type" ]; then continue; fi
        metadata+=(--label "$label")
    done
    for axis in "${inapplicable[@]+"${inapplicable[@]}"}"; do metadata+=(--inapplicable "$axis"); done
    "$asset_dir/check-issue-metadata.sh" "${metadata[@]}" >&2
}

# P3 collector. Reads go through the shared structure pass, so fenced example
# text is never a scope line, a heading or a criterion. A line's key is the
# text after its checkbox: a ticked copy counts as already collected, with or
# without the " — fixed in #N" that tick-p3-line.sh appends.
bind_repo() {
    local name remote_repo want
    want="$(printf 'github.com/%s' "$repo" | tr '[:upper:]' '[:lower:]')"
    for name in $(git remote); do
        remote_repo="$(normalize_github_remote "$(git remote get-url "$name" 2>/dev/null)" || true)"
        [ "$remote_repo" != "$want" ] || return 0
    done
    die "--repo-root has no GitHub remote matching --repo $repo"
}
# Prints "<acceptance start> <last nonblank line in it> <section end> <scope 0|1>".
analyze() {
    bash "$asset_dir/parse-issue-markdown.sh" --structure "$1" >"$1.structure" ||
        die "collector body is outside the issue authoring profile: $1"
    SCOPE="$scope" awk '
      match($0, /^ ? ? ?##[[:space:]]+/) {
        section = substr($0, RSTART + RLENGTH)
        sub(/[[:space:]]+#+[[:space:]]*$/, "", section)
        sub(/[[:space:]]+$/, "", section)
        section = tolower(section)
        if (section == "acceptance criteria") { if (!start) start = NR }
        else if (start && !end) end = NR
        next
      }
      section == "acceptance criteria" && !end && /[^[:space:]]/ { last = NR }
      section == "provenance" && tolower($0) == tolower(ENVIRON["SCOPE"]) { scope = 1 }
      END { printf "%d %d %d %d\n", start, last, end ? end : NR + 1, scope }
    ' "$1.structure"
}
# Rendered task items inside Acceptance criteria; --criteria lists open ones.
section_items() {
    bash "$asset_dir/parse-issue-markdown.sh" "$1" "$tmp/collector.md" |
        awk -F: -v start="$start" -v end="$end" '$1 > start && $1 < end { sub(/^[0-9]+:/, ""); print }'
}
read_collector() {
    local mode="${1:-ready}" attempt
    for attempt in 1 2 3 4 5; do
        gh issue view "$collector" --repo "$repo" --json state,title,labels,body >"$tmp/view.json" ||
            die "could not read collector $repo#$collector"
        jq -e --arg area "$area" '.state == "OPEN" and (.title | startswith("(P3): ")) and
            ([.labels[].name | ascii_downcase] | index("umbrella") != null and
             index($area) != null and index("human") == null)' "$tmp/view.json" >/dev/null ||
            die "$repo#$collector is not an open agent $area P3 collector"
        if jq -e 'any(.labels[]; (.name | ascii_downcase) == "needs-triage")' "$tmp/view.json" >/dev/null; then
            [ "$mode" != pending ] || break
            # Only a concurrent creator can be waiting on the earlier writer.
            [ "$mode" = wait ] && [ "$attempt" -lt 5 ] ||
                die "collector $repo#$collector still carries needs-triage; finish its classification first"
            sleep "$attempt"
        else
            [ "$mode" != pending ] || die "collector $repo#$collector lost needs-triage before verification"
            break
        fi
    done
    if [ "$owner_type" = personal ]; then
        jq -e --rawfile types "$tmp/work-types" '
            ($types | ascii_downcase | split("\n")) as $known |
            [.labels[].name | ascii_downcase | select(. as $l | $known | index($l))] == ["task"]
        ' "$tmp/view.json" >/dev/null || die "collector $repo#$collector must have the task work type"
    else
        "$triage" native-type --repo "$repo" --issue "$collector" |
            jq -e '.state == "set" and .name == "Task"' >/dev/null ||
            die "collector $repo#$collector must have native Type Task"
    fi
    jq -r '.body // ""' "$tmp/view.json" | tr -d '\r' >"$tmp/collector.md" ||
        die "could not read collector $repo#$collector"
    collector_title="$(jq -r .title "$tmp/view.json")"
    analyze "$tmp/collector.md" >"$tmp/bounds"
    read -r start last end scope_found <"$tmp/bounds"
    [ "$start" -gt 0 ] && [ "$scope_found" = 1 ] ||
        die "collector $repo#$collector lacks a rendered Acceptance criteria section or scope line"
    section_items --tasks >"$tmp/tasks" || die "could not read collector $repo#$collector criteria"
    section_items --criteria >"$tmp/open" || die "could not read collector $repo#$collector criteria"
}
count_key() {
    KEY="$key" awk 'sub(/^ *([-*+]|[0-9]+[.)]) \[[ xX]\] /, "") { sub(/ — fixed in #[0-9]+$/, ""); if ($0 == ENVIRON["KEY"]) n++ }
        END { print n + 0 }' "$tmp/tasks"
}
report_polish() {
    open_count="$(wc -l <"$tmp/open" | tr -d ' ')"
    [ "$open_count" -gt "$threshold" ] || return 0
    echo "file-review-finding: polish issue due for $repo#$collector: $open_count open lines exceed threshold $threshold" >&2
    while IFS= read -r open_line; do
        printf 'file-review-finding: polish line: %s\n' "$open_line" >&2
    done <"$tmp/open"
}
# gh issue list --label uses the search index. Always read the repository
# connection too, including after create, before deciding which number wins.
discover() {
    local candidates candidate
    gh api graphql --paginate --slurp -f owner="${repo%%/*}" -f repo="${repo#*/}" \
        -f query='query($owner:String!, $repo:String!, $endCursor:String) {
          repository(owner:$owner, name:$repo) {
            issues(first:100, after:$endCursor, states:OPEN, labels:["umbrella"]) {
              pageInfo { hasNextPage endCursor }
              nodes { number title body labels(first:100) { nodes { name } pageInfo { hasNextPage } } }
            }
          }
        }' >"$tmp/pages.json" || die "could not query $area collectors"
    jq -e 'map(.data.repository.issues) |
        if length > 0 and all(.[]; (.nodes | type == "array") and
            all(.nodes[]; (.number | type == "number") and (.title | type == "string") and (.body | type == "string")))
            and .[-1].pageInfo.hasNextPage == false
        then [.[].nodes[] | select(.title | startswith("(P3): ")) |
            if .labels.pageInfo.hasNextPage == false then .labels = .labels.nodes
            else error("incomplete collector labels") end]
        else error("incomplete issue connection") end' "$tmp/pages.json" >"$tmp/direct.json" ||
        die "could not read $area collectors"
    # Search can add a candidate but can never prove our create is visible.
    gh issue list --repo "$repo" --state open --label umbrella --label "$area" \
        --limit 1000 --json number,title,body,labels >"$tmp/search.json" || die "could not list $area collectors"
    jq -es 'if length == 2 and all(.[]; type == "array") then add | unique_by(.number)
        else error("invalid issue listing") end' "$tmp/direct.json" "$tmp/search.json" >"$tmp/found.json" ||
        die "could not read $area collectors"
    matches=""
    candidates="$(jq -r --arg area "$area" '[.[] | select(.title | startswith("(P3): ")) |
        select(any(.labels[]; (.name | ascii_downcase) == $area)) | .number] | sort | .[]' \
        "$tmp/found.json")" || die "could not read $area collectors"
    while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        jq -r --argjson n "$candidate" '.[] | select(.number == $n) | .body // ""' "$tmp/found.json" |
            tr -d '\r' >"$tmp/candidate.md"
        analyze "$tmp/candidate.md" >"$tmp/bounds"
        read -r _ _ _ scope_found <"$tmp/bounds"
        [ "$scope_found" = 0 ] || matches="${matches:+$matches }$candidate"
    done <<<"$candidates"
}
append_finding() {
    local appended tries edit
    read_collector "${1:-ready}"
    appended=0 tries=0
    # Append after the section's last rendered line. An issue-body edit is
    # last-write-wins: re-reading right before the edit narrows the race
    # (it cannot close it), and the edit is re-read and must hold it once.
    while [ "$(count_key)" = 0 ]; do
        LINE="$line" awk -v at="$([ "$last" -gt 0 ] && echo "$last" || echo "$start")" \
            '{ print } NR == at { print ENVIRON["LINE"] }' "$tmp/collector.md" >"$tmp/next.md"
        preflight "$collector_title" "$tmp/next.md"
        edit=(gh issue edit "$collector" --repo "$repo" --body-file "$tmp/next.md")
        "$asset_dir/verify-issue-receipt.sh" --repo-root . -- "${edit[@]}" >&2
        cp "$tmp/collector.md" "$tmp/first.md"
        read_collector
        if cmp -s "$tmp/first.md" "$tmp/collector.md"; then
            "${edit[@]}" >&2 </dev/null ||
                die "collector $repo#$collector append failed; re-read it before retrying"
            read_collector
            [ "$(count_key)" = 1 ] ||
                die "collector $repo#$collector append unverified; re-read it before retrying"
            appended=1
            break
        fi
        tries=$((tries + 1))
        [ "$tries" -lt 3 ] ||
            die "collector $repo#$collector changed before each of $tries edits; re-run later"
    done
    [ "$appended" = 1 ] || echo "file-review-finding: already collected in $repo#$collector" >&2
}
if [ "$collect" = 1 ]; then
    bind_repo
    line="- [ ] [CI] \`$file\` — $title (from $source_pr)"
    key="${line#- \[ \] }"
    scope="Collector scope: $area"
    labels+=(umbrella)
    if [ "$owner_type" = personal ]; then
        "$triage" work-types --repo "$repo" >"$tmp/work-types" || die "could not read work types"
    fi
    discover
    case "$matches" in
    *' '*) die "several open $area collectors ($matches); merge them before collecting" ;;
    ?*)
        collector="$matches"
        append_finding
        printf 'file-review-finding: verified P3 finding on %s#%s\n' "$repo" "$collector" >&2
        printf '%s\n' "$collector"
        report_polish
        exit 0
        ;;
    esac
    # No open collector: file one through the ordinary pipeline below.
    title="(P3): Polish open findings in ${area#area:}"
    {
        printf '## Problem\n\nOpen P3 review findings for %s, one line each with its file and source\n' \
            "\`$area\`"
        printf 'pull request. Fix a line in passing when touching its file; when the open\n'
        printf 'lines pass the polish threshold, they become one polish issue.\n\n'
        printf '## Acceptance criteria\n\n%s\n\n' "$line"
        printf '%s\n' '## Verify' '' \
            'Recheck a line with its own fields: the commits since its source that touch' \
            'its file, then the cited line (or a search for a distinctive source token' \
            'when no line is cited). If that output does not show the finding, recheck the' \
            'code at the cited location (the line may have moved, and a finding'"'"'s text is a' \
            'description, not source text); prune a line only once the defect is confirmed' \
            'gone. Pruning stays a groom decision, never the result of one lookup. A changed' \
            'file alone only prompts this recheck.' '' '```sh' \
            "git log --oneline <source-PR-head>..HEAD -- <file>  # branch source: <branch>..HEAD" \
            "sed -n '<line>p' <file>  # no line cited: git grep -n -e '<distinctive source token>' -- <file>" \
            '```' ''
        printf '## Provenance\n\n%s\nPriority (AI): %s\n' "$scope" "$priority_ai"
    } >"$tmp/body.md"
else
    cat "$body" >"$tmp/body.md"
    # Use the metadata checker's shared structure pass: fenced examples are blanked
    # and the same bounded Markdown authoring profile governs both readers.
    bash "$asset_dir/parse-issue-markdown.sh" --structure "$tmp/body.md" >"$tmp/structure"
    {
        if ! awk '
          match($0, /^ ? ? ?##[[:space:]]+/) {
            text = substr($0, RSTART + RLENGTH)
            sub(/[[:space:]]+#+[[:space:]]*$/, "", text)
            sub(/[[:space:]]+$/, "", text)
            if (tolower(text) == "provenance") found = 1
          }
          END { exit !found }
        ' "$tmp/structure"; then
            printf '\n\n## Provenance\n'
        fi
        printf '\nSource PR: %s\nReviewer: %s\nReviewer badge: %s\n' \
            "$source_pr" "$reviewer" "$reviewer_priority"
        if [ "$reviewer_priority" != "$adjudicated_priority" ]; then
            printf 'Adjudicated badge: %s\n' "$adjudicated_priority"
        fi
        printf 'Priority (AI): %s\n' "$priority_ai"
    } >>"$tmp/body.md"
fi

preflight "$title" "$tmp/body.md"

create=(gh issue create --repo "$repo" --title "$title" --body-file "$tmp/body.md")
for label in "${labels[@]+"${labels[@]}"}"; do create+=(--label "$label"); done
if [ "$collect" = 1 ] || [ "${#inapplicable[@]}" -gt 0 ]; then create+=(--label needs-triage); fi
[ -z "$issue_type" ] || create+=(--type "$issue_type")
[ -z "$milestone" ] || create+=(--milestone "$milestone")
"$asset_dir/verify-issue-receipt.sh" --repo-root . -- "${create[@]}" >&2
issue_url="$("${create[@]}" </dev/null)" || exit $?
issue="${issue_url##*/}"
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || die "create returned no issue number; inspect GitHub before retrying: $issue_url"
# On any failure after creation retain its number. A successful concurrent
# creator may instead need to return the earlier collector it appended to.
if [ "$collect" = 1 ]; then
    trap 'printf "%s\n" "$issue"; rm -rf "$tmp"' EXIT
    [ "$(printf '%s' "$issue_url" | tr '[:upper:]' '[:lower:]')" = \
        "$(printf 'https://github.com/%s/issues/%s' "$repo" "$issue" | tr '[:upper:]' '[:lower:]')" ] ||
        die "unexpected collector URL; inspect GitHub before retrying: $issue_url"
else
    printf '%s\n' "$issue"
fi

incomplete() {
    gh issue edit "$issue" --repo "$repo" --add-label needs-triage >&2 ||
        echo "file-review-finding: could not mark $repo#$issue needs-triage" >&2
    echo "file-review-finding: incomplete filing $repo#$issue: $*; do not recreate" >&2
    exit 1
}
triage_options=()
if [ "$collect" = 1 ]; then
    collector="$issue"
    read_collector pending
    [ "$(count_key)" = 1 ] || die "collector $repo#$issue missing its initial finding"
    triage_options+=(--defer-triage-removal)
fi
"$triage" label --repo "$repo" --issue "$issue" "${triage_options[@]+"${triage_options[@]}"}" --impact "$impact" \
    --risk "$risk" --complexity "$complexity" --priority-ai "$priority_ai" --execute >&2 ||
    incomplete "classification/Priority (AI) application failed"

# Independently read back the stored classification; a successful writer exit
# alone is not evidence that the new issue is complete.
stored="$(gh issue view "$issue" --repo "$repo" --json labels)" || incomplete "label read failed"
if [ "$collect" = 1 ]; then
    stored="$(jq '.labels[].name |= ascii_downcase' <<<"$stored")" || incomplete "invalid labels"
    jq -e 'any(.labels[]; .name == "needs-triage")' <<<"$stored" >/dev/null ||
        incomplete "needs-triage removed before verification"
fi
for label in "${labels[@]+"${labels[@]}"}" "priority-ai:$priority_ai"; do
    if [ "$owner_type" = organization ] && [ "$label" = "priority-ai:$priority_ai" ]; then continue; fi
    jq -e --arg label "$label" 'any(.labels[]; .name == $label)' <<<"$stored" >/dev/null ||
        incomplete "missing label $label"
done
# A pin is a modifier, not a Tier. Reuse the validated registry vocabulary
# when present; repositories without a manifest retain the unqualified fallback.
if [ -e label-registry.json ] || [ -L label-registry.json ]; then
    registry="$asset_dir/../../label-registry-support/assets/label-registry.sh"
    tier_records="$("$registry" render label-registry.json)" || incomplete "Tier vocabulary unavailable"
    awk -F '|' '$1 == "value" && $4 == "tier" && $10 == "false" && $11 == "false" &&
        $2 != "tier:pinned" { print $2 }' <<<"$tier_records" >"$tmp/tiers" ||
        incomplete "Tier vocabulary unavailable"
    jq -e --rawfile tiers "$tmp/tiers" '
      any(.labels[]; .name as $name | ($tiers | split("\n") | index($name)) != null)
    ' <<<"$stored" >/dev/null || incomplete "derived Tier unavailable"
else
    jq -e 'any(.labels[]; .name | test("^tier:[^:]+$") and . != "tier:pinned")' \
        <<<"$stored" >/dev/null || incomplete "derived Tier unavailable"
fi
if [ "$collect" = 0 ] && [ "${#inapplicable[@]}" -eq 0 ]; then
    jq -e 'all(.labels[]; .name != "needs-triage")' <<<"$stored" >/dev/null || incomplete "needs-triage remains"
fi
if [ "$owner_type" = organization ]; then
    native_type="$("$triage" native-type --repo "$repo" --issue "$issue")" || incomplete "native Type read failed"
    jq -e --arg expected "$issue_type" '.state == "set" and .name == $expected' <<<"$native_type" >/dev/null ||
        incomplete "native Type mismatch"
    fields="$(gh api graphql -H 'GraphQL-Features: issue_fields' \
        -f query='query($o: String!, $r: String!, $n: Int!) {
          repository(owner: $o, name: $r) { issue(number: $n) {
            issueFieldValues(first: 50) { pageInfo { hasNextPage } nodes {
              ... on IssueFieldSingleSelectValue { name field { ... on IssueFieldSingleSelect { name } } }
            } }
          } }
        }' -f o="${repo%%/*}" -f r="${repo#*/}" -F n="$issue")" || incomplete "field read failed"
    jq -e --arg impact "$impact" --arg risk "$risk" --arg complexity "$complexity" --arg priority "$priority_ai" '
      .data.repository.issue.issueFieldValues as $v |
      $v != null and $v.pageInfo.hasNextPage == false and
      (([$v.nodes[] | select((.field.name | type) == "string" and (.name | type) == "string") |
        {key: .field.name, value: (.name | ascii_downcase)}] | from_entries) as $f |
       ($impact == "" or $f.Impact == $impact) and
       ($risk == "" or $f.Risk == $risk) and
       ($complexity == "" or $f.Complexity == $complexity) and $f["Priority (AI)"] == $priority)
    ' <<<"$fields" >/dev/null || incomplete "stored classification/Priority (AI) mismatch"
fi
[ "${#inapplicable[@]}" -eq 0 ] || incomplete "inapplicable axes still need classification"
if [ "$collect" = 1 ]; then
    # Keep the new issue unavailable until the independent checks above pass.
    # If both writers saw an empty area, only the later one migrates its line.
    discover
    jq -e --argjson n "$issue" 'any(.[]; .number == $n)' "$tmp/direct.json" >/dev/null &&
        [[ " $matches " == *" $issue "* ]] || die "collector $repo#$issue not visible after creation"
    winner="${matches%% *}"
    if [ "$winner" = "$issue" ]; then
        read_collector pending
        [ "$(count_key)" = 1 ] || die "collector $repo#$issue lost its initial finding"
        "$triage" label --repo "$repo" --issue "$issue" --reconcile --execute >&2 ||
            incomplete "could not reconcile verified collector"
        read_collector
        [ "$(count_key)" = 1 ] || die "collector $repo#$issue lost its initial finding"
    else
        collector="$winner"
        append_finding wait
        [ "$(count_key)" = 1 ] || die "could not verify finding on $repo#$winner"
        collector="$issue"
        read_collector pending
        jq -e --rawfile original "$tmp/body.md" --arg title "$title" '
            .title == $title and (.body | gsub("\r"; "") | rtrimstr("\n")) == ($original | rtrimstr("\n"))
        ' "$tmp/view.json" >/dev/null || die "duplicate $repo#$issue changed; refusing to close it"
        gh issue close "$issue" --repo "$repo" --reason duplicate --comment "Duplicate of $repo#$winner" >&2 </dev/null ||
            die "could not close duplicate $repo#$issue"
        gh issue view "$issue" --repo "$repo" --json state | jq -e '.state == "CLOSED"' >/dev/null ||
            die "could not verify closure of duplicate $repo#$issue"
        # A third creator may have overwritten the transfer while we closed.
        collector="$winner"
        read_collector
        if [ "$(count_key)" = 0 ]; then append_finding; fi
        [ "$(count_key)" = 1 ] || die "could not verify finding on $repo#$winner after duplicate closure"
        report_polish
        issue="$winner"
    fi
    printf 'file-review-finding: verified P3 finding on %s#%s\n' "$repo" "$issue" >&2
else
    printf 'file-review-finding: verified %s#%s with Priority (AI) %s\n' "$repo" "$issue" "$priority_ai" >&2
fi
