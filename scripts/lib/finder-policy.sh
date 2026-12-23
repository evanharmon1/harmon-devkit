# shellcheck shell=bash
# finder-policy.sh — how a local finder runner picks the model and reasoning
# effort it runs at (harmon-devkit#942). Sourced by scripts/codex-review.sh and
# scripts/finder-review.sh; scripts/stage-review.sh hands them the projection.
#
# Resolution order, highest first:
#   1. an explicit --model / --reasoning on the runner's command line
#      (it wins, and the header says what it overrode);
#   2. the policy projection given with --policy <file> — the JSON
#      `devflow-policy.mjs resolve --registry … --json` prints, whose
#      `finder_models.<stage>[]` entry for this finder carries the resolved
#      model (per-finder override > registry > role tier via rigor) and effort
#      (per-finder override > registry > [rigor.*].effort);
#   3. the runner's own default, which therefore applies only where nothing
#      above names a value — and the header says why.
#
# The projection is the CALLER's: whoever resolves it owns the merge-base rule
# (scripts/stage-review.sh resolves it from the review's base revision). This
# file only reads it, and refuses one it cannot read as a v2 projection that
# resolves this finder, rather than guessing.
#
# Inputs (globals set by the runner before calling finder_policy_resolve):
#   fp_policy_file      the --policy path, or empty
#   fp_stage            challenge | review
#   fp_slug             the registry finder slug this runner fills
#   fp_explicit_model   the --model value, or empty
#   fp_explicit_effort  the --reasoning value, or empty
#   fp_default_model    the runner's default model; empty = the vendor's own
#   fp_default_effort   the runner's default effort; empty = none
# Outputs:
#   fp_model fp_model_source fp_effort fp_effort_source
#   fp_policy_model fp_policy_tier fp_policy_requested_effort (projection facts)
# A refusal prints why and exits 2: no model call has been made yet.

fp_fail() {
    echo "--policy: $*" >&2
    exit 2
}

# Read this finder's entry out of the projection. Every value is checked here,
# so nothing the projection carries reaches a command line unvalidated.
finder_policy_lookup() {
    local file="$1" stage="$2" slug="$3" entry
    [ -f "$file" ] && [ -r "$file" ] || fp_fail "$file is not a readable file"
    command -v jq >/dev/null 2>&1 || fp_fail "jq is required to read $file"
    jq -e 'type == "object"' "$file" >/dev/null 2>&1 || fp_fail "$file is not a JSON policy projection"
    if jq -e '.policy_schema_version == 3' "$file" >/dev/null; then
        fp_fail "$file is a schema v3 projection; per-finder model and effort are resolved for schema v2 only until the v3 tier resolution lands (harmon-devkit#2263) — pass --model/--reasoning explicitly"
    fi
    jq -e 'has("finder_models") and (.finder_models | type == "object")' "$file" >/dev/null ||
        fp_fail "$file carries no finder_models: it was resolved without --registry, or by a reader that predates per-finder resolution — re-resolve with --registry, or pass --model/--reasoning explicitly"
    entry="$(jq -c --arg stage "$stage" --arg slug "$slug" \
        '[(.finder_models[$stage] // [])[] | select(.finder == $slug)] | if length == 1 then .[0] else empty end' "$file")" ||
        fp_fail "could not read finder_models from $file"
    [ -n "$entry" ] || fp_fail "$file resolves no $stage finder '$slug' (it is not in [stage.$stage].finders or finder_fallbacks for that resolution)"
    jq -e '
      def s_or_null: . == null or (type == "string" and length > 0);
      (.cli_model | s_or_null) and (.model | s_or_null) and (.tier | s_or_null) and
      (.effort | s_or_null) and (.requested_effort | s_or_null) and
      (.model_source | type == "string") and (.effort_source | type == "string")' <<<"$entry" >/dev/null ||
        fp_fail "$file has a malformed finder_models entry for '$slug'"
    fp_policy_cli_model="$(jq -r '.cli_model // ""' <<<"$entry")"
    fp_policy_model="$(jq -r '.model // ""' <<<"$entry")"
    fp_policy_tier="$(jq -r '.tier // ""' <<<"$entry")"
    fp_policy_model_source="$(jq -r '.model_source' <<<"$entry")"
    fp_policy_effort="$(jq -r '.effort // ""' <<<"$entry")"
    fp_policy_requested_effort="$(jq -r '.requested_effort // ""' <<<"$entry")"
    fp_policy_effort_source="$(jq -r '.effort_source' <<<"$entry")"
    if [ -n "$fp_policy_cli_model" ] && ! [[ "$fp_policy_cli_model" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        fp_fail "$file resolves an invalid model name for '$slug': $fp_policy_cli_model"
    fi
    # The runners' own --reasoning vocabulary: the policy file names only
    # low..xhigh, but a registry finder may carry max or ultra where its
    # harness has those levels, and the reader passes that through.
    case "$fp_policy_effort" in
    '' | low | medium | high | xhigh | max | ultra) ;;
    *) fp_fail "$file resolves an invalid effort for '$slug': $fp_policy_effort" ;;
    esac
}

