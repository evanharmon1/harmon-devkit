#!/usr/bin/env bash
# sync-agent-access.sh — give the coding agents access to the repositories listed
# in .devcontainer/related-repos.txt.
#
# Usage: sync-agent-access.sh [REPO_ROOT]   (default: the repository holding it)
# Run via `task sync:agent-access`.
#
# It adds what is missing, and never removes an entry, to:
#   .claude/settings.json   permissions.additionalDirectories
#   .gemini/settings.json   context.includeDirectories
#   .codex/config.toml      [sandbox_workspace_write] writable_roots
# This is read AND write access to those clones, so review the diff.
#
# Each repository gets three relative paths, one per place a session can start:
# ../<name> is a sibling clone seen from the main checkout, two levels more is
# the same clone seen from .worktrees/<lane>, and two more again is a worktree
# of a project that sits two folders below the folder holding the clone. Codex
# resolves its paths from .codex/, so each of them takes one more ../ there.
#
# No sandbox.filesystem entry is written for Claude Code: additionalDirectories
# already lets its sandboxed shell write there, and allowWrite paths resolve
# from a different folder.
#
# All three results are worked out and all three targets checked before any file
# is written, so a refusal changes nothing. If a write itself fails, the files
# already reported as updated stay updated.
set -euo pipefail
# Byte-wise character ranges, so the name check below means ASCII everywhere.
export LC_ALL=C

prog=sync-agent-access

die() {
    echo "${prog}: $*" >&2
    exit 1
}

script_dir="$(cd "$(dirname "$0")" && pwd -P)"
root="${1:-${script_dir}/..}"
[ -d "$root" ] || die "no such directory: $root"
root="$(cd "$root" && pwd -P)"

list="${root}/.devcontainer/related-repos.txt"
[ -f "$list" ] || exit 0

# The parser comes from this script's own repository, never from REPO_ROOT.
parser="${script_dir}/../.devcontainer/scripts/parse-related-repo.sh"
[ -f "$parser" ] || die "missing parser: $parser"
# shellcheck source=/dev/null
. "$parser"

names=""
while IFS= read -r raw_line || [ -n "$raw_line" ]; do
    line="${raw_line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] || continue
    if ! parse_related_repo "$line"; then
        echo "${prog}: WARNING: could not derive a directory name for '${line}'; skipping." >&2
        continue
    fi
    # Only names GitHub allows, so no path ever needs quoting or escaping.
    case "$basename" in
    *[!A-Za-z0-9._-]*)
        echo "${prog}: WARNING: skipping '${line}': not a repository name (letters, digits, '.', '_', '-')." >&2
        continue
        ;;
    esac
    case $'\n'"$names" in
    *$'\n'"$basename"$'\n'*) continue ;;
    esac
    names="${names}${basename}"$'\n'
done <"$list"

[ -n "$names" ] || exit 0
command -v jq >/dev/null 2>&1 || die "jq is required to edit the agent settings; install it and run again."

json_paths=()
toml_paths=()
while IFS= read -r name; do
    [ -n "$name" ] || continue
    json_paths+=("../${name}" "../../../${name}" "../../../../../${name}")
    toml_paths+=("../../${name}" "../../../../${name}" "../../../../../../${name}")
done <<<"$names"

work="$(mktemp -d "${TMPDIR:-/tmp}/sync-agent-access.XXXXXX")"
pending=""
cleanup() {
    rm -rf "$work"
    [ -z "$pending" ] || rm -f "$pending"
}
trap cleanup EXIT

