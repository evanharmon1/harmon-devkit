#!/usr/bin/env bash
# Exercise the published-release step with a local gh stand-in.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/release-milestone.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
yq -er '.jobs.close-milestone.steps[0].run' "$root/.github/workflows/close-milestone-on-release.yml" >"$scratch/step"

export REPO=fixture/repo TAG=v2 PATCH_LOG="$scratch/patch.log"
gh() {
    case "$*" in
    "api repos/$REPO/milestones?state=open --paginate --slurp")
        printf '%s\n' "$PAGES"
        return "$LIST_STATUS"
        ;;
    "api --method PATCH repos/$REPO/milestones/27 -f state=closed")
        echo "$*" >>"$PATCH_LOG"
        return "$PATCH_STATUS"
        ;;
    *)
        echo "unexpected gh arguments: $*" >&2
        return 2
        ;;
    esac
}
export -f gh

check() {
    local description=$1 expected_status=$2 expected_writes=$3 actual=0
    : >"$PATCH_LOG"
    PAGES="$4" LIST_STATUS="$5" PATCH_STATUS="$6" bash -eo pipefail "$scratch/step" >"$scratch/out" || actual=$?
    if [ "$actual" -ne "$expected_status" ] || [ "$(wc -l <"$PATCH_LOG")" -ne "$expected_writes" ]; then
        echo "$description: unexpected status $actual or milestone update" >&2
        exit 1
    fi
}

pages='[[{"title":"v1","number":11}],[{"title":"v2","number":27}]]'
check 'complete listing matches later page' 0 1 "$pages" 0 0
check 'complete listing has no match' 0 0 '[[]]' 0 0
check 'failed listing with partial output' 1 0 "$pages" 1 0
check 'unsuccessful close' 1 1 "$pages" 0 1
echo 'milestone close: all four cases passed'
