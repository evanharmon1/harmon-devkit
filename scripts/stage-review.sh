#!/usr/bin/env bash
# stage-review.sh — run a confidence stage's finders: what `task challenge`
# and `task review` do (harmon-devkit#942, specs/dev-flow-v3.md § "Finders").
#
# Usage:
#   stage-review.sh <challenge|review> [--finder <slug>]... [--focus <text>]
#                   [--policy <projection.json> | --rigor <level>]
#                   [runner flags ...] [focus text ...]
#
# Which finders: the stage's resolved finder list ([stage.<stage>].finders of
# the governing policy), or the registered finders named with --finder — one
# the policy does not list is added for this run the way the policy reader's
# --add-finder adds one, so the same registry checks refuse it. Each runs in
# turn through the runner its registry invocation names: `<stage>:codex` is
# scripts/codex-review.sh, any other `<stage>:<tool>` is
# scripts/finder-review.sh <stage> <tool>, which refuses a tool it has no
# runner for. An `agent` finder has no local runner yet (the /review stage
# skill dispatches it as the challenger/reviewer role agent), and a `pr`
# finder runs on the PR; both are refused before anything runs.
#
# Which model and effort: each runner gets the policy projection with
# --policy, and takes its finder's model and effort from it (resolution order
# in scripts/lib/finder-policy.sh). The projection is either the caller's
# (--policy, resolved under whatever governance the caller owns) or resolved
# here from the review's BASE revision — the merge base with the default
# branch, or with --base — never the working tree, so a change cannot choose
# the model, effort or finders that review it (AGENTS.md "Rigor and
# Strategy", merge-base rule). The policy file, the registry AND the reader
# are all read at that revision. Where that revision has no policy, no
# registry, or a reader that predates per-finder resolution, the runners get
# no --policy and keep their script defaults, and this script says so.
#
# Focus: --focus <text> and any trailing positional text are passed to every
# runner as its focus text. Every other flag (--base, --uncommitted,
# --commit, --profile, --model, --reasoning, --require-effort, --envelope …)
# passes through unchanged to the runner, which validates it. --model and
# --envelope bind ONE finder, so they are refused when more than one runs.
#
# Exit status: 2 on a usage error or a refusal before any finder ran; else the
# first non-zero runner status (every selected finder still runs), or 0.
# Never 0 with nothing run: a skipped finder that exits 0 reads as the clean
# pass a capped stage exits on.
set -euo pipefail
script_dir="$(cd "$(dirname "$0")" && pwd -P)"

usage() {
    echo "usage: $0 <challenge|review> [--finder <slug>]... [--focus <text>] [--policy <projection.json> | --rigor <level>] [runner flags ...] [focus text ...]" >&2
}
die() {
    echo "stage-review: $*" >&2
    exit 2
}

MODE="${1:-}"
case "$MODE" in
challenge | review) shift ;;
*)
    usage
    exit 2
    ;;
esac

finders=()
focus_texts=()
pass=()
policy_file=""
rigor=""
repo_root=""
base_ref=""
commit_ref=""
explicit_model=false
envelope=false
builtin_fallback=false
while [ "$#" -gt 0 ]; do
    case "$1" in
    --finder)
        [ "$#" -ge 2 ] && [[ "${2:-}" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || die "--finder requires a registry finder slug"
        finders+=("$2")
        shift 2
        ;;
    --focus)
        [ "$#" -ge 2 ] && [ -n "${2:-}" ] || die "--focus requires text"
        focus_texts+=("$2")
        shift 2
        ;;
    --policy)
        [ "$#" -ge 2 ] && [ -n "${2:-}" ] && [ -z "$policy_file" ] || die "--policy requires exactly one path"
        [ -f "$2" ] || die "--policy is not a file: $2"
        policy_file="$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")"
        shift 2
        ;;
    --rigor)
        [ "$#" -ge 2 ] && [[ "${2:-}" =~ ^[a-z]+$ ]] && [ -z "$rigor" ] || die "--rigor requires exactly one level name"
        rigor="$2"
        shift 2
        ;;
    --repo-root | --base | --commit | --model | --reasoning | --profile | --release | --frozen-render | \
        --run-id | --head | --stage | --round | --slot | --tier | --record-dir | --registry)
        [ "$#" -ge 2 ] || die "$1 requires a value"
        case "$1" in
        --repo-root) repo_root="$2" ;;
        --base) base_ref="$2" ;;
        --commit) commit_ref="$2" ;;
        --model) explicit_model=true ;;
        esac
        pass+=("$1" "$2")
        shift 2
        ;;
    --uncommitted | --require-effort | --envelope)
        [ "$1" != --envelope ] || envelope=true
        pass+=("$1")
        shift
        ;;
    -*)
        usage
        die "unrecognised flag: $1"
        ;;
    *)
        focus_texts+=("$1")
        shift
        ;;
    esac
