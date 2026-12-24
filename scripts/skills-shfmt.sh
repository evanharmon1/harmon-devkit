#!/usr/bin/env bash
# Format or check repository shell files while preserving producer ownership of
# vendored skills. A skills release can use a newer shfmt than the consumer
# toolchain, so a provenance-declared producer pin selects a separately
# checksum-verified formatter for those files only.
set -euo pipefail

usage() {
    echo "Usage: $0 <check|format> [FILE ...]" >&2
    exit 2
}

die() {
    echo "skills-shfmt: $*" >&2
    exit 1
}

mode="${1:-}"
shift || true
case "$mode" in
check | format) ;;
*) usage ;;
esac

repo_root="$(git rev-parse --show-toplevel)" || die "must run inside a Git worktree"
files=()
if [ "$#" -gt 0 ]; then
    files=("$@")
else
    # Process substitution loses Git's exit status on an unreadable index.
    file_list="$(mktemp "${TMPDIR:-/tmp}/skills-files.XXXXXX")"
    trap 'rm -f "$file_list"' EXIT
    git ls-files -z -- '*.sh' '*.bash' >"$file_list"
    while IFS= read -r -d '' file; do
        files+=("$file")
    done <"$file_list"
    rm -f "$file_list"
    trap - EXIT
fi
[ "${#files[@]}" -gt 0 ] || exit 0

working_dir="$(pwd -P)"

run_local() {
    [ "${#local_files[@]}" -gt 0 ] || return 0
    if [ "$mode" = check ]; then
        shfmt -d "${local_files[@]}"
    else
        shfmt -w "${local_files[@]}"
    fi
}

