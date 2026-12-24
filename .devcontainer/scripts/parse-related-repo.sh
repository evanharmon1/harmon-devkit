#!/usr/bin/env bash
# Shared related-repository grammar. Sets target_spec, branch, and basename.
# An @ in the URL authority is a username separator, not a branch selector.
parse_related_repo() {
    local spec="$1" prefix path_part basename_raw
    target_spec="$spec"
    branch=""
    if [[ "$spec" == *@* ]]; then
        prefix="${spec%@*}"
        path_part="${prefix#*://}"
        if [[ -n "${spec##*@}" ]] && { [[ "$path_part" == */* ]] || [[ "$prefix" != *://* && "$prefix" == *:* ]]; }; then
            target_spec="$prefix"
            branch="${spec##*@}"
        fi
    fi
    basename_raw="${target_spec##*/}"
    basename_raw="${basename_raw##*:}"
    basename="${basename_raw%.git}"
    [[ -n "$basename" && "$basename" != . && "$basename" != .. ]]
}