done
[ -z "$policy_file" ] || [ -z "$rigor" ] ||
    die "--rigor selects how this script resolves the policy; a --policy projection is already resolved"
command -v jq >/dev/null 2>&1 || die "jq is required"

# Git runs against the reviewed checkout: --repo-root's, else this one.
repo="${repo_root:-$script_dir/..}"
repo="$(cd "$repo" && pwd -P)" || die "--repo-root is not a directory: $repo_root"
g() { git -C "$repo" "$@"; }

scratch="$(mktemp -d "${TMPDIR:-/tmp}/stage-review.XXXXXX")" || die "could not create a scratch directory"
trap 'rm -rf "$scratch"' EXIT

registry_file=""
if [ -z "$policy_file" ]; then
    # ── Resolve the policy at the review's base revision ───────────────────
    # shellcheck source=scripts/lib/review-scope.sh
    . "$script_dir/lib/review-scope.sh"
    # Every scope reads the merge base with the default branch (or with
    # --base) — never the branch itself. HEAD would let a branch commit a
    # policy edit and then review only its uncommitted remainder under it, and
    # a --commit's parent would let an earlier commit on the same branch
    # choose how a later one is reviewed. For --commit the merge base is taken
    # from the reviewed commit; its diff scope stays that one commit.
    anchor=HEAD
    if [ -n "$commit_ref" ]; then
        anchor="$(g rev-parse --verify --quiet "${commit_ref}^{commit}" 2>/dev/null || true)"
        [ -n "$anchor" ] || die "--commit $commit_ref is not a commit; cannot find the base revision to read the policy from"
    fi
    default_base="${base_ref:-$(cd "$repo" && review_default_base)}"
    [ -n "$default_base" ] || die "no base branch could be detected to read the policy from (no origin/HEAD, no local main or master); pass --base <ref>, or --policy"
    rev="$(g merge-base "$default_base" "$anchor" 2>/dev/null || true)"
    [ -n "$rev" ] || die "could not find the review's base revision to read the policy from; pass --base <ref>, or --policy"
    short="$(g rev-parse --short "$rev")"
    # A regular file at <rev>, or absent (return 1); anything else refuses.
    show_at() {
        local entry
        entry="$(g --literal-pathspecs ls-tree --full-tree "$rev" -- "$1")" || die "could not inspect $1 at $short"
        [ -n "$entry" ] || return 1
        case "$entry" in
        '100644 blob '* | '100755 blob '*) ;;
        *) die "$1 at $short is not a regular file" ;;
        esac
        g show "${rev}:$1" >"$2" || die "could not read $1 at $short"
    }
    no_policy() {
        echo "==> stage-review: $1; the runners keep their script defaults" >&2
        [ -z "$rigor" ] || die "--rigor needs a resolvable policy at $short"
    }
    reader=""
    if ! show_at .devflow.toml "$scratch/devflow.toml"; then
        no_policy "no .devflow.toml at $short"
    elif ! command -v node >/dev/null 2>&1; then
        die "node is required to resolve the ${MODE} finders from .devflow.toml (or run the finder's own task, e.g. task ${MODE}:codex)"
    else
        mkdir -p "$scratch/reader/lib"
        for candidate in scripts/devflow-policy.mjs \
            ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs \
            .claude/skills/dev-flow-support/assets/devflow-policy.mjs \
            .agents/skills/dev-flow-support/assets/devflow-policy.mjs; do
            if show_at "$candidate" "$scratch/reader/devflow-policy.mjs" &&
                show_at "${candidate%/*}/lib/toml-lite.mjs" "$scratch/reader/lib/toml-lite.mjs"; then
                reader="$scratch/reader/devflow-policy.mjs"
                break
            fi
        done
        if show_at agent-registry.json "$scratch/agent-registry.json"; then
            registry_file="$scratch/agent-registry.json"
        fi
        [ -n "$reader" ] || die "no policy reader at $short to resolve its .devflow.toml with"
        [ -n "$registry_file" ] || die "no agent-registry.json at $short to resolve the ${MODE} finders against"
    fi
    if [ -n "$reader" ]; then
        resolve() {
            local status=0
            node "$reader" resolve --policy "$scratch/devflow.toml" --registry "$registry_file" --json \
                ${rigor:+--rigor "$rigor"} "$@" >"$scratch/policy.json" 2>"$scratch/resolve.err" || status=$?
            # 3 = resolved with an indeterminate cross-check (no Taskfile
            # target list here); the projection is complete either way.
            case "$status" in
            0 | 3) ;;
            *)
                sed 's/^/    /' "$scratch/resolve.err" >&2
                [ ! -s "$scratch/policy.json" ] || jq -r '.cross_validation.errors[]? | "    " + .' "$scratch/policy.json" >&2 || true
                die "the policy at $short does not resolve (reader exit $status)"
                ;;
            esac
        }
        resolve
        # A --finder the policy does not list joins this run's selection,
        # checked by the reader exactly as a configured finder is.
        adds=()
        for slug in ${finders[@]+"${finders[@]}"}; do
            jq -e --arg s "$MODE" --arg f "$slug" '.stages[$s].finders | index($f) != null' "$scratch/policy.json" >/dev/null ||
                adds+=(--add-finder "$MODE:$slug")
        done
        [ "${#adds[@]}" -eq 0 ] || resolve "${adds[@]}"
        if jq -e 'has("finder_models")' "$scratch/policy.json" >/dev/null; then
            policy_file="$scratch/policy.json"
            echo "==> stage-review: policy read at $short (.devflow.toml, agent-registry.json and the reader)" >&2
        else
            # The finder list still comes from that policy; only the model and
            # effort fall back.
            echo "==> stage-review: the policy reader at $short predates per-finder model and effort; the runners keep their script defaults" >&2
            jq '{stages}' "$scratch/policy.json" >"$scratch/stages.json"
        fi
    fi