# finder_binding_check REGISTRY SLUG MODE TOOL — the one rule both runners
# apply to the finder they are asked to fill (--finder): REGISTRY must
# register SLUG as a local CLI finder of MODE whose invocation is this runner's
# own `MODE:TOOL` target. A registry alias of a runner (another slug bound to
# the same target) therefore passes and is filled, reported and bound as
# itself; a slug bound to another runner, another stage, or an agent or PR
# finder is refused before any model call. TOOL `agent` is the runner for
# agent finders: it accepts exactly those. Exits 2 on refusal.
finder_binding_check() {
    local registry="$1" slug="$2" mode="$3" tool="$4" entry
    [[ "$slug" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || fp_binding_fail "--finder requires a registry finder slug, got '$slug'"
    [ -f "$registry" ] && [ -r "$registry" ] || fp_binding_fail "$registry is not a readable registry to validate finder '$slug' against"
    entry="$(jq -c --arg f "$slug" 'if (.finders | type) == "array" then [.finders[] | select(type == "object" and .slug == $f)] | .[0] // empty else empty end' "$registry" 2>/dev/null)" ||
        fp_binding_fail "could not read $registry"
    [ -n "$entry" ] || fp_binding_fail "'$slug' is not a registered finder in $registry"
    if [ "$tool" = agent ]; then
        jq -e --arg mode "$mode" --arg role "$([ "$mode" = review ] && echo reviewer || echo challenger)" '
          .kind == "agent" and .role == $role and (.stages | index($mode) != null) and
          ([.harness, .family, .prompt_file] | all(type == "string" and length > 0))' <<<"$entry" >/dev/null 2>&1 ||
            fp_binding_fail "finder '$slug' is not a complete $mode agent finder (kind, role, stage, harness, family and prompt file) in $registry"
        return 0
    fi
    jq -e --arg mode "$mode" --arg target "$mode:$tool" '
      ((.kind // "cli") == "cli") and ((.surface // "local-cli") == "local-cli") and
      (.invocation.target == $target) and
      ((.stages | type) != "array" or (.stages | index($mode) != null))' <<<"$entry" >/dev/null ||
        fp_binding_fail "finder '$slug' is not a local $mode finder bound to this runner's '$mode:$tool' target in $registry"
}
fp_binding_fail() {
    echo "--finder: $*" >&2
    exit 2
}

# finder_trusted_path CHECKOUT — print PATH without its relative and empty
# entries and without those inside CHECKOUT, where a reviewed branch can ship a
# program under any name. An entry that does not exist is dropped too.
finder_trusted_path() {
    local root entry real trusted=
    root="$(cd "$1" && pwd -P)"
    while IFS= read -r -d : entry; do
        case "$entry" in /*) ;; *) continue ;; esac
        real="$(cd "$entry" 2>/dev/null && pwd -P)" || continue
        case "$real/" in "$root"/*) continue ;; esac
        trusted="${trusted:+$trusted:}$entry"
    done <<<"$PATH:"
    printf '%s\n' "${trusted:-/usr/bin:/bin}"
}

# finder_agent_revision BASE — print the revision whose registry and prompt
# file govern an agent finder: the merge base of HEAD with BASE, or with the
# default branch. The same rule stage-review.sh reads the policy by, so a
# change never chooses the instructions that review it.
finder_agent_revision() {
    local base="${1:-$(review_default_base)}" rev=
    [ -z "$base" ] || rev="$(GIT_NO_REPLACE_OBJECTS=1 git merge-base "$base" HEAD 2>/dev/null)" || rev=
    [ -n "$rev" ] || fp_binding_fail "an agent finder needs a base revision to read its registry entry and prompt file from; pass --base <ref>"
    printf '%s\n' "$rev"
}

# finder_agent_file REV PATH MAX_BYTES — print one governing file at REV. It
# must be a repository-relative, regular (never a symlink), non-empty file of
# at most MAX_BYTES bytes. A path below a symlinked directory names no tree
# entry, so it is refused like a missing one.
finder_agent_file() {
    local rev="$1" path="$2" max="$3" entry size
    case "/$path/" in
    *//* | */./* | */../* | *[\\:[:cntrl:]]*) fp_binding_fail "not a repository-relative path: '$path'" ;;
    esac
    entry="$(GIT_NO_REPLACE_OBJECTS=1 git --literal-pathspecs ls-tree --full-tree "$rev" -- "$path")" ||
        fp_binding_fail "could not inspect $path at $rev"
    case "$entry" in
    '100644 blob '* | '100755 blob '*) ;;
    '') fp_binding_fail "$path does not exist at the governing revision $rev" ;;
    *) fp_binding_fail "$path at $rev is not a regular file" ;;
    esac
    size="$(GIT_NO_REPLACE_OBJECTS=1 git cat-file -s "$rev:$path")" || fp_binding_fail "could not read $path at $rev"
    [ "$size" -gt 0 ] && [ "$size" -le "$max" ] ||
        fp_binding_fail "$path at $rev is $size bytes; it must have between 1 and $max"
    GIT_NO_REPLACE_OBJECTS=1 git cat-file blob "$rev:$path" || fp_binding_fail "could not read $path at $rev"
}

finder_policy_resolve() {
    fp_policy_cli_model='' fp_policy_model='' fp_policy_tier='' fp_policy_model_source=''
    fp_policy_effort='' fp_policy_requested_effort='' fp_policy_effort_source=''
    [ -z "$fp_policy_file" ] || finder_policy_lookup "$fp_policy_file" "$fp_stage" "$fp_slug"
    local default_model_name="${fp_default_model:-the vendor default}"

    if [ -n "$fp_explicit_model" ]; then
        fp_model="$fp_explicit_model"
        fp_model_source="explicit --model"
        if [ -n "$fp_policy_cli_model" ] && [ "$fp_policy_cli_model" != "$fp_explicit_model" ]; then
            fp_model_source="$fp_model_source; overrides policy-resolved $fp_policy_cli_model ($fp_policy_model_source)"
        fi
    elif [ -n "$fp_policy_cli_model" ]; then
        fp_model="$fp_policy_cli_model"
        fp_model_source="policy: $fp_policy_model_source → $fp_policy_model ($fp_policy_tier)"
    elif [ -n "$fp_policy_file" ]; then
        fp_model="$fp_default_model"
        fp_model_source="default ($default_model_name) — the policy resolves no CLI model for $fp_slug ($fp_policy_model_source)"
    else
        fp_model="$fp_default_model"
        fp_model_source="default ($default_model_name) — no --policy given"
    fi

    if [ -n "$fp_explicit_effort" ]; then
        fp_effort="$fp_explicit_effort"
        fp_effort_source="explicit --reasoning"
        if [ -n "$fp_policy_effort" ] && [ "$fp_policy_effort" != "$fp_explicit_effort" ]; then
            fp_effort_source="$fp_effort_source; overrides policy-resolved $fp_policy_effort ($fp_policy_effort_source)"
        fi
    elif [ -n "$fp_policy_effort" ]; then
        fp_effort="$fp_policy_effort"
        fp_effort_source="policy: $fp_policy_effort_source"
    elif [ -n "$fp_policy_requested_effort" ]; then
        fp_effort="$fp_default_effort"
        fp_effort_source="default — policy effort $fp_policy_requested_effort ($fp_policy_effort_source) is not an effort level of this finder's harness"
    elif [ -n "$fp_policy_file" ]; then
        fp_effort="$fp_default_effort"
        fp_effort_source="default — the policy names no effort for $fp_slug"
    else
        fp_effort="$fp_default_effort"
        fp_effort_source="default — no --policy given"
    fi
}
