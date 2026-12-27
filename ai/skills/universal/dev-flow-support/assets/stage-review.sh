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
# finder-review.sh <stage> <tool>, which refuses a tool it has no
# runner for. An `agent` finder runs through finder-review.sh <stage>
# agent, on the harness and with the prompt file its registry entry declares;
# that runner reads both at the merge base. It runs only with the envelope
# flags. A `pr` finder runs on the PR and is refused before anything runs.
#
# Which model and effort: each runner gets the policy projection with
# --policy, and takes its finder's model and effort from it (resolution order
# in lib/finder-policy.sh). The projection is either the caller's
# (--policy, resolved under whatever governance the caller owns) or resolved
# here from the review's BASE revision — the merge base with the default
# branch, or with --base — never the working tree, so a change cannot choose
# the model, effort or finders that review it (AGENTS.md "Rigor and
# Strategy", merge-base rule). The policy file, the registry AND the reader
# are all read at that revision. Where that revision has no policy, no
# registry, or a reader that predates per-finder resolution, the runners get
# no --policy and keep their script defaults, and this script says so. With
# no registry there, only the stage's built-in Codex finder can run: a
# --finder, or a configured finder other than it, is refused rather than
# validated against the working tree. With no default branch at all (a
# remoteless checkout), an explicit --commit or --uncommitted scope still runs
# on script defaults when nothing reviewed carries a .devflow.toml.
#
# Which finder each runner fills: it is handed the selected slug (--finder)
# and, where supported, its registry (--finder-registry), and
# re-validates that binding itself, so a registry alias of a runner is filled,
# reported and bound as itself. A multi-finder run reads a fingerprint of the
# review subject (HEAD, the base refs, the working tree) before the first
# finder and after each one, and stops if it moved; a --commit ref is passed
# on as its SHA. FINDER_REVIEW_DRY_RUN=1 is refused: a preview is not a review.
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
# A caller's Git environment must not redirect discovery away from the asset.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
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
uncommitted=false
explicit_model=false
envelope=false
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
        [ "$1" != --uncommitted ] || uncommitted=true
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
# A preview is not a review. FINDER_REVIEW_DRY_RUN=1 makes finder-review.sh
# print its command and exit 0 without running anything, and codex-review.sh
# has no preview at all, so under this dispatcher it would either report a
# review that never happened or run one that was asked not to. Refuse both.
if [ "${FINDER_REVIEW_DRY_RUN:-}" = 1 ]; then
    die "FINDER_REVIEW_DRY_RUN=1 asks for a preview, which is not a review: nothing ran. Preview one finder with its own task (e.g. FINDER_REVIEW_DRY_RUN=1 task ${MODE}:copilot)"
fi
command -v jq >/dev/null 2>&1 || die "jq is required"

# Git runs against the reviewed checkout: --repo-root's, else this one.
code_root="$(git -C "$script_dir" rev-parse --show-toplevel)" || die "the stage runner must be installed in a Git worktree"
codex_runner="$code_root/scripts/codex-review.sh"
repo="${repo_root:-$code_root}"
repo="$(cd "$repo" && pwd -P)" || die "--repo-root is not a directory: $repo_root"
g() { GIT_NO_REPLACE_OBJECTS=1 git -C "$repo" "$@"; }
# shellcheck source=lib/review-scope.sh
. "$script_dir/lib/review-scope.sh"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/stage-review.XXXXXX")" || die "could not create a scratch directory"
trap 'rm -rf "$scratch"' EXIT

# The reviewed commit, as an immutable SHA: every runner reviews the same one,
# whatever the ref points at by the time a later runner starts.
commit_sha=""
if [ -n "$commit_ref" ]; then
    commit_sha="$(g rev-parse --verify --quiet "${commit_ref}^{commit}" 2>/dev/null || true)"
    [ -n "$commit_sha" ] || die "--commit $commit_ref is not a commit"
fi

# Whether a tree-ish carries a .devflow.toml (0) or provably does not (1).
has_policy_at() {
    local entry
    entry="$(g --literal-pathspecs ls-tree --full-tree "$1" -- .devflow.toml)" || die "could not inspect .devflow.toml at $1"
    [ -n "$entry" ]
}