else
    registry_file="$repo/agent-registry.json"
    if jq -e '.policy_schema_version == 3' "$policy_file" >/dev/null; then
        die "$policy_file is a schema v3 projection; its finder resolution lands with harmon-devkit#2263"
    fi
fi

# ── Which finders ───────────────────────────────────────────────────────────
list_source="$policy_file"
[ -n "$list_source" ] || list_source="$scratch/stages.json"
configured=()
if [ -f "$list_source" ]; then
    while IFS= read -r slug; do configured+=("$slug"); done < <(jq -r --arg s "$MODE" '.stages[$s].finders[]?' "$list_source")
fi
if [ "${#finders[@]}" -gt 0 ]; then
    selected=("${finders[@]}")
    if [ -f "$list_source" ] && [ "$list_source" = "$policy_file" ] && [ "$policy_file" != "$scratch/policy.json" ]; then
        # A caller's projection is used as given: it cannot be widened here.
        for slug in "${selected[@]}"; do
            jq -e --arg s "$MODE" --arg f "$slug" '.stages[$s].finders + (.stages[$s].finder_fallbacks // []) | index($f) != null' \
                "$policy_file" >/dev/null ||
                die "$slug is not a $MODE finder in $policy_file; resolve the projection with --add-finder $MODE:$slug"
        done
    fi
