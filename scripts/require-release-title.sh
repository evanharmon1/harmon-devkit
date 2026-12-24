#!/usr/bin/env bash
# require-release-title.sh — fail a PR that would land release-worthy content
# under a commit subject that silently skips a release.
#
# Why: PRs are squash-merged and release-please reads ONLY the squash commit
# subject — which GitHub sets from the PR title for a multi-commit PR. A
# non-releasing title (chore/docs/ci/…) on a content change therefore merges
# with NO tag cut, so downstream consumers pinning a released tag never receive
# the change. This guard makes that loud at PR time instead of silent at merge
# time. See docs/conventions.md ("Releases").
#
# A batch PR (a same-repository `batch/**` head into the default branch) is meant
# to be REBASE-merged: each commit lands under its own subject, so each is judged
# alone against the paths it changes. Its title is judged as well, because nothing
# stops a batch being squashed by mistake. Every other PR is judged by its title.
# One rule, is_releasing_commit, judges every subject that lands through a batch
# as its own commit: the batch's commits, and the title of a lane PR into
# `batch/**`. is_releasing_title judges the title of a PR into the default branch.
#
# Usage:
#   PR_TITLE="<title>" [PR_BODY="…"] \
#   [CHANGED_FILES=$'a\nb'  |  BASE_SHA=<commit-ish> [HEAD_SHA=<commit-ish>]] \
#     require-release-title.sh PREFIX [PREFIX …]
#
# Which way a PR lands is read from PR_HEAD_REF, PR_HEAD_REPO, PR_BASE_REF,
# PR_BASE_REPO and DEFAULT_BRANCH. CI passes all of them. With none of the four
# PR_* values set (the local pre-flight) only the title is judged; with only some
# of the five set the answer would be a guess, so that is an error. The commits of
# a batch PR are always read from git (BASE_SHA and HEAD_SHA); CHANGED_FILES
# cannot say which commit changed which file, so it is not used for them.
#
# PREFIXes are release-worthy path prefixes: a literal directory that matches
# itself and everything beneath it (so `ai/skills` matches `ai/skills/x`, but
# NOT the sibling `ai/skills-extra`). Changed files come from $CHANGED_FILES
# (newline-separated) when set, else from `git diff --name-only BASE...HEAD`.
# BASE_SHA may be any commit-ish; CI passes the base BRANCH (`origin/main`)
# rather than a pinned sha, because the webhook's base sha goes stale when the
# base branch moves and the three-dot merge base then falls behind it.
# A title is "releasing" iff its type is feat/fix, or it marks a breaking
# change (`!` before the colon, or a BREAKING CHANGE note in the body).
#
# Exit: 0 = ok (releasing title, or no release-worthy path touched, or no
#       prefixes configured), 1 = violation, 2 = usage error, or a batch PR
#       whose commits could not be read or attributed (never a pass).
set -euo pipefail

# No prefixes configured -> the guard is inert (a repo that has not opted in).
if [ "$#" -eq 0 ]; then
    echo "require-release-title: no release-worthy path prefixes configured — nothing to guard"
    exit 0
fi

indeterminate() {
    printf 'require-release-title: %s; refusing to pass an indeterminate result\n' "$1" >&2
    exit 2
}

# is_releasing_title TITLE BODY — 0 when the title would cut a release.
is_releasing_title() {
    _rt_title="$1"
    _rt_body="${2:-}"
    # The conventional "type(scope)!" prefix is everything before the FIRST colon;
    # a title with no colon has no type line (only the body can declare breaking).
    case "$_rt_title" in
    *:*) _rt_head="${_rt_title%%:*}" ;;
    *) _rt_head="" ;;
    esac
    # Breaking change: a `!` immediately before that first colon (feat!:, fix(api)!:).
    # Matching a bare "!:" anywhere would let `chore: … !: …` bypass the guard.
    case "$_rt_head" in
    *"!") return 0 ;;
    esac
    # Breaking change footer in the body.
    case "$_rt_body" in
    *"BREAKING CHANGE"* | *"BREAKING-CHANGE"*) return 0 ;;
    esac
    # Leading conventional type (feat/fix), before an optional (scope).
    _rt_type="${_rt_head%%(*}"
    case "$_rt_type" in
    feat | fix) return 0 ;;
    *) return 1 ;;
    esac
}

