#!/usr/bin/env bash
set -euo pipefail

# Freshen already-cloned related repos in the target directory on devcontainer START
# (post-start-common.sh), so siblings track their remotes without a manual
# fetch. Reads the same config as bootstrap-related-repos.sh:
# .devcontainer/related-repos.txt.
#
# STRICTLY NON-DESTRUCTIVE: runs `git fetch` only (updates remote-tracking refs
# and prunes deleted ones). It NEVER pulls, merges, checks out, or resets — so
# uncommitted changes, local commits, and the checked-out branch are left
# exactly as they are. Repos not yet cloned are skipped (bootstrap-related-repos.sh
# clones missing ones at create, start, and scope grant). Failures log a warning
# and continue; this never blocks start.

# Prevent VS Code's JS debug bootloader from breaking child Node processes.
unset NODE_OPTIONS
# GIT_CONFIG redirects only git config. Inspect the same mappings as fetch.
unset GIT_CONFIG

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.devcontainer/scripts/parse-related-repo.sh
source "$SCRIPT_DIR/parse-related-repo.sh"
CONFIG_FILE="${SCRIPT_DIR}/../related-repos.txt"
# setup:remote passes the checkout's parent; existing devcontainer callers keep
# /workspaces as their default.
WORKSPACES_DIR="${1:-/workspaces}"

[ -f "$CONFIG_FILE" ] || exit 0
[ -d "$WORKSPACES_DIR" ] || exit 0

# A repository path inherited from a caller can take precedence over git -C.
# Keep transport and authentication settings, but never guess which checkout
# to change when Git storage or worktree paths are supplied externally.
for name in GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_SHALLOW_FILE GIT_GRAFT_FILE; do
    if [ "${!name+x}" = x ]; then
        echo "==> WARNING: inherited repository location ($name); skipping related-repo fetch." >&2
        exit 0
    fi
done

fetched=0
skipped=0
failed=0
unrelated=0

# Identity is only the final owner/repository pair, independent of transport,
# host, port and leading path. Fold only that pair, not the whole URL.
repo_identity() {
    local path="${1%/}" owner repo
    case "$path" in
    *://*)
        path="${path#*://}"
        path="${path#*/}"
        ;;
    # scp syntax with a bracketed host ([user@][host]:path, e.g. an IPv6
    # literal): the host ends at "]:", not at its first colon.
    '['*']:'* | *'@['*']:'*) path="${path#*]:}" ;;
    *:*) path="${path#*:}" ;;
    esac
    [ "$path" != "${path%/*}" ] || return 1
    owner="${path%/*}"
    owner="${owner##*/}"
    repo="${path##*/}"
    printf '%s/%s\n' "$owner" "$repo" | tr '[:upper:]' '[:lower:]' | sed 's/\.git$//'
}

