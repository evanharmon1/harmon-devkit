#!/usr/bin/env bash
# tick-p3-line.sh — read, tick and prune the lines of P3 collectors
# (track-work SKILL.md, "A P3 finding goes to its area's collector"). Appending
# a line stays file-review-finding.sh's job; this helper owns the other edits.
#
# A P3 line is `- [ ] [CI] `<file>` — <finding> (from <source>)`, as the
# filing helper writes it. Preserve any rendered top-level task marker.
#
#   list  --repo OWNER/REPO --repo-root DIR
#         Read-only. Prints a JSON array of {"collector":N,"line":"- [ ] ..."}
#         for every open P3 line in Acceptance criteria of every open `(P3):`
#         umbrella collector whose Provenance names its area label in
#         `Collector scope: <area label>`, and reports any other open item on
#         stderr. This is the shape a lane brief's `p3_lines` fact takes.
#   tick  --repo OWNER/REPO --repo-root DIR --collector N (--line TEXT | --line-file PATH) --pr N [--dry-run]
#         Ticks one open line that the pull request fixed: `- [ ] X` becomes
#         `- [x] X — fixed in #N`. The filing helper strips that suffix and
#         reads the line as collected, so a re-filing is not appended. P3 lines are
#         [CI] agent work, so a lane ticks its own. --pr must be an open or
#         merged, same-repository pull request of OWNER/REPO whose head branch
#         is the --repo-root checkout's branch and whose changed files include
#         the line's cited file. --line-file reads the line from a one-line
#         file, so a lane never pastes finding text into a shell command.
#   prune --repo OWNER/REPO --repo-root DIR --collector N --line TEXT... [--execute]
#         Removes the named open lines. A prune is a groom decision approved by
#         the maintainer, so it writes only with --execute and GROOM_EXECUTE=1
#         (groom-apply.sh's p3-prune op); otherwise it prints what it would do.
#         A prune that would leave Acceptance criteria with no task item is
#         refused: close the collector with groom's close op instead.
#
# Every edit changes only the named lines (one line per tick, removed lines per
# prune), proves every other line unchanged, refuses a collector whose
# Acceptance criteria holds anything but top-level task lines and blank lines
# (a hand edit), and refuses a result the shared structure pass rejects. Like
# file-review-finding.sh's append, it re-reads the collector immediately before
# `gh issue edit` and byte-compares it with the read it built the edit from,
# rebuilding up to three times, then reads the edit back. An issue-body edit
# is last-write-wins, so this narrows the race but cannot prevent it; an
# unconfirmed edit exits non-zero, so re-read the collector before retrying. A
# line already ticked, or already absent for a prune, is not edited again.
#
# Exit: 0 done (or nothing to do, or a dry run), 1 refused or failed, 2 usage.
set -euo pipefail

asset_dir="$(cd "$(dirname "$0")" && pwd -P)"
. "$asset_dir/github-remote.sh"

die() {
    echo "tick-p3-line: $*" >&2
    exit 1
}
usage() {
    echo "Usage: $0 list|tick|prune --repo OWNER/REPO --repo-root DIR [--collector N] [--line TEXT | --line-file PATH]... [--pr N] [--dry-run|--execute]" >&2
    exit 2
}

cmd="${1:-}"
case "$cmd" in list | tick | prune) shift ;; *) usage ;; esac
repo="" root="" collector="" pr="" dry_run=0 execute=0 lines=()
while [ "$#" -gt 0 ]; do
    case "$1" in
    --dry-run) dry_run=1 && shift && continue ;;
    --execute) execute=1 && shift && continue ;;
    esac
    [ "$#" -ge 2 ] || usage
    case "$1" in
    --repo) repo="$2" ;;
    --repo-root) root="$2" ;;
    --collector) collector="$2" ;;
    --line) lines+=("$2") ;;
    --line-file)
        [ -f "$2" ] && [ "$(awk 'END { print NR }' "$2")" = 1 ] || die "--line-file must hold exactly one line"
        lines+=("$(cat "$2")")
        ;;
    --pr) pr="$2" ;;
    *) usage ;;
    esac
    shift 2