# release_worthy_paths PREFIX... — read changed files on stdin, NUL-separated,
# and print a "  - path" line for each one a prefix covers.
release_worthy_paths() {
    # Bytes, not characters: in a UTF-8 locale `read` takes the NUL after an
    # incomplete sequence as part of it, and joins two file names into one.
    local LC_ALL=C
    while IFS= read -r -d '' _rw_file; do
        [ -n "$_rw_file" ] || continue
        for _rw_prefix in "$@"; do
            _rw_prefix="${_rw_prefix%/}" # tolerate a prefix written as "dir/"
            case "$_rw_file" in
            "$_rw_prefix" | "$_rw_prefix"/*)
                printf '  - %s\n' "${_rw_file//$'\n'/?}"
                break
                ;;
            esac
        done
    done
}

# is_batch_pr — 0 when this PR is a batch, 1 when it is any other PR.
is_batch_pr() {
    [ -n "${PR_HEAD_REF:-}${PR_HEAD_REPO:-}${PR_BASE_REF:-}${PR_BASE_REPO:-}" ] || return 1
    for _bp_name in PR_HEAD_REF PR_HEAD_REPO PR_BASE_REF PR_BASE_REPO DEFAULT_BRANCH; do
        [ -n "${!_bp_name:-}" ] ||
            indeterminate "${_bp_name} is empty, so how this PR lands is unknown"
    done
    case "$PR_HEAD_REF" in
    batch/?*) ;;
    *) return 1 ;;
    esac
    [ "$PR_HEAD_REPO" = "$PR_BASE_REPO" ] && [ "$PR_BASE_REF" = "$DEFAULT_BRANCH" ]
}

# is_releasing_commit MESSAGE — 0 when a batch commit is releasing. A strict rule:
# the subject must be a complete header (`type(scope)!: text`) before anything in
# the message counts. Then feat and fix release, and any type does with a `!` or
# with a later line that starts a BREAKING CHANGE footer.
is_releasing_commit() {
    local LC_ALL=C
    _rc_header='^([a-z]+)(\([^()]+\))?(!)?: .*[^[:space:]]'
    [[ "${1%%$'\n'*}" =~ $_rc_header ]] || return 1
    [ -z "${BASH_REMATCH[3]:-}" ] || return 0
    case "${BASH_REMATCH[1]}" in
    feat | fix) return 0 ;;
    esac
    case "$1" in
    *$'\n''BREAKING CHANGE: '* | *$'\n''BREAKING-CHANGE: '*) return 0 ;;
    *) return 1 ;;
    esac
}

# check_landing_commits PREFIX... — judge every commit a rebase merge will land.
check_landing_commits() {
    [ -n "${BASE_SHA:-}" ] || indeterminate "BASE_SHA is empty for a batch PR"
    _lc_head="${HEAD_SHA:-HEAD}"
    [ "$(git rev-parse --is-shallow-repository)" = false ] ||
        indeterminate "the clone is shallow or unreadable, so the commit list may be cut short"
    git merge-base "$BASE_SHA" "$_lc_head" >/dev/null ||
        indeterminate "could not resolve a merge base for ${BASE_SHA} and ${_lc_head}"

    work_dir="$(mktemp -d "${TMPDIR:-/tmp}/require-release-title.XXXXXX")"
    trap 'rm -rf "$work_dir"' EXIT
    git rev-list --reverse --parents "${BASE_SHA}..${_lc_head}" >"$work_dir/commits" ||
        indeterminate "could not list the commits in ${BASE_SHA}..${_lc_head}"
    _lc_count="$(grep -c '' "$work_dir/commits" || true)"
    [ "$_lc_count" -gt 0 ] || indeterminate "the batch PR lists no commits"
    # The same limit closing-keywords.yml enforces.
    [ "$_lc_count" -le 250 ] ||
        indeterminate "the batch PR has ${_lc_count} commits, exceeding the 250-commit API limit"

    _lc_violations=""
    while read -r _lc_commit _lc_parent1 _lc_parent2 _lc_more; do
        if [ -n "$_lc_parent2" ]; then
            # A rebase merge drops merge commits. That loses nothing only when
            # the merge is exactly what git produces from its two parents, as a
            # clean catch-up is; the commits it brought in are judged on their
            # own. Anything else holds content that no commit subject describes.
            _lc_auto=""
            if [ -z "$_lc_more" ]; then
                _lc_auto="$(git merge-tree --write-tree --no-messages \
                    "$_lc_parent1" "$_lc_parent2" 2>/dev/null)" || _lc_auto=""
            fi
            _lc_tree="$(git rev-parse --verify "${_lc_commit}^{tree}")" ||
                indeterminate "could not read merge commit ${_lc_commit}"
            [ "$_lc_auto" = "$_lc_tree" ] ||
                indeterminate "merge commit ${_lc_commit} is not a clean merge of its parents, so its content cannot be attributed to a commit subject"
            continue
        fi
        _lc_message="$(git log -1 --no-show-signature --format=%B "$_lc_commit")" ||
            indeterminate "could not read the message of ${_lc_commit}"
        _lc_subject="${_lc_message%%$'\n'*}"
        # --root so a parentless commit lists its files instead of nothing. A
        # rename lists both names, so moving content out of a prefix counts.
        git diff-tree -r -z --root --no-commit-id --no-renames --name-only \
            --ignore-submodules=none "$_lc_commit" >"$work_dir/files" ||
            indeterminate "could not list the files ${_lc_commit} changes"
        if is_releasing_commit "$_lc_message"; then
            continue
        fi
        _lc_matched="$(release_worthy_paths "$@" <"$work_dir/files")"
        [ -z "$_lc_matched" ] ||
            _lc_violations="${_lc_violations}"$'\n'"    ${_lc_commit} ${_lc_subject}"$'\n'"${_lc_matched}"$'\n'
    done <"$work_dir/commits"

    if [ -z "$_lc_violations" ]; then
        echo "require-release-title: batch PR — all ${_lc_count} commit(s) judged, ok"
        return 0
    fi
    cat >&2 <<EOF
require-release-title: this batch PR lands by rebase merge, so each commit keeps
its own subject. These commits change release-worthy content under a subject that
is not a releasing conventional commit:
${_lc_violations}
release-please only cuts a release for feat / fix / breaking changes, so these
changes could merge WITHOUT one and downstream consumers pinning a released tag
would never receive them.

Fix: rebuild the batch on a fresh branch with a releasing subject on each commit
listed (fix: …, feat: … or feat!: …). A pushed batch branch is never rewritten,
and retitling this PR does not change its commits; the batch PR needs a releasing
title as well.
EOF
    return 1
}

batch_pr=""
if is_batch_pr; then
    batch_pr=yes
    check_landing_commits "$@"
fi

title="${PR_TITLE:-}"
[ -n "$title" ] || {
    echo "require-release-title: PR_TITLE is empty (set it to the PR title)" >&2
    exit 2
}

# A lane is judged now as its commit will be later: same rule, same paths read.
judge=is_releasing_title diff_options=""
case "${PR_BASE_REF:-}" in
batch/?*) judge=is_releasing_commit diff_options="-z --no-renames --ignore-submodules=none" ;;
esac
if "$judge" "$title" "${PR_BODY:-}"; then
    echo "require-release-title: title is a releasing type — ok: ${title}"
    exit 0
fi

# Non-releasing title: only a problem if the PR touches release-worthy content.
if [ -n "${CHANGED_FILES+x}" ]; then
    files="$CHANGED_FILES"
else
    [ -n "${BASE_SHA:-}" ] || {
        echo "require-release-title: set CHANGED_FILES, or BASE_SHA for a git diff" >&2
        exit 2
    }
    # shellcheck disable=SC2086 # options, split on purpose
    files="$(git diff --name-only $diff_options "${BASE_SHA}...${HEAD_SHA:-HEAD}" | tr '\0' '\n')"
fi

matched="$(printf '%s\n' "$files" | tr '\n' '\0' | release_worthy_paths "$@")"

if [ -z "$matched" ]; then
    echo "require-release-title: no release-worthy paths changed — ok: ${title}"
    exit 0
fi

paths_joined="$*"
cat >&2 <<EOF
require-release-title: this PR changes release-worthy content, but its title

    ${title}

is not a releasing type. Squash-merge uses the PR title as the commit subject,
and release-please only cuts a release for feat / fix / breaking changes — so as
titled, this would merge WITHOUT a release and downstream consumers pinning a
released tag would never receive it.

Release-worthy paths changed:
${matched}
Fix: retitle the PR with a releasing type —
    fix: …    (patch)      feat: …    (minor)      feat!: …    (major, breaking)
or, if this genuinely should not release, keep the change out of these prefixes:
    ${paths_joined}
EOF
[ -z "$batch_pr" ] || cat >&2 <<EOF

This is a batch PR and its commits are fine. The title still has to be a
releasing type, because it becomes the commit subject if the batch is squashed
by mistake.
EOF
exit 1