# self_resolved: this script resolved the policy (no caller --policy), so the
# registry it validates and dispatches with is the trusted base's, never the
# working tree's. An empty registry_file then means the base has none.
self_resolved=false
registry_file=""
# A regular file at <rev>, or absent (return 1); anything else refuses.
show_at() {
    local entry
    [ -n "$rev" ] || return 1
    entry="$(g --literal-pathspecs ls-tree --full-tree "$rev" -- "$1")" || die "could not inspect $1 at $short"
    [ -n "$entry" ] || return 1
    case "$entry" in
    '100644 blob '* | '100755 blob '*) ;;
    *) die "$1 at $short is not a regular file" ;;
    esac
    g show "${rev}:$1" >"$2" || die "could not read $1 at $short"
}
if [ -z "$policy_file" ]; then
    self_resolved=true
    # ── Resolve the policy at the review's base revision ───────────────────
    # Every scope reads the merge base with the default branch (or with
    # --base) — never the branch itself. HEAD would let a branch commit a
    # policy edit and then review only its uncommitted remainder under it, and
    # a --commit's parent would let an earlier commit on the same branch
    # choose how a later one is reviewed. For --commit the merge base is taken
    # from the reviewed commit; its diff scope stays that one commit.
    anchor="${commit_sha:-HEAD}"
    default_base="${base_ref:-$(cd "$repo" && review_default_base)}"
    rev=""
    short="(no base revision)"
    if [ -n "$default_base" ]; then
        rev="$(g merge-base "$default_base" "$anchor" 2>/dev/null || true)"
        [ -n "$rev" ] || die "could not find the review's base revision to read the policy from; pass --base <ref>, or --policy"
        short="$(g rev-parse --short "$rev")"
    elif [ -n "$commit_sha" ] || [ "$uncommitted" = true ]; then
        # No default branch to take a merge base with (a remoteless checkout
        # on, say, develop). An explicit --commit or --uncommitted scope still
        # needs no base for its diff, and with no policy anywhere in what is
        # reviewed there is nothing to govern it: the runners keep their
        # script defaults. A policy in any candidate tree is never trusted —
        # with no base to read a trusted copy from, that still refuses.
        if { [ -n "$commit_sha" ] && has_policy_at "$commit_sha"; } ||
            { g rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null && has_policy_at HEAD; } ||
            [ -e "$repo/.devflow.toml" ] || [ -L "$repo/.devflow.toml" ]; then
            die "no base branch could be detected to read the policy from (no origin/HEAD, no local main or master), and the reviewed checkout carries a .devflow.toml that cannot govern its own review; pass --base <ref>, or --policy"
        fi
    else
        die "no base branch could be detected to read the policy from (no origin/HEAD, no local main or master); pass --base <ref>, --commit <sha>, --uncommitted, or --policy"
    fi
    if show_at agent-registry.json "$scratch/agent-registry.json"; then
        registry_file="$scratch/agent-registry.json"
    fi
    no_policy() {
        echo "==> stage-review: $1; the runners keep their script defaults" >&2
        [ -z "$rigor" ] || die "--rigor needs a resolvable policy at $short"
    }
    reader=""
    if [ -z "$rev" ]; then
        no_policy "no base revision, and no .devflow.toml in the reviewed checkout"
    elif ! show_at .devflow.toml "$scratch/devflow.toml"; then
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
        [ -n "$reader" ] || die "no policy reader at $short to resolve its .devflow.toml with"
    fi
    if [ -n "$reader" ]; then
        resolve() {
            local status=0
            node "$reader" resolve --policy "$scratch/devflow.toml" ${registry_file:+--registry "$registry_file"} --json \
                ${rigor:+--rigor "$rigor"} "$@" >"$scratch/policy.json" 2>"$scratch/resolve.err" || status=$?
            # 3 = resolved with an indeterminate cross-check (no Taskfile
            # target list here, or no registry); the projection is complete.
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
        [ "${#adds[@]}" -eq 0 ] || [ -z "$registry_file" ] || resolve "${adds[@]}"
        if [ -n "$registry_file" ] && jq -e 'has("finder_models")' "$scratch/policy.json" >/dev/null; then
            policy_file="$scratch/policy.json"
            echo "==> stage-review: policy read at $short (.devflow.toml, agent-registry.json and the reader)" >&2
        else
            # The finder list still comes from that policy; only the model and
            # effort fall back.
            if [ -z "$registry_file" ]; then
                echo "==> stage-review: no agent-registry.json at $short; the runners keep their script defaults" >&2
            else
                echo "==> stage-review: the policy reader at $short predates per-finder model and effort; the runners keep their script defaults" >&2
            fi
            jq '{stages}' "$scratch/policy.json" >"$scratch/stages.json"
        fi
    fi
else
    # The caller resolved the policy, but which runner a finder starts is still
    # read at the merge base, so a branch cannot swap its reviewer. Only where
    # there is no base, or no registry at it, is the checkout's one used; the
    # agent runner refuses on its own there.
    registry_file="$repo/agent-registry.json"
    default_base="${base_ref:-$(cd "$repo" && review_default_base)}"
    rev="$([ -z "$default_base" ] || g merge-base "$default_base" "${commit_sha:-HEAD}" 2>/dev/null || true)"
    short="${rev:0:12}"
    ! show_at agent-registry.json "$scratch/agent-registry.json" || registry_file="$scratch/agent-registry.json"
    if jq -e '.policy_schema_version == 3' "$policy_file" >/dev/null; then
        die "$policy_file is a schema v3 projection; its finder resolution lands with harmon-devkit#2263"
    fi
fi

# The stage's built-in finder: the one finder this script can dispatch with no
# registry, because it is its own fallback rather than a registry lookup.
case "$MODE" in
challenge) builtin_slug=codex-adversarial ;;
review) builtin_slug=codex-verification ;;
esac
# Self-resolved with no base registry: only the built-in finder is runnable.
registryless=false
[ "$self_resolved" = false ] || [ -n "$registry_file" ] || registryless=true