done
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage
root="$(git -C "${root:-/nonexistent}" rev-parse --show-toplevel 2>/dev/null)" ||
    die "--repo-root must be inside a Git checkout"
case "$cmd" in
list) [ -z "$collector$pr" ] && [ "${#lines[@]}" = 0 ] || usage ;;
tick) [[ "$collector" =~ ^[1-9][0-9]*$ && "$pr" =~ ^[1-9][0-9]*$ ]] && [ "${#lines[@]}" = 1 ] || usage ;;
prune) [[ "$collector" =~ ^[1-9][0-9]*$ ]] && [ -z "$pr" ] && [ "${#lines[@]}" -ge 1 ] || usage ;;
esac
[ "$cmd" = tick ] || [ "$dry_run" = 0 ] || usage
[ "$cmd" = prune ] || [ "$execute" = 0 ] || usage
# The one P3 line shape, shared by list, tick and prune.
is_p3_line() {
    local zero_marker='^0+[.)]'
    local p3_re='^([-*+]|[0-9]{1,9}[.)]) \[ \] \[CI\] `([^`]+)` — [^[:space:]]'
    [[ ! "$1" =~ $zero_marker && "$1" =~ $p3_re ]]
}
for line in "${lines[@]+"${lines[@]}"}"; do
    case "$line" in *$'\r'* | *$'\n'*) die "--line must be one line" ;; esac
    is_p3_line "$line" || die "--line must be an open P3 line: - [ ] [CI] \`<file>\` — <finding>"
done
# Collectors are github.com issues, matched to a github.com remote.
[ "${GH_HOST:-github.com}" = github.com ] || die "P3 collectors are on github.com only; GH_HOST is $GH_HOST"
export GH_HOST=github.com
want="$(printf 'github.com/%s' "$repo" | tr '[:upper:]' '[:lower:]')"
bound=0
for name in $(git -C "$root" remote); do
    [ "$(normalize_github_remote "$(git -C "$root" remote get-url "$name" 2>/dev/null)" || true)" != "$want" ] || bound=1
