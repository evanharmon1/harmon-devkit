#!/usr/bin/env bash
# github-remote.sh — sourced, never executed: one GitHub remote normalizer
# shared by check-issue-metadata.sh and file-review-finding.sh.
#
# normalize_github_remote URL prints lowercase host/owner/repo for an https,
# http, ssh or scp-like remote and returns 1 for anything else (file://,
# git://, ftp://, IP-literal hosts, a bare path).

normalize_github_remote() {
    local _remote="$1" _host _path _rest _scheme_url=0
    case "$_remote" in
    https://*/* | http://*/* | ssh://*/*)
        _rest="${_remote#*://}"
        _host="${_rest%%/*}"
        _path="${_rest#*/}"
        _scheme_url=1
        ;;
    *://*) return 1 ;;
    *:*)
        _host="${_remote%%:*}"
        _path="${_remote#*:}"
        ;;
    *) return 1 ;;
    esac
    _host="${_host##*@}"
    # IP-literal hosts are unsupported and fail closed.
    case "$_host" in
    *'['* | *']'*) return 1 ;;
    esac
    if [ "$_scheme_url" -eq 1 ]; then
        case "${_host##*:}" in
        '' | *[!0-9]*) ;;
        *) _host="${_host%:*}" ;;
        esac
    fi
    _host="$(printf '%s' "$_host" | tr '[:upper:]' '[:lower:]')"
    _path="$(printf '%s' "$_path" | tr '[:upper:]' '[:lower:]')"
    [ "$_host" != ssh.github.com ] || _host=github.com
    while [ "${_path%/}" != "$_path" ]; do
        _path="${_path%/}"
    done
    _path="${_path%.git}"
    [ -n "$_host" ] && [ -n "$_path" ] || return 1
    printf '%s/%s\n' "$_host" "$_path"
}
