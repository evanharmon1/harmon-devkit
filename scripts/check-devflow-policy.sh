#!/usr/bin/env bash
# check-devflow-policy.sh — fail when the vendored policy reader does not
# accept .devflow.toml.
#
# A string where a cap belongs, or a pointer to a missing table, is valid TOML,
# so no linter sees it. The reader is the one the Dev Loop skills resolve
# through (dev-flow-support/assets/devflow-policy.mjs, vendored by the skills
# sync). This script only calls it and adds no rules, so it catches what the
# reader refuses and nothing more: an unknown or mistyped optional key passes.
#
# One `resolve` call checks only the rigor profile it resolves, so the reader
# runs once with the defaults and then once per level of its rigor order. The
# per-level calls keep the default breadth: they check each profile, and the
# default strategy need not fit the breadth of every level. The reader still
# checks the breadth pointer the level itself names.
#
# Skips (exit 0, one line saying why): no .devflow.toml, where the built-in
# fallback applies; or no vendored reader, as in a fresh scaffold before the
# first `task sync:skills`. Anything else that keeps the reader from accepting
# the policy fails, its "indeterminate" exit 3 included.
set -euo pipefail
cd "$(dirname "$0")/.."

policy=.devflow.toml
registry=agent-registry.json
manifest=.skills-sync.yaml

fail() {
    echo "devflow-policy: $*" >&2
    exit 1
}

# -L: a dangling symlink is a broken policy, not an absent one.
if [ ! -e "$policy" ] && [ ! -L "$policy" ]; then
    echo "devflow-policy: no $policy — skipping (the reader's built-in fallback applies)"
    exit 0
fi

skills_dest=.claude/skills
if [ -f "$manifest" ]; then
    command -v yq >/dev/null 2>&1 || fail "yq is required to read $manifest"
    skills_dest="$(yq -r '.dest // ".claude/skills"' "$manifest")" || fail "cannot read dest from $manifest"
fi
reader="$skills_dest/dev-flow-support/assets/devflow-policy.mjs"

if [ ! -f "$reader" ]; then
    # The provenance stamp lists what the sync installed. A listed package with
    # no reader is a damaged install, not one that was never made.
    provenance="$skills_dest/.SKILLS_PROVENANCE"
    if [ -f "$provenance" ] && grep -Eq '^# managed:.*[ ,]dev-flow-support(,|[[:space:]]|$)' "$provenance"; then
        fail "$reader is missing although the skills sync installed dev-flow-support — run 'task sync:skills'"
    fi
    echo "devflow-policy: no policy reader at $reader — skipping (run 'task sync:skills' with the 'universal' category)"
    exit 0
fi

command -v node >/dev/null 2>&1 || fail "node is required to run $reader"
command -v jq >/dev/null 2>&1 || fail "jq is required to read the policy reader's output"

# resolve WHAT [OPTION...] — one reader call; its JSON goes to $resolved and its
# stderr straight through. If the reader does not accept the policy, print its
# findings and what it was resolving, and return 1.
resolve() {
    local what="$1" status=0
    shift
    resolved="$(node "$reader" resolve --policy "$policy" --registry "$registry" --taskfile-dir . --json "$@")" || status=$?
    [ "$status" -ne 0 ] || return 0
    printf '%s\n' "$resolved" | jq -r '.cross_validation | (.errors + .indeterminate)[]' >&2 2>/dev/null ||
        printf '%s\n' "$resolved" >&2
    if [ "$status" -eq 3 ]; then
        echo "devflow-policy: $reader could not resolve $policy at $what (indeterminate, exit 3)" >&2
    else
        echo "devflow-policy: $reader does not accept $policy at $what (exit $status)" >&2
    fi
    return 1
}

resolve "the defaults" || exit 1
levels="$(printf '%s\n' "$resolved" | jq -r '.rigor.order[]')" || fail "cannot read the rigor order from the output of $reader"
[ -n "$levels" ] || fail "$reader named no rigor levels, so no profile was checked"
breadth="$(printf '%s\n' "$resolved" | jq -er '.breadth.policy')" || fail "cannot read the default breadth from the output of $reader"

checked=0
failed=0
while IFS= read -r level; do
    resolve "rigor $level" --rigor "$level" --breadth="$breadth" || failed=1
    checked=$((checked + 1))
done <<EOF
$levels
EOF
[ "$failed" -eq 0 ] || exit 1

echo "devflow-policy OK: $reader accepts $policy at all $checked rigor levels"