elif [ "${#configured[@]}" -gt 0 ]; then
    selected=("${configured[@]}")
elif [ -f "$list_source" ]; then
    die "the policy lists no $MODE finder ([stage.$MODE].finders is empty); name one with --finder <slug>"
else
    # No policy at all: the built-in default finder for the stage. It is this
    # script's own fallback, not a registry lookup, so it runs the Codex
    # runner directly — a --repo-root checkout need carry no registry.
    case "$MODE" in
    challenge) selected=(codex-adversarial) ;;
    review) selected=(codex-verification) ;;
    esac
    builtin_fallback=true
fi
if [ "${#selected[@]}" -gt 1 ]; then
    [ "$explicit_model" = false ] || die "--model names one model, but ${#selected[@]} finders run (${selected[*]}); pick one with --finder"
    [ "$envelope" = false ] || die "--envelope publishes one slot, but ${#selected[@]} finders run (${selected[*]}); pick one with --finder"
fi

# ── How each runs — every one checked before any runs ───────────────────────
runners=()
if [ "$builtin_fallback" = true ]; then
    runners=("${selected[0]}|codex")
    selected=()
else
    [ -n "$registry_file" ] || registry_file="$repo/agent-registry.json"
    [ -f "$registry_file" ] || die "no agent-registry.json to look the $MODE finders up in"
fi
for slug in ${selected[@]+"${selected[@]}"}; do
    entry="$(jq -c --arg f "$slug" '[.finders[]? | select(.slug == $f)] | .[0] // empty' "$registry_file")" ||
        die "could not read $registry_file"
    [ -n "$entry" ] || die "'$slug' is not a registered finder"
    kind="$(jq -r '.kind // "cli"' <<<"$entry")"
    case "$kind" in
    agent)
        role=reviewer
        [ "$MODE" = review ] || role=challenger
        die "'$slug' is an agent finder, which has no local runner yet: the /review stage skill dispatches it as the $role role agent"
        ;;
    pr) die "'$slug' is a PR-side finder: it reviews the pull request, never a local stage" ;;
    esac
    target="$(jq -r '.invocation.target // ""' <<<"$entry")"
    case "$target" in
    "$MODE:codex") runners+=("$slug|codex") ;;
    "$MODE:"?*) runners+=("$slug|${target#"$MODE:"}") ;;
    *) die "'$slug' declares Taskfile target '$target', which is not a $MODE finder" ;;
    esac
done
if [ -n "$repo_root" ]; then
    for runner in "${runners[@]}"; do
        [ "${runner#*|}" = codex ] || die "--repo-root is supported by the Codex runner only, not by ${runner%%|*}"
    done
fi

# ── Run them ────────────────────────────────────────────────────────────────
first_failure=0
index=0
for runner in "${runners[@]}"; do
    index=$((index + 1))
    slug="${runner%%|*}"
    tool="${runner#*|}"
    argv=()
    [ -z "$policy_file" ] || argv+=(--policy "$policy_file")
    argv+=(${pass[@]+"${pass[@]}"} ${focus_texts[@]+"${focus_texts[@]}"})
    echo "==> stage-review [$index/${#runners[@]}] $MODE finder $slug" >&2
    status=0
    if [ "$tool" = codex ]; then
        "$script_dir/codex-review.sh" "$MODE" ${argv[@]+"${argv[@]}"} || status=$?
    else
        "$script_dir/finder-review.sh" "$MODE" "$tool" ${argv[@]+"${argv[@]}"} || status=$?
    fi
    if [ "$status" -ne 0 ]; then
        echo "==> stage-review: $slug exited $status" >&2
        [ "$first_failure" -ne 0 ] || first_failure="$status"
    fi
done
exit "$first_failure"