# Match sync-skills.sh normalize_path and assert_safe_dest. Preserve spaces.
normalize_dest() {
    case "$1" in
    '' | /* | *$'\n'*) return 1 ;;
    esac
    local components=() component normalized=""
    IFS=/ read -r -a components <<<"$1"
    for component in "${components[@]}"; do
        case "$component" in
        '' | .) continue ;;
        ..) return 1 ;;
        esac
        normalized="${normalized:+$normalized/}$component"
    done
    [ -n "$normalized" ] || return 1
    printf '%s' "$normalized"
}

# Print the SHA-256 digest of a file, using whichever tool the platform has.
# Each tool is asked only to hash the file: `--check` and `--status` are GNU
# options, and macOS ships a `sha256sum` that rejects them. The output must be
# a 64-character hex digest, so a tool that fails, or prints something else,
# is skipped and the next one is tried.
sha256_digest() {
    local file="$1" tool digest
    for tool in sha256sum shasum; do
        command -v "$tool" >/dev/null 2>&1 || continue
        case "$tool" in
        sha256sum) digest="$(sha256sum "$file" 2>/dev/null | awk '{print $1}')" || digest="" ;;
        *) digest="$(shasum -a 256 "$file" 2>/dev/null | awk '{print $1}')" || digest="" ;;
        esac
        case "$digest" in
        *[!0-9a-f]*) continue ;;
        esac
        if [ "${#digest}" -eq 64 ]; then
            printf '%s' "$digest"
            return 0
        fi
    done
    return 1
}

producer_binary() {
    producer_version="$1"
    case "$(uname -s):$(uname -m):$producer_version" in
    Linux:x86_64:3.15.0 | Linux:amd64:3.15.0)
        producer_platform=linux
        producer_arch=amd64
        producer_sha256=f2492d84c0608cccadabf7b1f94f0b669352f17c5d19ecac5f1418b6835f5e41
        ;;
    Linux:arm64:3.15.0 | Linux:aarch64:3.15.0)
        producer_platform=linux
        producer_arch=arm64
        producer_sha256=80d76b688845a088c186a33842ab92678de473535e8c4a52a8777d0c69bd435a
        ;;
    Darwin:x86_64:3.15.0)
        producer_platform=darwin
        producer_arch=amd64
        producer_sha256=443074cbeda9421d3733e33f2600f918f92a0e3386dfd012379a7c933f06e89d
        ;;
    Darwin:arm64:3.15.0)
        producer_platform=darwin
        producer_arch=arm64
        producer_sha256=f47c095e05b61181986ae2043ff5025b6b7232ac194a75f519ab3f8e364653a9
        ;;
    Linux:*:*)
        die "unsupported vendored shfmt $producer_version on $(uname -m); update the trusted formatter pin before syncing this release"
        ;;
    *)
        die "vendored skills require shfmt $producer_version; this platform is unsupported"
        ;;
    esac

    producer_shfmt="shfmt-${producer_version}"
    if command -v "$producer_shfmt" >/dev/null 2>&1; then
        installed_version="$("$producer_shfmt" --version 2>/dev/null || true)"
        installed_version="${installed_version#v}"
        [ "$installed_version" != "$producer_version" ] || return 0
    fi
    command -v curl >/dev/null 2>&1 || die "curl is required to fetch checksum-verified shfmt $producer_version"
    command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 ||
        die "a SHA-256 tool is required to verify shfmt $producer_version"
    producer_tmp="$(mktemp -d "${TMPDIR:-/tmp}/skills-shfmt.XXXXXX")"
    trap 'rm -rf "$producer_tmp"' EXIT
    producer_path="$producer_tmp/shfmt"
    curl --fail --location --proto '=https' --tlsv1.2 --retry 3 \
        --output "$producer_path" \
        "https://github.com/mvdan/sh/releases/download/v${producer_version}/shfmt_v${producer_version}_${producer_platform}_${producer_arch}"
    actual_sha256="$(sha256_digest "$producer_path")" ||
        die "no usable SHA-256 tool could hash the download to verify shfmt $producer_version"
    [ "$actual_sha256" = "$producer_sha256" ] ||
        die "checksum verification failed for shfmt $producer_version"
    chmod 700 "$producer_path"
    producer_shfmt="$producer_path"
}

skills_dest=""
producer_version=""
managed_names=()
if [ -f "$repo_root/.skills-sync.yaml" ]; then
    command -v yq >/dev/null 2>&1 ||
        die "yq is required to determine skill ownership from .skills-sync.yaml"
    skills_dest=$(yq -er '.dest // ".claude/skills"' "$repo_root/.skills-sync.yaml") ||
        die "could not read .skills-sync.yaml destination"
    skills_dest="$(normalize_dest "$skills_dest")" || die "unsafe skills destination"
    marker="$repo_root/$skills_dest/dev-flow-support/assets/shfmt-version"
    if [ -e "$marker" ]; then
        [ -d "$repo_root/$skills_dest" ] && [ ! -L "$repo_root/$skills_dest" ] ||
            die "skills destination is missing or symlinked: $skills_dest"
        skills_dest_physical="$(cd "$repo_root/$skills_dest" && pwd -P)"
        [ -f "$marker" ] && [ ! -L "$marker" ] || die "producer formatter marker must be a regular file: $marker"
        provenance="$repo_root/$skills_dest/.SKILLS_PROVENANCE"
        [ -f "$provenance" ] && [ ! -L "$provenance" ] ||
            die "producer formatter marker requires a regular skills provenance file: $provenance"
        [ "$(grep -c '^# managed: ' "$provenance" || true)" -eq 1 ] ||
            die "producer formatter marker requires exactly one '# managed:' provenance line"
        managed_line="$(sed -n 's/^# managed: //p' "$provenance")"
        managed_values=()
        IFS=, read -r -a managed_values <<<"$managed_line"
        seen_dev_flow_support=no
        for managed_name in "${managed_values[@]}"; do
            managed_name="$(printf '%s' "$managed_name" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
            case "$managed_name" in
            '' | . | .. | *[!a-zA-Z0-9._-]*) die "unsafe managed skill name in $provenance" ;;
            esac
            [ -d "$repo_root/$skills_dest/$managed_name" ] && [ ! -L "$repo_root/$skills_dest/$managed_name" ] ||
                die "managed skill '$managed_name' is missing or symlinked under $skills_dest"
            for existing_name in "${managed_names[@]+"${managed_names[@]}"}"; do
                [ "$managed_name" != "$existing_name" ] ||
                    die "duplicate managed skill '$managed_name' in $provenance"
            done
            [ "$managed_name" != dev-flow-support ] || seen_dev_flow_support=yes
            managed_names+=("$managed_name")
        done
        [ "$seen_dev_flow_support" = yes ] ||
            die "producer formatter marker is not owned by provenance-declared dev-flow-support"
        producer_version="$(sed -n '1p' "$marker")"
        [ "$(wc -l <"$marker" | tr -d ' ')" -eq 1 ] &&
            [[ "$producer_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
            die "producer formatter marker must contain exactly one x.y.z version: $marker"
    fi
fi

local_files=()
producer_files=()
for file in "${files[@]}"; do
    case "$file" in
    /*) canonical_file="$file" ;;
    *) canonical_file="$working_dir/$file" ;;
    esac
    case "$canonical_file" in
    "$repo_root"/*) file_rel="${canonical_file#"$repo_root"/}" ;;
    *) file_rel="" ;;
    esac
    file_physical=""
    # An editor may open the entire worktree through an absolute symlink.
    if [ -n "$producer_version" ] && [ -d "${canonical_file%/*}" ]; then
        file_physical="$(cd "${canonical_file%/*}" && pwd -P)/${canonical_file##*/}"
    fi
    is_producer_file=no
    if [ -n "$producer_version" ]; then
        for managed_name in "${managed_names[@]}"; do
            case "$file_rel" in
            "$skills_dest/$managed_name/"*.sh | "$skills_dest/$managed_name/"*.bash)
                is_producer_file=yes
                ;;
            esac
            case "$file_physical" in
            "$skills_dest_physical/$managed_name/"*.sh | "$skills_dest_physical/$managed_name/"*.bash)
                is_producer_file=yes
                ;;
            esac
        done
    fi
    if [ "$is_producer_file" = yes ]; then
        producer_files+=("$file")
    else
        local_files+=("$file")
    fi
done

run_local
[ "${#producer_files[@]}" -gt 0 ] || exit 0

if [ "$mode" = format ]; then
    printf '%s\n' "skills-shfmt: leaving provenance-managed skills unchanged"
    exit 0
fi

producer_binary "$producer_version"
"$producer_shfmt" -d "${producer_files[@]}"
