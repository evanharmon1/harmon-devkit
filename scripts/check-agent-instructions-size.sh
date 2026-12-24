#!/usr/bin/env bash
# Advisory portability check for Codex's default cumulative AGENTS.md budget.
set -euo pipefail

file="${1:-AGENTS.md}"
limit="${AGENT_INSTRUCTIONS_WARN_BYTES:-32768}"

case "$limit" in
'' | *[!0-9]*)
    echo "check-agent-instructions-size: invalid byte limit: $limit" >&2
    exit 2
    ;;
esac

[ -f "$file" ] || exit 0
bytes="$(wc -c <"$file" | tr -d '[:space:]')"
# Explicit repository settings must accommodate the policy they claim to load.
# The default 32 KiB portability warning below remains advisory.
shift "$(($# > 0 ? 1 : 0))"
for config in "$@"; do
    [ -f "$config" ] || continue
    budget="$(awk '
        /^[[:space:]]*\[/ { exit }
        /^[[:space:]]*project_doc_max_bytes[[:space:]]*=/ {
            sub(/^[^=]*=[[:space:]]*/, "")
            sub(/[[:space:]]*#.*/, "")
            gsub(/[[:space:]_]/, "")
            print
        }
    ' "$config")"
    case "$budget" in
    '' | *[!0-9]*)
        echo "FAIL: $config needs an explicit numeric project_doc_max_bytes" >&2
        exit 1
        ;;
    esac
    if ! awk -v budget="$budget" -v bytes="$bytes" 'BEGIN { exit !(budget >= bytes) }'; then
        echo "FAIL: $config allows $budget instruction bytes, but $file needs $bytes" >&2
        exit 1
    fi
done
[ "$bytes" -gt "$limit" ] || exit 0

message="$file is ${bytes} bytes; Codex reads 32 KiB by default. Keep Claude quality primary, but consider splitting nested guidance or raising project_doc_max_bytes."
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    printf '::warning file=%s::%s\n' "$file" "$message"
else
    printf 'WARN: %s\n' "$message" >&2
fi

# Advisory by design: an oversized policy must not block CI or a merge.
exit 0
