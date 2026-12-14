#!/usr/bin/env bash
# Read the latest scheduled reconciliation in each named consumer. Never print
# raw job logs, which can contain repository-private diagnostics.
set -euo pipefail
if [ "$#" -eq 0 ]; then
    echo "Usage: task skills:sync-report -- owner/repo [owner/repo ...]" >&2
    exit 2
fi
status=0
printf 'Repository\tWorkflow\tCandidate\tGate\tRun\tOpen sync PR\n'
for repo in "$@"; do
    if ! [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]] || [[ "$repo" = */. || "$repo" = */.. ]]; then
        echo "Expected owner/repo: $repo" >&2
        exit 2
    fi
    if ! row="$(gh run list -R "$repo" --workflow sync-harmon-devkit.yml --event schedule --limit 1 \
        --json databaseId,status,conclusion | jq -er '.[0] | select(.databaseId | type == "number") |
        [.databaseId, (if .status == "completed" then .conclusion else .status end)] | @tsv')"; then
        result=unknown run=-
    else
        IFS=$'\t' read -r id result <<<"$row"
        run="https://github.com/$repo/actions/runs/$id"
    fi
    pin=- gate=-
    if [ "$result" != success ]; then
        status=1
        if [ "$result" = failure ]; then
            if pair="$(gh run view "$id" -R "$repo" --log-failed |
                sed -nE 's/^.*sync-devkit-release: skills-sync-blocked pin=(v[0-9]+\.[0-9]+\.[0-9]+) gate=([a-z:-]+)[[:space:]]*$/\1 \2/p' | tail -1)" && [ -n "$pair" ]; then
                read -r pin gate <<<"$pair"
            fi
        fi
    fi
    # Publication and PR checks are distinct. An older sync can succeed
    # while every PR it opened is failing the consumer build.
    if ! pr="$(gh pr list -R "$repo" --state open --head bot/sync-harmon-devkit \
        --json number,statusCheckRollup,isCrossRepository | jq -er '
        map(select(.isCrossRepository == false)) |
        if length == 0 then "-"
        elif length != 1 then "ambiguous"
        else .[0] | .number as $n |
          [.statusCheckRollup[] | (.conclusion // .state // .status)] as $checks |
          "#\($n) " + (if any($checks[]; IN("FAILURE","ERROR","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE","STALE"))
            then "failing" elif ($checks|length) > 0 and all($checks[]; IN("SUCCESS","NEUTRAL","SKIPPED"))
            then "passing" else "pending" end)
        end')"; then
        pr=unknown
    fi
    case "$pr" in
    - | *" passing") ;;
    *) status=1 ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$repo" "$result" "$pin" "$gate" "$run" "$pr"
done
exit "$status"