done
[ "$bound" = 1 ] || die "--repo-root has no GitHub remote matching --repo $repo"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/tick-p3-line.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# The body without CRs, ending in exactly one newline as GitHub stores an edit
# from a file, so a re-read compares equal and repeated edits never grow it.
body_of() {
    jq -j '.body // ""' "$1" | tr -d '\r' | awk '{ print }'
}
# Prints "<acceptance start> <section end> <scope label>" from the structure
# pass, so fenced text is never a heading, a scope line or a criterion.
analyze() {
    bash "$asset_dir/parse-issue-markdown.sh" --structure "$1" >"$1.structure" 2>/dev/null || return 1
    awk '
      match($0, /^ ? ? ?##[[:space:]]+/) {
        section = tolower(substr($0, RSTART + RLENGTH))
        sub(/[[:space:]]+#*[[:space:]]*$/, "", section)
        if (section == "acceptance criteria") { if (!start) start = NR }
        else if (start && !end) end = NR
        next
      }
      section == "provenance" && !scope && tolower($0) ~ /^collector scope: area:/ {
          scope = tolower(substr($0, length("Collector scope: ") + 1))
      }
      END { printf "%d %d %s\n", start, end ? end : NR + 1, scope }
    ' "$1.structure"
}
# Items of one --tasks|--criteria pass inside Acceptance criteria, as "N:text".
items() {
    bash "$asset_dir/parse-issue-markdown.sh" "$1" "$2" |
        awk -F: -v start="$3" -v end="$4" '$1 > start && $1 < end'
}
# Accepts a P3 collector read from $1 (state/title/labels JSON) and $2 (body);
# prints "<start> <end>" or fails.
collector_bounds() {
    local start end scope
    analyze "$2" >"$tmp/bounds" || return 1
    read -r start end scope <"$tmp/bounds"
    [ "$start" -gt 0 ] && [[ "$scope" == area:* ]] || return 1
    jq -e --arg area "$scope" '.state == "OPEN" and (.title | startswith("(P3): ")) and
        ([.labels[].name | ascii_downcase] | index("umbrella") != null and index($area) != null and
         index("needs-triage") == null and index("human") == null)' "$1" >/dev/null || return 1
    printf '%s %s\n' "$start" "$end"
}

if [ "$cmd" = list ]; then
    gh issue list --repo "$repo" --state open --label umbrella --limit 1000 \
        --json number,state,title,labels,body >"$tmp/found.json" || die "could not list collectors of $repo"
    jq -e 'type == "array"' "$tmp/found.json" >/dev/null || die "could not read collectors of $repo"
    : >"$tmp/out.jsonl"
    for n in $(jq -r '.[] | select(.title | startswith("(P3): ")) | .number' "$tmp/found.json"); do
        jq --argjson n "$n" '.[] | select(.number == $n)' "$tmp/found.json" >"$tmp/view.json"
        body_of "$tmp/view.json" >"$tmp/body.md"
        bounds="$(collector_bounds "$tmp/view.json" "$tmp/body.md")" || {
            echo "tick-p3-line: skipped $repo#$n: expected a classified, scoped agent collector with Acceptance criteria" >&2
            continue
        }
        # shellcheck disable=SC2086 # two numbers
        items --criteria "$tmp/body.md" $bounds | sed 's/^[0-9]*://' >"$tmp/open-items"
        while IFS= read -r open_line; do
            if is_p3_line "$open_line"; then
                printf '%s\n' "$open_line"
            else
                printf 'tick-p3-line: skipped an open item of %s#%s that is not a P3 line: %s\n' \
                    "$repo" "$n" "$open_line" >&2
            fi
        done <"$tmp/open-items" | jq -R --argjson n "$n" '{collector: $n, line: .}' >>"$tmp/out.jsonl"
    done
    jq -s . "$tmp/out.jsonl"
    exit 0
fi

if [ "$cmd" = tick ]; then
    branch="$(git -C "$root" branch --show-current)"
    gh pr view "$pr" --repo "$repo" --json state,headRefName,isCrossRepository,files >"$tmp/pr.json" ||
        die "could not read $repo#$pr"
    jq -e --arg b "$branch" '(.state == "OPEN" or .state == "MERGED") and .isCrossRepository == false and
        .headRefName == $b and $b != ""' "$tmp/pr.json" >/dev/null ||
        die "$repo#$pr is not an open or merged same-repository pull request from branch '$branch'"
    line="${lines[0]}"
    is_p3_line "$line"
    cited="${BASH_REMATCH[2]}"
    [[ ! "$cited" =~ ^(.+):[0-9]+(-[0-9]+)?$ ]] || cited="${BASH_REMATCH[1]}"
    jq -e --arg f "$cited" '[.files[].path] | index($f) != null' "$tmp/pr.json" >/dev/null ||
        die "$repo#$pr does not change $cited, the file the line cites, or the PR lists 100 files or more"
    done_line="${line/\[ \]/[x]} — fixed in #$pr"
fi

# Reads the collector into $tmp/collector.md and its open and all items into
# $tmp/open and $tmp/tasks.
read_collector() {
    gh issue view "$collector" --repo "$repo" --json state,title,labels,body >"$tmp/view.json" ||
        die "could not read collector $repo#$collector"
    body_of "$tmp/view.json" >"$tmp/collector.md"
    bounds="$(collector_bounds "$tmp/view.json" "$tmp/collector.md")" ||
        die "$repo#$collector is not an open P3 collector with a scope line and Acceptance criteria"
    # shellcheck disable=SC2086 # two numbers
    items --criteria "$tmp/collector.md" $bounds >"$tmp/open"
    # shellcheck disable=SC2086
    items --tasks "$tmp/collector.md" $bounds >"$tmp/tasks"
}
# Line numbers of the open lines named by --line; fails unless each is open once.
# The selector goes through ENVIRON: awk -v would expand backslash escapes in it.
count() { SEL="$2" awk 'substr($0, index($0, ":") + 1) == ENVIRON["SEL"] { n++ } END { print n + 0 }' "$1"; }
targets() {
    local line n
    : >"$tmp/targets"
    for line in "${lines[@]}"; do
        n="$(count "$tmp/open" "$line")"
        [ "$n" = 1 ] || return 1
        SEL="$line" awk 'substr($0, index($0, ":") + 1) == ENVIRON["SEL"] { print substr($0, 1, index($0, ":") - 1) }' \
            "$tmp/open" >>"$tmp/targets"
    done
}
finished() {
    local line
    if [ "$cmd" = tick ]; then
        [ "$(count "$tmp/tasks" "$done_line")" = 1 ] && [ "$(count "$tmp/open" "${lines[0]}")" = 0 ]
        return
    fi
    for line in "${lines[@]}"; do [ "$(count "$tmp/tasks" "$line")" = 0 ] || return 1; done
}

tries=0
while :; do
    read_collector
    if finished; then
        echo "tick-p3-line: nothing to $cmd on $repo#$collector; already done" >&2
        exit 0
    fi
    targets || die "each --line must be open exactly once in $repo#$collector Acceptance criteria"
    # A collector edited only by these helpers holds nothing in Acceptance
    # criteria but top-level task lines and blank lines; anything else (a
    # nested item, a continuation line) is a hand edit, left to the operator.
    awk -v start="${bounds% *}" -v end="${bounds#* }" 'NR > start && NR < end && /[^[:space:]]/ &&
        !/^([-*+]|[0-9]+[.)]) \[[ xX]\] / { bad = 1 } END { exit bad }' "$tmp/collector.md" ||
        die "refusing to $cmd: $repo#$collector Acceptance criteria holds an indented or non-task line; edit it by hand"
    [ "$cmd" = tick ] || [ "$(wc -l <"$tmp/tasks")" -gt "$(wc -l <"$tmp/targets")" ] ||
        die "pruning would leave $repo#$collector with no Acceptance criteria item; close the collector with groom's close op instead"
    LINES="$(tr '\n' ' ' <"$tmp/targets")" DONE="${done_line:-}" CMD="$cmd" awk '
      BEGIN { n = split(ENVIRON["LINES"], t, " "); for (i = 1; i <= n; i++) want[t[i] + 0] = 1 }
      !(NR in want) { print; next }
      ENVIRON["CMD"] == "tick" { print ENVIRON["DONE"] }
    ' "$tmp/collector.md" >"$tmp/next.md"
    # Prove the edit touches only the named lines.
    expected="$(wc -l <"$tmp/collector.md")"
    [ "$cmd" = tick ] || expected=$((expected - $(wc -l <"$tmp/targets")))
    [ "$(wc -l <"$tmp/next.md")" -eq "$expected" ] || die "refusing to write: unexpected line count"
    changed="$(diff "$tmp/collector.md" "$tmp/next.md" | grep -c '^<' || true)"
    [ "$changed" -eq "$(wc -l <"$tmp/targets")" ] || die "refusing to write: other lines changed"
    bash "$asset_dir/parse-issue-markdown.sh" --structure "$tmp/next.md" >/dev/null 2>&1 ||
        die "refusing to $cmd: the result is outside the issue authoring profile (a nested item left without its line?)"
    if [ "$dry_run" = 1 ] || { [ "$cmd" = prune ] && [ "$execute" = 0 ]; }; then
        { diff "$tmp/collector.md" "$tmp/next.md" || true; } | sed -n 's/^[<>] /would '"$cmd"': /p'
        exit 0
    fi
    [ "$cmd" = tick ] || [ "${GROOM_EXECUTE:-0}" = 1 ] ||
        die "prune --execute requires GROOM_EXECUTE=1 (a groom apply run)"
    cp "$tmp/collector.md" "$tmp/first.md"
    read_collector
    if cmp -s "$tmp/first.md" "$tmp/collector.md"; then
        gh issue edit "$collector" --repo "$repo" --body-file "$tmp/next.md" >&2 </dev/null ||
            die "collector $repo#$collector $cmd failed; re-read it before retrying"
        read_collector
        finished || die "collector $repo#$collector $cmd unverified; re-read it before retrying"
        echo "tick-p3-line: $cmd applied to ${#lines[@]} line(s) on $repo#$collector" >&2
        exit 0
    fi
    tries=$((tries + 1))
    [ "$tries" -lt 3 ] || die "collector $repo#$collector changed before each of $tries edits; re-run later"
done