# ── JSON ────────────────────────────────────────────────────────────
# A new key goes first in its object, so the diff is additions only.
# $p and the other names in this program are jq variables.
# shellcheck disable=SC2016
json_program='
  if length != 1 then error("expected one JSON document") else .[0] end
  | if type != "object" then error("the top level is not an object") else . end
  | (.[$p] // {}) as $o
  | if ($o | type) != "object" then error("\($p) is not an object") else . end
  | ($o[$k] // []) as $have
  | if ($have | type) != "array" then error("\($p).\($k) is not an array") else . end
  | ($ARGS.positional - $have) as $add
  | if ($add | length) == 0 then empty
    else .[$p] = (if ($o | has($k)) then $o | .[$k] = $have + $add else {($k): $add} + $o end)
    end
'

# build_json REL PARENT KEY STAGED — write the new content to STAGED, or leave
# STAGED empty when there is nothing to add.
build_json() {
    local rel="$1" parent="$2" key="$3" staged="$4" source="${root}/$1"
    if [ ! -e "$source" ]; then
        source="${work}/empty.json"
        printf '{}\n' >"$source"
    fi
    jq -s --arg p "$parent" --arg k "$key" "$json_program" \
        --args "${json_paths[@]}" <"$source" >"$staged" ||
        die "cannot edit ${rel} (not the JSON expected). No file was changed."
}

# ── TOML ────────────────────────────────────────────────────────────
# There is no TOML writer to rely on, so only layouts a few anchored patterns
# recognise are edited; anything else is refused. Exit codes: 0 new content on
# stdout, 10 nothing to add, 3 refused. The program is awk, not shell.
# shellcheck disable=SC2016
toml_program='
BEGIN {
    # A table header at column 0 made of bare keys, so that a line inside an
    # array does not count as one.
    key = "[A-Za-z][A-Za-z0-9_-]*"
    keys = key "(\\." key ")*"
    table_header = "^(\\[" keys "\\]|\\[\\[" keys "\\]\\])[ \t]*(#.*)?$"
    # true, false, inf and nan are the only bare words that are TOML values, so such a line is not a header.
    value = "(true|false|inf|nan)"
    value_line = "^(\\[" value "\\]|\\[\\[" value "\\]\\])[ \t]*(#.*)?$"
}
function record(s) {
    while (match(s, /"[^"]*"/)) {
        have[substr(s, RSTART + 1, RLENGTH - 2)] = 1
        s = substr(s, RSTART + RLENGTH)
    }
}
{ line[NR] = $0 }
END {
    one_line = "^[ \t]*writable_roots[ \t]*=[ \t]*\\[[ \t]*(\"[^\"\\\\]*\"([ \t]*,[ \t]*\"[^\"\\\\]*\")*[ \t]*,?)?[ \t]*\\][ \t]*$"
    for (i = 1; i <= NR; i++) {
        s = line[i]
        sub(/\r$/, "", s)
        if (index(s, "\"\"\"") || index(s, "\047\047\047")) exit 3
        if (in_list) {
            if (s ~ /^[ \t]*\][ \t]*$/) { last_line = i; in_list = 0 }
            else if (!bare && s ~ /^[ \t]*"[^"\\]*"[ \t]*,?[ \t]*$/) {
                record(s)
                entry = i
                bare = (s !~ /,[ \t]*$/)
            } else exit 3
            continue
        }
        if (s ~ /^[ \t]*#/) continue
        if (!first_table && s ~ table_header && s !~ value_line) first_table = i
        if (s ~ /^\[sandbox_workspace_write\][ \t]*$/) {
            if (header) exit 3
            header = i
            inside = 1
            continue
        }
        if (s ~ /^[ \t]*\[/) inside = 0
        if (inside && !first_line && s ~ /^[ \t]*writable_roots[ \t]*=/) {
            first_line = i
            if (s ~ /=[ \t]*\[[ \t]*$/) in_list = 1
            else if (s ~ one_line) { record(s); last_line = i }
            else exit 3
            continue
        }
        if (index(s, "sandbox_workspace_write") || index(s, "writable_roots")) exit 3
    }
    if (in_list) exit 3

    wanted = split(ENVIRON["WANT"], want, "\n")
    for (i = 1; i <= wanted; i++)
        if (want[i] != "" && !(want[i] in have)) add[++adding] = "\"" want[i] "\""
    if (!adding) exit 10

    if (first_line && first_line == last_line) {
        match(line[first_line], /\][ \t\r]*$/)
        head = substr(line[first_line], 1, RSTART - 1)
        tail = substr(line[first_line], RSTART)
        sub(/[ \t]*$/, "", head)
        sep = head ~ /\[$/ ? "" : (head ~ /,$/ ? " " : ", ")
        for (i = 1; i <= adding; i++) { head = head sep add[i]; sep = ", " }
        line[first_line] = head tail
        for (i = 1; i <= NR; i++) print line[i]
        exit 0
    }

    pad = "  "
    if (entry) { match(line[entry], /^[ \t]*/); pad = substr(line[entry], 1, RLENGTH) }
    for (i = 1; i <= adding; i++) entries = entries (i > 1 ? "\n" : "") pad add[i] ","

    if (first_line) {
        if (bare) sub(/"[ \t\r]*$/, "\",", line[entry])
        for (i = 1; i <= NR; i++) {
            if (i == last_line) print entries
            print line[i]
        }
        exit 0
    }

    block = "writable_roots = [\n" entries "\n]"
    # A new table goes above the first one and its comments, because a template
    # update adds tables at the end of the file.
    if (!header && first_table) {
        at = first_table
        while (at > 1 && line[at - 1] ~ /^[ \t]*#/) at--
    }
    for (i = 1; i <= NR; i++) {
        if (i == at) print "[sandbox_workspace_write]\n" block "\n"
        print line[i]
        if (i == header) print block
    }
    if (!header && !at) {
        if (NR && line[NR] !~ /^[ \t\r]*$/) print ""
        print "[sandbox_workspace_write]\n" block
    }
}
'

build_toml() {
    local rel="$1" staged="$2" source="${root}/$1" rc=0 entry inline=""
    # Anything but a regular file is left unread; check_target refuses it below.
    [ -f "$source" ] || source=/dev/null
    WANT="$(printf '%s\n' "${toml_paths[@]}")" awk "$toml_program" "$source" >"$staged" || rc=$?
    case "$rc" in
    0) ;;
    10) : >"$staged" ;;
    3)
        for entry in "${toml_paths[@]}"; do
            inline="${inline}${inline:+, }\"${entry}\""
        done
        {
            echo "${prog}: cannot edit ${rel} safely. No file was changed."
            echo "Add these entries under [sandbox_workspace_write] by hand:"
            echo "writable_roots = [${inline}]"
        } >&2
        exit 1
        ;;
    *) die "cannot read ${rel}. No file was changed." ;;
    esac
}