# ── Which finders ───────────────────────────────────────────────────────────
list_source="$policy_file"
[ -n "$list_source" ] || list_source="$scratch/stages.json"
configured=()
if [ -f "$list_source" ]; then
    while IFS= read -r slug; do configured+=("$slug"); done < <(jq -r --arg s "$MODE" '.stages[$s].finders[]?' "$list_source")
fi
if [ "${#finders[@]}" -gt 0 ]; then
    # An explicit selection is validated against a registry, always: with
    # none at the base there is nothing trusted to validate it against.
    [ "$registryless" = false ] ||
        die "--finder ${finders[*]} needs an agent-registry.json at the review's base to validate it against, and there is no agent-registry.json at $short"
    selected=("${finders[@]}")
    if [ -f "$list_source" ] && [ "$list_source" = "$policy_file" ] && [ "$self_resolved" = false ]; then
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
    # No policy at all: the stage's built-in finder.
    selected=("$builtin_slug")
fi
if [ "${#selected[@]}" -gt 1 ]; then
    [ "$explicit_model" = false ] || die "--model names one model, but ${#selected[@]} finders run (${selected[*]}); pick one with --finder"
    [ "$envelope" = false ] || die "--envelope publishes one slot, but ${#selected[@]} finders run (${selected[*]}); pick one with --finder"
fi

# ── How each runs — every one checked before any runs ───────────────────────
# Each entry is slug|tool|bind: bind=yes hands the runner the selected slug
# and the registry it was validated against, so the runner fills, reports and
# re-validates exactly that finder rather than reconstructing a default name.
runners=()
if [ "$registryless" = true ]; then
    for slug in "${selected[@]}"; do
        [ "$slug" = "$builtin_slug" ] ||
            die "'$slug' needs an agent-registry.json at the review's base to be dispatched, and there is no agent-registry.json at $short"
        runners+=("$slug|codex|no")
    done
else
    [ -f "$registry_file" ] || die "no agent-registry.json to look the $MODE finders up in"
    for slug in "${selected[@]}"; do
        entry="$(jq -c --arg f "$slug" '[.finders[]? | select(.slug == $f)] | .[0] // empty' "$registry_file")" ||
            die "could not read $registry_file"
        [ -n "$entry" ] || die "'$slug' is not a registered finder"
        kind="$(jq -r '.kind // "cli"' <<<"$entry")"
        case "$kind" in
        agent)
            [ "$envelope" = true ] ||
                die "'$slug' is an agent finder, which runs only with the envelope flags: --envelope --run-id --head --stage --round --slot --tier --record-dir --base"
            runners+=("$slug|agent|agent")
            continue
            ;;
        pr) die "'$slug' is a PR-side finder: it reviews the pull request, never a local stage" ;;
        esac
        target="$(jq -r '.invocation.target // ""' <<<"$entry")"
        case "$target" in
        "$MODE:codex")
            # Only DevKit's own Codex accepts --finder-registry. Validate
            # here for the template, which takes just --finder and --policy.
            if [ "$script_dir" = "$code_root/ai/skills/universal/dev-flow-support/assets" ]; then
                runners+=("$slug|codex|yes")
            else
                # shellcheck source=lib/finder-policy.sh
                . "$script_dir/lib/finder-policy.sh"
                finder_binding_check "$registry_file" "$slug" "$MODE" codex
                runners+=("$slug|codex|public")
            fi
            ;;
        "$MODE:"?*) runners+=("$slug|${target#"$MODE:"}|yes") ;;
        *) die "'$slug' declares Taskfile target '$target', which is not a $MODE finder" ;;
        esac
    done