# Helper arguments are opaque and can resolve relative to the checkout.
# Only accept local absolute paths and transports with a known URL shape.
supported_origin() {
    local scp='^([[:alnum:]_.-]+@)?([[:alnum:]_.-]+|\[[[:xdigit:]:.]+\]):[^:[:space:]][^[:space:]]*$'
    case "$1" in
    /* | file:///* | file://localhost/*) return 0 ;;
    *://*) [[ "$1" =~ ^(https?|git|ssh)://[^/[:space:]]+/[^[:space:]]+$ ]] ;;
    *) [[ "$1" =~ $scp ]] ;;
    esac
}

empty_legacy_directory() {
    local first
    [ -d "$1" ] && first="$(find "$1" -mindepth 1 -print -quit)" && [ -z "$first" ]
}

while IFS= read -r raw_line || [ -n "$raw_line" ]; do
    # Strip inline comments, then trim leading/trailing whitespace.
    line="${raw_line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -z "$line" ] && continue

    if ! parse_related_repo "$line"; then
        echo "==> WARNING: could not derive directory name for entry '${raw_line}'; skipping." >&2
        failed=$((failed + 1))
        continue
    fi

    dir="${WORKSPACES_DIR}/${basename}"

    # Git can discover an enclosing repository from a plain subdirectory. Only
    # accept this directory's own worktree root (or its own bare repository).
    sibling_root=""
    if [ -d "$dir" ]; then
        if ! dir="$(cd "$dir" 2>/dev/null && pwd -P)"; then
            echo "==> WARNING: cannot enter ${basename}; continuing." >&2
            failed=$((failed + 1))
            continue
        fi
        if [ "$(git -C "$dir" rev-parse --is-bare-repository 2>/dev/null || true)" = true ]; then
            sibling_root="$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null || true)"
        else
            sibling_root="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)"
        fi
    fi
    if [ -z "$sibling_root" ] || [ "$sibling_root" != "$dir" ]; then
        # A worktree has a .git entry; a bare repository is recognized by its
        # layout, so a damaged one (bad HEAD or config) is a failure too.
        if [ -e "${dir}/.git" ] || [ -L "${dir}/.git" ] ||
            { [ -d "${dir}/objects" ] && [ -d "${dir}/refs" ] &&
                { [ -e "${dir}/HEAD" ] || [ -L "${dir}/HEAD" ] || [ -e "${dir}/config" ]; }; }; then
            echo "==> WARNING: cannot open repository ${basename}; continuing." >&2
            failed=$((failed + 1))
        else
            skipped=$((skipped + 1))
        fi
        continue
    fi

    # Match literal configuration, not Git's interpretation of an arbitrary
    # operand as either a URL or a locally configured remote name.
    expected_identity="$(repo_identity "$target_spec" || true)"
    expected_url=""
    if [[ "$target_spec" != ./* && "$target_spec" != ../* &&
        "$target_spec" =~ ^[[:alnum:]_.-]+/[[:alnum:]_.-]+$ ]]; then
        : # owner/repo shorthand names origin's configured identity
    elif supported_origin "$target_spec"; then
        expected_url="$target_spec"
    else
        echo "==> WARNING: skipping ${basename}: relative paths, URL aliases and unsupported transports require a manual fetch." >&2
        unrelated=$((unrelated + 1))
        continue
    fi
    # Automatic refresh supports only ordinary, disjoint remote mappings.
    # Refuse custom configurations rather than infer their ref ownership.
    # Legacy remote files do not appear in git remote's inventory.
    for layout in remotes branches; do
        if ! legacy="$(git -C "$dir" rev-parse --path-format=absolute --git-path "$layout")" ||
            [ -L "$legacy" ] || { [ -e "$legacy" ] && ! empty_legacy_directory "$legacy"; }; then
            echo "==> WARNING: skipping ${basename}: legacy remote layout or unknown Git directory." >&2
            unrelated=$((unrelated + 1))
            continue 2
        fi
    done
    remotes="$(git -C "$dir" remote 2>/dev/null || true)"
    has_origin=0
    while IFS= read -r remote; do
        [ -n "$remote" ] || continue
        # Keep the terminator so command substitution cannot hide extra empty
        # values or trailing newlines: exactly one canonical value is required.
        if ! fetch_spec="$(git -C "$dir" config --get-all "remote.${remote}.fetch" 2>/dev/null && printf '\001')" ||
            [ "$fetch_spec" != "+refs/heads/*:refs/remotes/${remote}/*"$'\n\001' ]; then
            echo "==> WARNING: skipping ${basename}: noncanonical fetch mapping for ${remote}; fetch manually." >&2
            unrelated=$((unrelated + 1))
            continue 2
        fi
        case "$remote" in
        origin) has_origin=1 ;;
        origin/*)
            echo "==> WARNING: skipping ${basename}: remotes origin and ${remote} share remote-tracking refs." >&2
            unrelated=$((unrelated + 1))
            continue 2
            ;;
        esac
    done <<<"$remotes"

    # Require one configured origin URL. Compare explicit operands literally;
    # equivalence through URL rewriting is intentionally left to manual fetch.
    origin_urls=""
    if [ "$has_origin" -eq 1 ]; then
        origin_urls="$(git -C "$dir" config --get-all remote.origin.url 2>/dev/null && printf '\001')" || origin_urls=""
    fi
    origin_url="${origin_urls%%$'\n'*}"
    # remote.origin.vcs selects a helper independently of the URL syntax.
    vcs_status=0
    git -C "$dir" config --get-all remote.origin.vcs >/dev/null 2>&1 || vcs_status=$?
    if [ "$vcs_status" -ne 1 ] || ! supported_origin "$origin_url" ||
        [ "$origin_urls" != "${origin_url}"$'\n\001' ] ||
        { [ -n "$expected_url" ] && [ "$origin_url" != "$expected_url" ]; } ||
        { [ -z "$expected_url" ] && { [ -z "$expected_identity" ] ||
            [ "$(repo_identity "$origin_url" || true)" != "$expected_identity" ]; }; }; then
        echo "==> WARNING: skipping ${basename}: no matching origin for the related-repos entry; fetch manually." >&2
        unrelated=$((unrelated + 1))
        continue
    fi

    # Never interpret the manifest as a Git remote. Resolve only origin.
    if ! effective="$(git -C "$dir" remote get-url origin 2>/dev/null && printf '\001')" ||
        [ "$effective" != "$origin_urls" ]; then
        echo "==> WARNING: skipping ${basename}: origin URL rewrite or lookup failure; fetch manually." >&2
        unrelated=$((unrelated + 1))
        continue
    fi

    # Empty refmap prevents configured fetch mappings from adding destinations.
    # Disable tag pruning/following and submodule recursion as well.
    if git -C "$dir" fetch --prune --no-prune-tags --no-tags --recurse-submodules=no \
        --refmap= --quiet -- origin '+refs/heads/*:refs/remotes/origin/*' 2>/dev/null; then
        fetched=$((fetched + 1))
    else
        echo "==> WARNING: fetch failed for ${basename}; continuing." >&2
        failed=$((failed + 1))
    fi
done <"$CONFIG_FILE"

total=$((fetched + skipped + failed + unrelated))
if [ "$total" -gt 0 ]; then
    echo "==> Related-repo fetch: ${fetched} fetched, ${skipped} not-yet-cloned, ${failed} failed, ${unrelated} identity mismatches"
fi

# Always exit 0 — never block container start.
exit 0