build_json .claude/settings.json permissions additionalDirectories "${work}/claude"
build_json .gemini/settings.json context includeDirectories "${work}/gemini"
build_toml .codex/config.toml "${work}/codex"

# ── Write ───────────────────────────────────────────────────────────
# check_target STAGED REL — a link could lead outside the repository, and a file
# where a folder belongs would stop the writes half way.
check_target() {
    local staged="$1" rel="$2" dir="${2%/*}"
    [ -s "$staged" ] || return 0
    [ ! -L "${root}/${dir}" ] || die "${dir} is a symbolic link. No file was changed."
    [ ! -L "${root}/${rel}" ] || die "${rel} is a symbolic link. No file was changed."
    [ ! -e "${root}/${dir}" ] || [ -d "${root}/${dir}" ] || die "${dir} is not a directory. No file was changed."
    [ ! -e "${root}/${rel}" ] || [ -f "${root}/${rel}" ] || die "${rel} is not a file. No file was changed."
}
check_target "${work}/claude" .claude/settings.json
check_target "${work}/gemini" .gemini/settings.json
check_target "${work}/codex" .codex/config.toml

new_mode="$(printf '%o' $((0666 & ~$(umask))))"
changed=0

# write_file STAGED REL — replace REL through a temporary file beside it.
write_file() {
    local staged="$1" rel="$2" dest="${root}/$2" mode="$new_mode"
    [ -s "$staged" ] || return 0
    [ ! -f "$dest" ] || mode="$(stat -c %a "$dest" 2>/dev/null || stat -f %Lp "$dest")"
    mkdir -p "$(dirname "$dest")" || die "cannot write ${rel}"
    pending="$(mktemp "$(dirname "$dest")/.sync-agent-access.XXXXXX")" || die "cannot write ${rel}"
    cat "$staged" >"$pending" || die "cannot write ${rel}"
    chmod "$mode" "$pending" || die "cannot write ${rel}"
    mv -f "$pending" "$dest" || die "cannot write ${rel}"
    pending=""
    changed=1
    echo "${prog}: updated ${rel}"
}

# Claude's file goes first: its sandbox is the one that refuses this write.
write_file "${work}/claude" .claude/settings.json
write_file "${work}/gemini" .gemini/settings.json
write_file "${work}/codex" .codex/config.toml

if [ "$changed" -eq 0 ]; then
    echo "${prog}: agent access is already up to date."
else
    echo "${prog}: these agents can now read and write the listed clones; review the diff before committing."
fi