fi
# Check the entire selection before the first call, including the registryless
# default. An external --repo-root supplies the review subject, never the CLI.
for runner in "${runners[@]}"; do
    case "$runner" in
    *'|codex|'*)
        [ -f "$codex_runner" ] && [ -x "$codex_runner" ] || die "missing or non-executable Codex runner: $codex_runner"
        ;;
    *) [ -z "$repo_root" ] || die "--repo-root is supported by the Codex runner only, not by ${runner%%|*}" ;;
    esac
done

# The runners resolve their scope live, so a --commit ref is handed on as the
# SHA resolved above.
if [ -n "$commit_sha" ]; then
    i=0
    while [ "$i" -lt "${#pass[@]}" ]; do
        [ "${pass[$i]}" != --commit ] || pass[i + 1]="$commit_sha"
        i=$((i + 1))
    done
fi

# What every finder of one run reviews: HEAD, the base refs the scope reads,
# and the working tree's content (tracked changes and untracked files). Read
# before the first finder and after each one, so finders that each resolve the
# scope live cannot silently review different subjects.
subject_fingerprint() {
    {
        g rev-parse --verify --quiet 'HEAD^{commit}' || echo no-head
        printf 'commit %s\n' "$commit_sha"
        for ref in "$base_ref" "$(cd "$repo" && review_default_base)"; do
            [ -z "$ref" ] || printf 'base %s %s\n' "$ref" "$(g rev-parse --verify --quiet "${ref}^{commit}" || echo missing)"
        done
        g diff --binary HEAD -- 2>/dev/null || echo no-diff
        g ls-files --others --exclude-standard -z | while IFS= read -r -d '' path; do
            printf 'untracked %s %s\n' "$path" "$(g hash-object -- "$path" 2>/dev/null || echo unreadable)"
        done
    } | g hash-object --stdin
}

# ── Run them ────────────────────────────────────────────────────────────────
first_failure=0
index=0
subject=""
[ "${#runners[@]}" -le 1 ] || subject="$(subject_fingerprint)"
for runner in "${runners[@]}"; do
    index=$((index + 1))
    slug="${runner%%|*}"
    rest="${runner#*|}"
    tool="${rest%%|*}"
    bind="${rest#*|}"
    argv=()
    [ -z "$policy_file" ] || argv+=(--policy "$policy_file")
    [ "$bind" = no ] || argv+=(--finder "$slug")
    # The agent runner takes no registry: it reads the governing one itself.
    [ "$bind" != yes ] || argv+=(--finder-registry "$registry_file")
    argv+=(${pass[@]+"${pass[@]}"} ${focus_texts[@]+"${focus_texts[@]}"})
    echo "==> stage-review [$index/${#runners[@]}] $MODE finder $slug" >&2
    status=0
    if [ "$tool" = codex ]; then
        "$codex_runner" "$MODE" ${argv[@]+"${argv[@]}"} || status=$?
    else
        "$script_dir/finder-review.sh" "$MODE" "$tool" ${argv[@]+"${argv[@]}"} || status=$?
    fi
    if [ "$status" -ne 0 ]; then
        echo "==> stage-review: $slug exited $status" >&2
        [ "$first_failure" -ne 0 ] || first_failure="$status"
    fi
    if [ -n "$subject" ] && [ "$(subject_fingerprint)" != "$subject" ]; then
        echo "==> stage-review: the review subject changed while $slug ran (HEAD, a base ref or the working tree moved);" >&2
        echo "    the finders of this run did not all review the same change. Stopping; re-run on a still tree." >&2
        exit 1
    fi
done
exit "$first_failure"
