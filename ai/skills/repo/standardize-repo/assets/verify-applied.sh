#!/usr/bin/env bash
#
# verify-applied.sh — validate a repo AFTER harmon-init conventions were applied.
#
# Usage:
#   verify-applied.sh [--renovate-only] [--reconcile-output FILE] [--ack-codeowner-change @old=@new]... [TARGET_DIR]
#   TARGET_DIR defaults to ".". Each acknowledgement must name one owner that
#   was actually dropped from main and one replacement present in the new file.
#
# Mirrors the validation philosophy of harmon-init's scripts/test-template.sh,
# but runs against an ALREADY-RENDERED, real repo (the result of `copier copy`
# / `copier update`), not a throwaway copier render. So it:
#   - delegates the heavy linting to the repo's own gate (`task verify`) instead
#     of re-implementing every linter, and
#   - spot-checks the structural invariants the template guarantees
#     (AGENTS.md canonical + agent-instruction symlinks, a parseable Taskfile,
#     no unrendered jinja markers, no leaked secrets).
#
# All checks accumulate; the script exits non-zero if ANY check fails, so it is
# safe to run as a post-apply gate in CI or locally.
#
# Portable to macOS bash 3.2 (no mapfile, no grep -P, no associative arrays).

set -euo pipefail

usage() {
    cat >&2 <<'USAGE'
Usage:
  verify-applied.sh [--renovate-only] [--reconcile-output FILE] [--ack-codeowner-change @old=@new]... [TARGET_DIR]

Write the reconcile JSON array from the same ruleset run as the advisory.
Use an output path outside the target checkout.

The CODEOWNERS acknowledgement is intentionally exact: repeat it for each
intentional owner migration. The verifier rejects stale, extra, malformed, or
non-materialized mappings; there is no blanket access-control bypass.
USAGE
}

target=""
renovate_only=0
reconcile_output=""
codeowner_ack_count=0
codeowner_acks=()
while [ $# -gt 0 ]; do
    case "$1" in
    --renovate-only)
        renovate_only=1
        shift
        ;;
    --reconcile-output)
        if [ "$#" -lt 2 ] || [ -n "$reconcile_output" ] || [ -z "$2" ]; then
            usage
            exit 2
        fi
        case "$2" in
        /*) reconcile_output="$2" ;;
        *) reconcile_output="$PWD/$2" ;;
        esac
        shift 2
        ;;
    --ack-codeowner-change)
        [ $# -ge 2 ] || {
            usage
            echo "FAIL: --ack-codeowner-change requires @old=@new" >&2
            exit 2
        }
        ack="$2"
        if ! grep -qE '^@[A-Za-z0-9_/-]+=@[A-Za-z0-9_/-]+$' <<<"$ack"; then
            usage
            echo "FAIL: malformed CODEOWNERS acknowledgement: $ack" >&2
            exit 2
        fi
        old="${ack%%=*}"
        new="${ack#*=}"
        if [ "$old" = "$new" ]; then
            echo "FAIL: CODEOWNERS acknowledgement must name a real migration: $ack" >&2
            exit 2
        fi
        codeowner_acks+=("$ack")
        codeowner_ack_count=$((codeowner_ack_count + 1))
        shift 2
        ;;
    -h | --help)
        usage
        exit 0
        ;;
    -*)
        usage
        echo "FAIL: unknown argument: $1" >&2
        exit 2
        ;;
    *)
        if [ -n "$target" ]; then
            usage
            echo "FAIL: more than one target directory given" >&2
            exit 2
        fi
        target="$1"
        shift
        ;;
    esac
done
[ -n "$target" ] || target="."

if [ "$renovate_only" -eq 1 ] && { [ -n "$reconcile_output" ] || [ "$codeowner_ack_count" -gt 0 ]; }; then
    usage
    echo "FAIL: --renovate-only cannot be combined with --reconcile-output or --ack-codeowner-change" >&2
    exit 2
fi

if [ ! -d "$target" ]; then
    echo "FAIL: target directory not found: $target" >&2
    exit 1
fi

reconcile_probe="$(cd "$(dirname "$0")" && pwd)/reconcile-probe.sh"
cd "$target"

have() { command -v "$1" >/dev/null 2>&1; }

# owner/repo for the checkout's origin remote, or nothing when it is not a
# GitHub remote (or not a git work tree at all).
github_remote_nwo() {
    local remote_url nwo=""
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
    remote_url="$(git remote get-url origin 2>/dev/null || true)"
    case "$remote_url" in
    https://github.com/*) nwo="${remote_url#https://github.com/}" ;;
    git@github.com:*) nwo="${remote_url#git@github.com:}" ;;
    ssh://git@github.com/*) nwo="${remote_url#ssh://git@github.com/}" ;;
    esac
    nwo="${nwo%.git}"
    printf '%s\n' "${nwo%/}"
}

fail=0
fail_msgs=""
err() {
    echo "FAIL: $*" >&2
    fail=1
    # accumulate a one-line summary of each failed check for the final verdict,
    # so "FAILED" names what failed rather than trailing the advisory drift WARN
    fail_msgs="${fail_msgs}    - $(printf '%s' "$*" | head -n 1)
"
}

if [ "$renovate_only" -eq 0 ]; then
    echo "Verifying applied conventions in: $(pwd)"

    # ── 1. The repo's own gate: `task verify` (lint + output checks) ─────
    # This is the authoritative check — it runs whatever lint/test targets the
    # generated Taskfile defines. We only orchestrate the structural spot-checks
    # below; we do NOT duplicate the linters here.
    if [ -f Taskfile.yml ] || [ -f Taskfile.yaml ]; then
        if have task; then
            # `task verify` is a heavy gate. Where the dev-flow skills' gate
            # runner travels beside this skill (vendored: two directories up;
            # in the source repository: three), the gate starts through it
            # and waits until the machine has room. Where it is not found, or
            # there is no node, the gate starts directly, as it always did.
            # The directory is resolved physically first: through a linked
            # skill directory the shell and node would otherwise follow `..`
            # to two different places.
            gate_runner=""
            skill_assets="$(cd "$(dirname "$reconcile_probe")" && pwd -P)"
            for candidate in "$skill_assets/../../dev-flow-support/assets/gate-runner.mjs" \
                "$skill_assets/../../../universal/dev-flow-support/assets/gate-runner.mjs"; do
                if [ -z "$gate_runner" ] && [ -f "$candidate" ]; then gate_runner=$candidate; fi
            done
            if [ -n "$gate_runner" ] && have node; then
                node "$gate_runner" run verify ||
                    err "'task verify' failed (started through the gate runner, whose lines above say whether the gate ran)"
            elif ! task verify; then
                err "'task verify' failed"
            fi
        else
            echo "WARN: 'task' (go-task) not installed — skipping 'task verify' gate"
        fi
    else
        echo "WARN: no Taskfile.yml — repo may not have been standardized yet"
    fi

    # ── 2. AGENTS.md is canonical; agent-instruction files symlink to it ─
    # copier.yml sets _preserve_symlinks: true so CLAUDE.md / GEMINI.md /
    # .github/copilot-instructions.md stay as links pointing at AGENTS.md
    # (copilot's canonical path is one dir down, so it links to ../AGENTS.md).
    if [ ! -e AGENTS.md ]; then
        err "AGENTS.md missing"
    elif [ -L AGENTS.md ] || [ ! -f AGENTS.md ]; then
        err "AGENTS.md should be a regular file, not a symlink or directory"
    fi

    for link in CLAUDE.md GEMINI.md; do
        if [ ! -L "$link" ]; then
            err "$link should be a symlink to AGENTS.md"
        elif [ "$(readlink "$link")" != "AGENTS.md" ]; then
            err "$link should resolve to AGENTS.md (found: $(readlink "$link"))"
        fi
    done

    # copilot's instructions file is optional, but if present it must link upward.
    copilot=".github/copilot-instructions.md"
    if [ -e "$copilot" ] || [ -L "$copilot" ]; then
        if [ ! -L "$copilot" ]; then
            err "$copilot should be a symlink to ../AGENTS.md"
        elif [ "$(readlink "$copilot")" != "../AGENTS.md" ]; then
            err "$copilot should resolve to ../AGENTS.md (found: $(readlink "$copilot"))"
        fi
    fi

    # ── 3. The generated Taskfile actually parses ───────────────────────
    # `task verify` above would catch this too, but a broken Taskfile makes that
    # step error out ambiguously; this gives a precise message.
    if { [ -f Taskfile.yml ] || [ -f Taskfile.yaml ]; } && have task; then
        if ! task --color=false --list-all >/dev/null 2>&1; then
            err "Taskfile does not parse ('task --list-all' failed)"
        fi
    fi

    # ── 3r. Live ruleset drift (advisory, capability-gated) ────────────
    if [ -n "$reconcile_output" ]; then
        if ! "$reconcile_probe" >"$reconcile_output"; then
            echo "INFO: reconcile probe not recorded — could not write the report rows" >&2
        fi
    elif ! "$reconcile_probe" --ruleset-only; then
        echo "INFO: ruleset audit not checked — could not run the probe" >&2
    fi

    # ── 3a. Skills-sync never-vendored warning (advisory) ────────────────
    # A newly rendered manifest deliberately starts with no provenance so the
    # skills-sync gates can remain inert until a maintainer elects to vendor. That
    # decision changes the target's CI and Dev Loop, so make the state visible here
    # without turning it into a hard failure. The manifest's `dest` values, rather
    # than a fixed Claude/Codex path, are authoritative because consumers may choose
    # a different harness layout.
    skills_sync_manifest=".skills-sync.yaml"
    if [ -f "$skills_sync_manifest" ] && ! have yq; then
        echo "WARN: cannot assess provenance in .skills-sync.yaml — install yq." >&2
    elif [ -f "$skills_sync_manifest" ]; then
        skills_sync_dest="$(yq -r '.dest // ""' "$skills_sync_manifest" 2>/dev/null || true)"
        skills_sync_agents_dest="$(
            yq -r '.agents.dest // ""' "$skills_sync_manifest" 2>/dev/null || true
        )"
        skills_sync_agents_requested=false
        if [ "$(
            yq -r 'has("agents")' "$skills_sync_manifest" 2>/dev/null || true
        )" = "true" ]; then
            skills_sync_agents_requested=true
        fi

        skills_sync_managed=0
        if [ -n "$skills_sync_dest" ] &&
            grep -q '^# managed:' "$skills_sync_dest/.SKILLS_PROVENANCE" 2>/dev/null; then
            skills_sync_managed=1
        fi

        skills_sync_agents_managed=0
        if [ "$skills_sync_agents_requested" = false ]; then
            skills_sync_agents_managed=1
        elif [ -n "$skills_sync_agents_dest" ] &&
            grep -q '^# managed:' \
                "$skills_sync_agents_dest/.AGENTS_PROVENANCE" 2>/dev/null; then
            skills_sync_agents_managed=1
        fi

        skills_sync_assets=""
        if [ -n "$skills_sync_dest" ] && [ "$skills_sync_managed" -eq 0 ]; then
            skills_sync_assets="skills"
        fi
        if [ "$skills_sync_agents_requested" = true ] &&
            [ -n "$skills_sync_agents_dest" ] &&
            [ "$skills_sync_agents_managed" -eq 0 ]; then
            if [ -n "$skills_sync_assets" ]; then
                skills_sync_assets="$skills_sync_assets and agents"
            else
                skills_sync_assets="agents"
            fi
        fi

        if [ -n "$skills_sync_assets" ]; then
            printf '%s%s\n' \
                "WARN: .skills-sync.yaml is never vendored: $skills_sync_assets have no # managed: provenance; run " \
                "'task sync:skills' to materialize them." >&2
        fi
    fi

    # ── 3b. Required universal Taskfile targets are present ──────────────
    # Every standardized repo defines these regardless of project_type. A missing
    # one means the Taskfile drifted from (or predates) the current template — the
    # recurring example is status:setup (the setup-completeness audit), which older
    # forks of scripts/status.sh + Taskfile never had.
    if { [ -f Taskfile.yml ] || [ -f Taskfile.yaml ]; } && have task; then
        tasklist="$(task --color=false --list-all 2>/dev/null || true)"
        for t in verify check security status:setup install:hooks; do
            if ! grep -qE "^[* ]*${t}:([[:space:]]|\$)" <<<"$tasklist"; then
                err "Taskfile missing required target: ${t}"
            fi
        done
    fi

    # ── 3c. Workflow ↔ Taskfile contract ────────────────────────────────
    # Every CI job / git hook delegates to a `task` target; enforce the CONVERSE —
    # every `task <target>` a workflow invokes MUST exist in the Taskfile. CI's
    # lint/build jobs call targets `task verify` never runs (e.g. test:tasks,
    # test:hooks, test:devcontainer:permissions). A Taskfile that drifted from the
    # template — or was restored wholesale from a pre-template `main` during a
    # Path-B adopt while the template's workflows were taken as-is — can omit them,
    # so `task verify` (and this script's §1 gate) stays GREEN while CI goes RED.
    # This existence check catches that class at apply time. We anchor on a command
    # CONTEXT — `run: task <t>`, a run-block line starting with `task <t>`, or
    # `&& task <t>` — so prose ("the specific task described"), renovate comments
    # (`go-task/task extractVersion`), and `setup-task@<sha>` never match.
    if [ -d .github/workflows ] && { [ -f Taskfile.yml ] || [ -f Taskfile.yaml ]; } && have task; then
        tasklist="$(task --color=false --list-all 2>/dev/null || true)"
        called="$(
            grep -rhoE '(run:[[:space:]]*|^[[:space:]]*|&&[[:space:]]*)task +[a-z][a-z0-9:_-]*' .github/workflows/ 2>/dev/null |
                sed -E 's/.*task +//' | sort -u || true
        )"
        for t in $called; do
            if ! grep -qE "^[* ]*${t}:([[:space:]]|\$)" <<<"$tasklist"; then
                err "workflow calls 'task ${t}' but the Taskfile has no such target"
            fi
        done
    fi

    # ── 3d. Terraform lint + provider-lock contract ──────────────────────
    # Terraform coverage is capability-gated, not universal. When a repo selected
    # include_terraform OR contains first-party .tf files, `task check` must actually
    # reach fmt, TFLint, Checkov, and the cross-platform provider-lock check. Merely
    # naming those tools in docs (or committing one host's lock file) is not proof.
    include_terraform_answer=""
    if [ -f .copier-answers.yml ]; then
        include_terraform_answer="$(
            sed -n -E 's/^[[:space:]]*include_terraform:[[:space:]]*([^#[:space:]]+).*$/\1/p' .copier-answers.yml |
                tail -n 1 | tr '[:upper:]' '[:lower:]' | tr -d "\"'"
        )"
    fi

    repo_files=""
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        repo_files="$(git ls-files --cached --others --exclude-standard 2>/dev/null || true)"
    else
        repo_files="$(find . -type f 2>/dev/null | sed 's#^\./##' || true)"
    fi

    # A Copier TEMPLATE repo's payload is not its own source, for the purpose of
    # deciding which CAPABILITIES this repo implements. harmon-init ships
    # `template/[% if include_terraform %]terraform[% endif %]/main.tf` — a file the
    # GENERATED repo receives, not Terraform harmon-init lints — and counting it
    # turns on the whole Terraform contract (lint tasks, provider-lock helper, a
    # required terraform-verify) against a repo that rightly implements none of it.
    # The payload root is whatever `copier.yml` declares as `_subdirectory`, so only
    # a real template repo is affected.
    #
    # SCOPE: capability gating only. `repo_files` itself stays whole, because the
    # payload IS authored code the template distributes — hiding it from the CodeQL
    # matrix-drift check below would turn a security-coverage question ("is this
    # language scanned?") into a blind spot.
    # Expand Copier's `!include <glob>` documents in place. Copier splices the
    # referenced files' documents into the manifest before merging; yq has no such
    # tag and fails the whole merge on it ("cannot multiply !!map with !include"),
    # which would drop the payload root for a perfectly valid template.
    #
    # Two details are taken from Copier's own loader (`_template.load_template_config`)
    # rather than guessed: its `!include` constructor closes over the TOP-LEVEL
    # manifest, so every nested glob resolves against that one directory, and it
    # reuses the same loader class, so includes nest.
    #
    # DELIBERATE BOUNDARY: Copier globs with Python's `Path.glob`, which this cannot
    # reproduce in portable shell — a quoted path containing spaces would be word
    # split, and bash 3.2 has no `globstar` for `**`. Rather than half-match those,
    # the expansion refuses them and the caller declines the exclusion with a
    # diagnostic. Declining only over-reports a capability; guessing the wrong
    # directory would skip a contract the repo really owes.
    copier_include_unsupported=0
    copier_include_invalid=0
    copier_manifest_expanded() {
        local manifest="$1" root_dir="$2" depth="${3:-0}"
        local line include_glob include_file include_matches include_unreadable
        local saved_dotglob
        # Cap the depth: a cyclic include would otherwise spin forever. At the cap
        # the file is emitted unexpanded, leaving any tag for yq to reject — which
        # surfaces as the "could not parse" diagnostic.
        if [ "$depth" -ge 8 ]; then
            cat "$manifest"
            return 0
        fi
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
            '!include '*)
                include_glob="$(
                    printf '%s' "${line#!include }" |
                        sed -E 's/[[:space:]]+#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//' |
                        sed -E 's/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/'
                )"
                case "$include_glob" in
                /*)
                    # Copier rejects the manifest outright here:
                    # `raise ValueError("YAML include file path must be a relative
                    # path")`. Concatenating it onto the root would happily read a
                    # repo-root fragment and trust a `_subdirectory` Copier never
                    # loads.
                    copier_include_invalid=1
                    continue
                    ;;
                *[[:space:]]* | *'**'*)
                    copier_include_unsupported=1
                    continue
                    ;;
                esac
                # `Path.glob` matches leading-dot names (unlike the `glob` module
                # and unlike bash's default), so `*frag.yml` finds `.b-frag.yml` for
                # Copier but not for us. Without dotglob a hidden fragment that
                # overrides `_subdirectory` stays invisible here, the match below
                # still counts 1, and we would trust a payload root Copier never
                # uses. Restore the setting straight after.
                # `shopt -p` exits non-zero when the option is OFF, which under
                # `set -e` would abort the whole run — hence `|| true`.
                saved_dotglob="$(shopt -p dotglob || true)"
                shopt -s dotglob
                # Deliberately unquoted: Copier's include target is a glob, and it
                # resolves against the top-level manifest's directory at every
                # nesting level.
                # shellcheck disable=SC2086
                set -- "$root_dir"/$include_glob
                eval "$saved_dotglob"
                # Count EVERY glob result, not just the readable files. Copier's
                # `Path.glob` yields directories too and its loader then dies trying
                # to read one — so skipping them here could let us parse a manifest
                # Copier rejects outright, and act on a `_subdirectory` it never
                # honours. A non-file match is reason to decline, not to ignore.
                include_matches=0
                include_unreadable=0
                for include_file in "$@"; do
                    [ -e "$include_file" ] || continue
                    include_matches=$((include_matches + 1))
                    if [ ! -f "$include_file" ] || [ ! -r "$include_file" ]; then
                        include_unreadable=1
                    fi
                done
                # Several fragments: whichever sets `_subdirectory` last wins, and
                # shell expansion orders them differently from Python's `Path.glob`.
                # Decline rather than pick.
                if [ "$include_matches" -gt 1 ] || [ "$include_unreadable" -eq 1 ]; then
                    copier_include_unsupported=1
                    continue
                fi
                for include_file in "$@"; do
                    [ -f "$include_file" ] || continue
                    printf -- '---\n'
                    copier_manifest_expanded "$include_file" "$root_dir" "$((depth + 1))"
                    printf -- '\n---\n'
                done
                ;;
            *) printf '%s\n' "$line" ;;
            esac
        done <"$manifest"
    }

    template_payload_dir=""
    copier_manifest=""
    copier_manifest_count=0
    # Mirror Copier's own discovery: it globs `copier.*` and keeps files whose
    # suffix matches /\.ya?ml/ CASE-INSENSITIVELY, raising MultipleConfigFilesError
    # when more than one matches. Looking only for the two lowercase spellings would
    # miss a valid `copier.YAML`, and picking one of two would trust a manifest
    # Copier refuses to read.
    for candidate_manifest in copier.*; do
        [ -f "$candidate_manifest" ] || continue
        case "$candidate_manifest" in
        *.[Yy][Mm][Ll] | *.[Yy][Aa][Mm][Ll]) ;;
        *) continue ;;
        esac
        copier_manifest_count=$((copier_manifest_count + 1))
        [ -n "$copier_manifest" ] || copier_manifest="$candidate_manifest"
    done
    if [ "$copier_manifest_count" -gt 1 ]; then
        # Copier itself rejects a template carrying both manifests, so there is no
        # effective payload root to honour — picking one would exclude a directory
        # on the authority of a file Copier refuses to read.
        echo "WARN: several copier.y[a]ml manifests exist; Copier rejects that as ambiguous," >&2
        echo "      so no payload root is assumed and payload files are read as first-party." >&2
    elif [ -n "$copier_manifest" ]; then
        if have yq; then
            # Let a real YAML parser decide. copier.yml may hold several documents
            # (Copier merges them, later winning) in block or flow syntax, so a
            # textual scan keeps disagreeing with the value Copier actually renders
            # from — and disagreeing here excludes the WRONG directory, silently
            # skipping the Terraform contract for source the repo really owns. The
            # reduce below reproduces Copier's own merge order.
            copier_manifest_merged="$(mktemp "${TMPDIR:-/tmp}/verify-copier-manifest.XXXXXX")"
            copier_manifest_expanded "$copier_manifest" "$(dirname "$copier_manifest")" \
                >"$copier_manifest_merged"
            if [ "$copier_include_invalid" -eq 1 ]; then
                template_payload_dir=""
                echo "WARN: $copier_manifest has an absolute '!include' path, which Copier rejects" >&2
                echo "      as an invalid manifest — no payload root is assumed and payload files" >&2
                echo "      are read as first-party source." >&2
            elif [ "$copier_include_unsupported" -eq 1 ]; then
                template_payload_dir=""
                echo "WARN: $copier_manifest uses an '!include' glob this auditor does not" >&2
                echo "      reproduce exactly (whitespace or '**'), so no payload root is" >&2
                echo "      assumed and payload files are read as first-party source." >&2
            elif copier_payload_tag="$(
                yq ea -r '. as $document ireduce ({}; . * $document) | ._subdirectory | tag' \
                    "$copier_manifest_merged" 2>/dev/null
            )"; then
                # Copier hands a non-string `_subdirectory` to Jinja and rejects the
                # template, so `123` is not a directory named "123" — treating it as
                # one could exclude real source.
                case "$copier_payload_tag" in
                '!!str')
                    # Normalize lexically before comparing: `git ls-files` reports
                    # `template/main.tf`, so a root spelled `././template` or
                    # `template/.` would pass the -d check below and then match no
                    # prefix at all. Drop empty and `.` segments; a `..` segment
                    # cannot be resolved by string comparison, so leave it in place
                    # for the directory guard to reject.
                    template_payload_dir="$(
                        yq ea -r '. as $document ireduce ({}; . * $document) | ._subdirectory' \
                            "$copier_manifest_merged" 2>/dev/null |
                            awk '{
                            count = split($0, segment, "/")
                            normalized = ""
                            for (i = 1; i <= count; i++) {
                                if (segment[i] == "" || segment[i] == ".") {
                                    continue
                                }
                                normalized = (normalized == "" ? segment[i] : normalized "/" segment[i])
                            }
                            print normalized
                        }'
                    )"
                    ;;
                '!!null') template_payload_dir="" ;;
                *)
                    template_payload_dir=""
                    echo "WARN: $copier_manifest declares a non-string _subdirectory ($copier_payload_tag)," >&2
                    echo "      which Copier rejects — no payload root is assumed and payload files" >&2
                    echo "      are read as first-party source." >&2
                    ;;
                esac
            else
                template_payload_dir=""
                echo "WARN: yq could not parse $copier_manifest, so no payload root is assumed" >&2
                echo "      and payload files are read as first-party source. Check the manifest" >&2
                echo "      if this repo is a Copier template." >&2
            fi
            rm -f "$copier_manifest_merged"
        else
            echo "WARN: $copier_manifest exists but yq is not installed, so this repo's Copier" >&2
            echo "      payload root cannot be resolved — payload files will be read as" >&2
            echo "      first-party source. Install yq for accurate capability detection." >&2
        fi
    fi
    capability_files="$repo_files"
    case "$template_payload_dir" in
    "" | "." | "/") ;;
    *'..'*)
        # A `..` segment cannot be compared lexically against the repo-relative
        # paths `git ls-files` reports, so there is no safe prefix to filter on.
        echo "WARN: $copier_manifest declares payload root '$template_payload_dir', which walks" >&2
        echo "      outside the repo layout — nothing is excluded from capability detection." >&2
        ;;
    *'{{'* | *'{%'* | *'[['* | *'[%'*)
        # Copier renders `_subdirectory` from the answers, so a templated value has
        # no single payload root to compare against here. Say so and exclude
        # nothing: over-reporting a capability is the safe direction.
        echo "WARN: copier.yml declares a templated payload root ('$template_payload_dir');" >&2
        echo "      it cannot be resolved without answers, so nothing is excluded from" >&2
        echo "      capability detection — expect payload files to be read as first-party." >&2
        ;;
    *)
        # A payload root that is not a real directory here cannot be what Copier
        # renders from. The delimiter list above only knows the default and harmon
        # spellings, and `_envops` can set any others (`<< payload >>`), so this
        # catches every templated value regardless of delimiters — and a typo too.
        # Without it the exclusion silently matches nothing while announcing that
        # it excluded something.
        if [ ! -d "$template_payload_dir" ]; then
            echo "WARN: $copier_manifest declares payload root '$template_payload_dir' but no such" >&2
            echo "      directory exists here — a value templated with custom Jinja delimiters" >&2
            echo "      (_envops) reads like this, as does a typo. Nothing is excluded from" >&2
            echo "      capability detection; payload files are read as first-party." >&2
        else
            echo "INFO: Copier template repo detected; excluding the '$template_payload_dir/' payload" >&2
            echo "      from capability detection (it belongs to generated repos). CodeQL source" >&2
            echo "      coverage still counts it." >&2
            # Prefix compare rather than a regex, so a payload name needs no escaping.
            capability_files="$(
                printf '%s\n' "$repo_files" |
                    PAYLOAD_DIR="$template_payload_dir" \
                        awk 'index($0, ENVIRON["PAYLOAD_DIR"] "/") != 1'
            )"
        fi
        ;;
    esac
    terraform_sources="$(
        printf '%s\n' "$capability_files" |
            grep -E '\.tf$' |
            grep -vE '(^|/)(\.terraform|node_modules|vendor|dist|build)/' || true
    )"

    # Print the lines of one job's block (everything under `  <job>:` up to the next
    # job header). Used to bind a contract to the job that carries it rather than to
    # the whole workflow file. Inside `jobs:`, EVERY key at exactly two spaces is a
    # job header, whatever trails the colon — a boundary that also insisted on an
    # empty tail would let a header carrying a YAML anchor (`toolchain: &toolchain`)
    # slip through and hand the previous job its sibling's steps, which is the
    # fail-OPEN direction for a provisioning check. Job-level keys sit at four
    # spaces and block scalars must indent past their key, so nothing inside a job
    # can reach two.
    workflow_job_block() {
        awk -v target="$2" '
        BEGIN { in_job = 0 }
        {
            if (!in_job) {
                if ($0 ~ ("^  " target ":([ ]|$)")) {
                    in_job = 1
                }
                next
            }
            if ($0 ~ /^  [A-Za-z0-9_-]+:/ || $0 ~ /^[A-Za-z0-9_-]+:/) {
                exit
            }
            print
        }
    ' "$1"
    }

    # Print the job keys whose own steps run the shared gate (`task check`). The
    # match is anchored on a command CONTEXT — after `run:`, at the start of a
    # run-block line, or after a `&&`/`||`/`;` separator — optionally behind an
    # environment or wrapper prefix (`CI=true task check`, `env FOO=bar task check`).
    # Comments are skipped, so prose mentioning the gate (harmon-infra's
    # claude-implement.yml does) never nominates a job.
    gate_jobs_running_check() {
        awk '
        function flush() {
            if (job != "" && runs_check) {
                print job
            }
            runs_check = 0
        }
        BEGIN {
            in_jobs = 0
            job = ""
            runs_check = 0
            prefix = "(([A-Za-z_][A-Za-z0-9_]*=[^ \t]*|env|command|sudo|nice|time)[ \t]+)*"
            gate = prefix "task[ \t]+check([ \t]|$)"
        }
        {
            line = $0
            if (!in_jobs) {
                if (line ~ /^jobs:[ ]*(#.*)?$/) {
                    in_jobs = 1
                }
                next
            }
            if (line ~ /^[A-Za-z0-9_-]+:/) {
                flush()
                in_jobs = 0
                next
            }
            if (line ~ /^  [A-Za-z0-9_-]+:([ ]|$)/) {
                flush()
                job = line
                sub(/^  /, "", job)
                sub(/:.*$/, "", job)
                next
            }
            if (line ~ /^[[:space:]]*#/) {
                next
            }
            if (line ~ ("run:[ \t]*" gate) ||
                line ~ ("^[ \t]*" gate) ||
                line ~ ("(&&|\\|\\||;)[ \t]*" gate)) {
                runs_check = 1
            }
        }
        END { flush() }
    ' "$1"
    }

    provider_lock_init_modes_are_safe() {
        local helper="$1"
        local probe fake_terraform check_root update_root result

        probe="$(mktemp -d "${TMPDIR:-/tmp}/verify-provider-lock-init.XXXXXX")" || return 1
        fake_terraform="$probe/terraform"
        check_root="$probe/check"
        update_root="$probe/update"
        result=0

        cat >"$fake_terraform" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
-chdir=*) ;;
*) exit 2 ;;
esac
shift

case "${1:-}" in
init)
    shift
    upgrade=false
    for arg in "$@"; do
        if [ "$arg" = -upgrade ]; then
            upgrade=true
        fi
    done
    case "${EXPECT_INIT_UPGRADE:-}:$upgrade" in
    false:false | true:true) ;;
    *) exit 90 ;;
    esac
    ;;
providers)
    shift
    [ "${1:-}" = lock ] || exit 2
    ;;
*) exit 2 ;;
esac
EOF
        chmod +x "$fake_terraform"
        mkdir "$check_root" "$update_root"
        printf '%s\n' 'terraform {}' >"$check_root/main.tf"
        printf '%s\n' 'terraform {}' >"$update_root/main.tf"

        if ! EXPECT_INIT_UPGRADE=false TERRAFORM_BIN="$fake_terraform" \
            "$helper" check "$check_root" >/dev/null 2>&1; then
            result=1
        fi
        if ! EXPECT_INIT_UPGRADE=true TERRAFORM_BIN="$fake_terraform" \
            "$helper" update "$update_root" >/dev/null 2>&1; then
            result=1
        fi

        rm -rf "$probe"
        [ "$result" -eq 0 ]
    }

    has_terraform=false
    case "$include_terraform_answer" in
    true | yes)
        has_terraform=true
        ;;
    false | no | "") ;;
    *)
        err "invalid include_terraform value in .copier-answers.yml: $include_terraform_answer"
        ;;
    esac
    if [ -n "$terraform_sources" ]; then
        has_terraform=true
    fi

    if [ "$has_terraform" = true ]; then
        provider_lock_helper="scripts/terraform-provider-locks.sh"
        if [ ! -f "$provider_lock_helper" ]; then
            err "Terraform is present but $provider_lock_helper is missing"
        else
            if [ ! -x "$provider_lock_helper" ]; then
                err "$provider_lock_helper must be executable"
            fi
            provider_lock_program="$(sed -E 's/[[:space:]]*#.*$//' "$provider_lock_helper")"
            for lock_contract in \
                'providers lock' \
                '-platform=darwin_arm64' \
                '-platform=linux_amd64'; do
                if ! grep -qF -- "$lock_contract" <<<"$provider_lock_program"; then
                    err "$provider_lock_helper does not establish '$lock_contract'"
                fi
            done
            if [ -x "$provider_lock_helper" ] &&
                ! provider_lock_init_modes_are_safe "$provider_lock_helper"; then
                err "$provider_lock_helper must pass -upgrade to init only in update mode"
            fi
        fi

        provider_lock_regression="scripts/test-terraform-provider-locks.sh"
        if [ ! -f "$provider_lock_regression" ]; then
            err "Terraform is present but $provider_lock_regression is missing"
        elif [ ! -x "$provider_lock_regression" ]; then
            err "$provider_lock_regression must be executable"
        elif ! "$provider_lock_regression" >/dev/null 2>&1; then
            err "$provider_lock_regression failed its hermetic lock-process checks"
        fi

        if have task && { [ -f Taskfile.yml ] || [ -f Taskfile.yaml ]; }; then
            terraform_tasklist="$(task --color=false --list-all 2>/dev/null || true)"
            for terraform_task in lint:terraform terraform:providers:lock; do
                if ! grep -qE "^[* ]*${terraform_task}:([[:space:]]|\$)" \
                    <<<"$terraform_tasklist"; then
                    err "Terraform Taskfile contract is missing target: $terraform_task"
                fi
            done

            terraform_lint_dry="$(task --color=false --dry lint:terraform 2>&1 || true)"
            terraform_check_dry="$(task --color=false --dry check 2>&1 || true)"
            terraform_lock_dry="$(task --color=false --dry terraform:providers:lock 2>&1 || true)"

            for dry_contract in \
                'terraform fmt -check' \
                'tflint --recursive' \
                'checkov==' \
                'checkov -d'; do
                if ! grep -qF -- "$dry_contract" <<<"$terraform_lint_dry"; then
                    err "task lint:terraform does not reach '$dry_contract'"
                fi
                if ! grep -qF -- "$dry_contract" <<<"$terraform_check_dry"; then
                    err "task check does not reach Terraform contract '$dry_contract'"
                fi
            done
            if ! grep -qE 'terraform-provider-locks\.sh[[:space:]]+check[[:space:]]+[^[:space:]]' \
                <<<"$terraform_lint_dry"; then
                err "task lint:terraform does not reach the provider-lock check helper"
            fi
            if ! grep -qE 'terraform-provider-locks\.sh[[:space:]]+check[[:space:]]+[^[:space:]]' \
                <<<"$terraform_check_dry"; then
                err "task check does not reach the Terraform provider-lock check helper"
            fi
            if ! grep -qE 'uvx .*--from .*checkov==' <<<"$terraform_lint_dry"; then
                err "task lint:terraform must run pinned Checkov through uvx --from"
            fi
            if ! grep -qE 'terraform-provider-locks\.sh[[:space:]]+update[[:space:]]+[^[:space:]]' \
                <<<"$terraform_lock_dry"; then
                err "task terraform:providers:lock does not reach the explicit lock update helper"
            fi
        else
            echo "WARN: task is unavailable; Terraform lint/lock task reachability needs manual audit." >&2
        fi

        if [ ! -f Brewfile ]; then
            err "Terraform is present but Brewfile is missing its local tool contract"
        else
            for formula in terraform tflint uv; do
                if ! grep -qE "^[[:space:]]*brew[[:space:]]+['\"]${formula}['\"]" Brewfile; then
                    err "Terraform local lint contract is missing brew formula: $formula"
                fi
            done
        fi

        # The toolchain must be reachable from the JOB that actually runs the shared
        # gate (`task check`) — a setup action in a sibling job installs nothing on
        # the gate job's runner. Split repos provision it in the gate job directly
        # (harmon-infra's validate.yml gate for `task check`), while freshly
        # rendered repos provision it through a local composite action that job invokes
        # (.github/actions/setup). So each gate job is satisfied by its OWN steps
        # plus the composite actions IT uses; a dead workflow — or a live but
        # unrelated job — carrying the setup actions cannot vouch for it.
        gate_jobs_found=false
        for workflow_file in .github/workflows/*.y*ml; do
            [ -f "$workflow_file" ] || continue
            while IFS= read -r gate_job; do
                [ -n "$gate_job" ] || continue
                gate_jobs_found=true
                gate_job_block="$(workflow_job_block "$workflow_file" "$gate_job")"
                # The job's own steps, plus every local composite action it uses.
                gate_provision_text="$gate_job_block"
                while IFS= read -r composite_ref; do
                    [ -n "$composite_ref" ] || continue
                    for composite_file in "$composite_ref"/action.yml "$composite_ref"/action.yaml; do
                        [ -f "$composite_file" ] || continue
                        gate_provision_text="$gate_provision_text
$(cat "$composite_file")"
                    done
                done <<<"$(
                    printf '%s\n' "$gate_job_block" |
                        sed -n -E 's|^[[:space:]]*-?[[:space:]]*uses:[[:space:]]*(\./\.github/actions/[A-Za-z0-9_./-]+).*|\1|p'
                )"
                for setup_action in \
                    'hashicorp/setup-terraform@' \
                    'terraform-linters/setup-tflint@' \
                    'astral-sh/setup-uv@'; do
                    if ! grep -qE "^[[:space:]]*-?[[:space:]]*uses:[[:space:]]+${setup_action}" <<<"$gate_provision_text"; then
                        err "$workflow_file job '$gate_job' runs 'task check' but neither it nor the composite actions it uses provisions Terraform lint dependency: $setup_action"
                    fi
                done
            done <<<"$(gate_jobs_running_check "$workflow_file")"
        done
        if [ "$gate_jobs_found" = false ]; then
            err "Terraform is present but no CI workflow runs 'task check' to reach its lint contract"
        fi
    fi

    # ── 3e. Build/devcontainer aggregate result contracts ──────────────
    # Recognize the shipped aggregate dialect, not arbitrary shell/YAML. Bind result
    # variables before inspecting assertions, and count only arguments actually
    # checked. Fork classification comes from the asserted value; trusted skips
    # require a predicate, never a success-or-skipped tolerance.
    # On success, print only leaves asserted skipped at the fork boundary.
    native_docs_helper_is_safe() {
        # The source helper's docs-only exception was reviewed at devkit
        # ef4e672792f794ba3816868e1425e87ebcf44375. Pin its implementation,
        # not a target-provided claim that arbitrary skipped jobs are safe.
        # Other helper versions still owe the ordinary strict result contract.
        python3 -I - scripts/verify-ci-results.sh <<'PY_DOCS_HELPER'
import hashlib
from pathlib import Path
import sys

try:
    digest = hashlib.sha256(Path(sys.argv[1]).read_bytes()).hexdigest()
except OSError:
    sys.exit(1)
sys.exit(0 if digest == '242240e0781d53731cb7b51e10edee7f76a347d949d330c396a62bc7907ef5e2' else 1)
PY_DOCS_HELPER
    }

    native_docs_leaf_condition() {
        cat <<'DOCS_CONDITION'
!cancelled() && (github.event_name != 'pull_request' || (github.event.pull_request.head.repo.full_name == github.repository && (needs.changes.result != 'success' || needs.changes.outputs.docs_only != 'true')))
DOCS_CONDITION
    }

    aggregate_job_contract_is_safe() {
        local workflow="$1"
        local aggregate_job="$2"
        local docs_helper_ok=0
        if native_docs_helper_is_safe; then docs_helper_ok=1; fi

        awk -v target="$aggregate_job" -v docs_helper_ok="$docs_helper_ok" \
            -v docs_condition="$(native_docs_leaf_condition)" '
        function trim(value) {
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            return value
        }
        function unquote(value) {
            if ((substr(value, 1, 1) == q && substr(value, length(value), 1) == q) ||
                (substr(value, 1, 1) == "\"" && substr(value, length(value), 1) == "\"")) {
                return substr(value, 2, length(value) - 2)
            }
            return value
        }
        function condition(value) {
            value = trim(value)
            sub(/^\$\{\{[ ]*/, "", value)
            sub(/[ ]*\}\}$/, "", value)
            gsub(/[[:space:]]+/, " ", value)
            return trim(value)
        }
        function env_expression(value) {
            value = unquote(trim(value))
            # Unlike if:, env values are literals without expression delimiters.
            if (value !~ /^\$\{\{.*\}\}$/) return ""
            return condition(value)
        }
        # Four fixed template paths: unchanged/non-merge, unchanged/merge,
        # changed/non-merge, changed/merge. These are a structural contract,
        # not an evaluator for arbitrary Actions expressions.
        function trusted_paths(value, suffix) {
            if (value == trusted_test) return "1111"
            if (substr(value, 1, length(trusted_test) + 4) != trusted_test " && ") return ""
            suffix = substr(value, length(trusted_test) + 5)
            if (suffix == nonmerge_test) return "1010"
            if (suffix == merge_test) return "0101"
            if (changed_source == "" || ("CHANGED" in step_env)) return ""
            if (suffix == unchanged_test) return "1100"
            if (suffix == changed_test) return "0011"
            if (suffix == changed_test " && " nonmerge_test) return "0010"
            if (suffix == changed_test " && " merge_test) return "0001"
            return ""
        }
        function leaf_paths(ref, job, value, changed) {
            job = ref
            sub(/^needs\./, "", job)
            sub(/\.result$/, "", job)
            if (!(job in job_exists)) return ""
            value = condition(job_if[job])
            if (value == "" || value == "true" || value == same_repo_test) return "1111"
            # The pinned helper and exact source bindings prove a separate
            # docs-only PR case: only this leaf may skip, only after successful
            # classification. Everywhere else it owes success as usual. Its
            # exact job condition is the other half of that same predicate.
            if (job == "devcontainer-permissions" && value == docs_condition && docs_helper_ok) {
                docs_leaf = 1
                return "1111"
            }
            if (value == merge_test) return "0101"
            if (value == nonmerge_test " && (" same_repo_test ")") return "1010"
            if (changed_source == "") return ""
            changed = changed_source " == " q "true" q
            if (value == changed " && (" same_repo_test ")") return "0011"
            if (value == changed " && " merge_test) return "0001"
            if (value == changed " && " nonmerge_test " && (" same_repo_test ")") return "0010"
            return ""
        }
        function record_expectation(ref, value, paths, expected, path, actual) {
            paths = leaf_paths(ref)
            value = unquote(trim(value))
            if (paths == "") { unsafe = 1; return }
            if (value != "success" && value != "skipped") {
                # The expression form is bound to a leaf whose own condition
                # has this exact event term, never merely to a plausible name.
                if (env_expression(value) != nonmerge_test " && " q "success" q " || " q "skipped" q ||
                    (paths != "1010" && paths != "0010")) { unsafe = 1; return }
            }
            for (path = 1; path <= 4; path++) {
                if (substr(step_paths, path, 1) != "1") continue
                expected = value
                if (expected != "success" && expected != "skipped") {
                    expected = (path == 1 || path == 3) ? "success" : "skipped"
                }
                actual = substr(paths, path, 1) == "1" ? "success" : "skipped"
                if (expected != actual) unsafe = 1
                trusted_refs[ref, path] = 1
            }
        }
        function bind_result(line, name, ref) {
            if (line !~ /^[ ]*[A-Za-z_][A-Za-z0-9_]*:/) return
            name = trim(substr(line, 1, index(line, ":") - 1))
            # A step override shadows a job binding even when its value is not
            # a result expression. Never certify a constant as the real result.
            if (in_step) {
                step_env[name] = ""
                if (name == "IS_FORK" || name == "CHANGED") unsafe = 1
            } else job_env[name] = ""
            if (line !~ /^[ ]*[A-Za-z_][A-Za-z0-9_]*:[ ]*\$\{\{ needs\.[A-Za-z0-9_-]+\.result \}\}[ ]*$/) return
            match(line, /needs\.[A-Za-z0-9_-]+\.result/)
            ref = substr(line, RSTART, RLENGTH)
            if (in_step) step_env[name] = ref
            else job_env[name] = ref
            all_refs[ref] = 1
        }
        function bind_docs(line, name, value) {
            if (line !~ /^(      |          )(CI_EVENT_NAME|CHANGES_RESULT|DOCS_ONLY|DOCS_ONLY_JOBS):/) return
            name = trim(substr(line, 1, index(line, ":") - 1))
            value = trim(substr(line, index(line, ":") + 1))
            if (name == "DOCS_ONLY" || name == "DOCS_ONLY_JOBS") docs_seen = 1
            if (in_step) {
                if (name == "DOCS_ONLY_JOBS") step_docs_jobs = unquote(value)
                else docs_override = 1
            } else {
                if (name == "CI_EVENT_NAME") docs_event = env_expression(value)
                if (name == "DOCS_ONLY") docs_source = env_expression(value)
                if (name == "DOCS_ONLY_JOBS") docs_job_override = 1
            }
        }
        function resolve(value, name) {
            value = unquote(trim(value))
            if (value ~ /^\$\{\{ needs\.[A-Za-z0-9_-]+\.result \}\}$/) {
                sub(/^\$\{\{ /, "", value)
                sub(/ \}\}$/, "", value)
                all_refs[value] = 1
                return value
            }
            if (value !~ /^\$\{?[A-Za-z_][A-Za-z0-9_]*\}?$/) return ""
            name = value
            gsub(/[${}]/, "", name)
            return (name in step_env) ? step_env[name] : job_env[name]
        }
        function fork_assert(value, expected, ref) {
            ref = resolve(value)
            if (ref == "") { unsafe = 1; return }
            if ((ref in fork_refs) && fork_refs[ref] != expected) unsafe = 1
            fork_refs[ref] = expected
        }
        function boundary_line(line, token, value, expected) {
            # Supported inline function used by current renders. Its definition
            # must reject unequal results and propagate a nonzero exit below.
            if (line ~ /^check_skipped [A-Za-z0-9_-]+ /) {
                sub(/^check_skipped [A-Za-z0-9_-]+ /, "", line)
                if (!skipped_function) unsafe = 1
                fork_assert(line, "skipped")
            }
            # Earlier renders use direct shell comparisons (including a leaf
            # which deliberately runs on forks and is asserted success).
            while (match(line, /"\$\{?[A-Za-z_][A-Za-z0-9_]*\}?" != "(success|skipped)"/)) {
                token = substr(line, RSTART, RLENGTH)
                value = substr(token, 1, index(token, " != ") - 1)
                expected = unquote(substr(token, index(token, " != ") + 4))
                fork_assert(value, expected)
                line = substr(line, RSTART + RLENGTH)
            }
        }
        function helper_call(line, expected, arg, value, ref, count, name, job, key) {
            expected = step_expected
            if (line ~ /^EXPECTED_RESULT=/) {
                arg = substr(line, 1, index(line, " ") - 1)
                expected = substr(arg, length("EXPECTED_RESULT=") + 1)
                line = trim(substr(line, length(arg) + 1))
            }
            if (line !~ /^\.\/scripts\/verify-ci-results\.sh[ ]+/) { unsafe = 1; return }
            if (!trusted || !safe_checkout) unsafe = 1
            if (docs_seen) {
                if (!docs_helper_ok || docs_event != "github.event_name" ||
                    docs_source != "needs.changes.outputs.docs_only" ||
                    job_env["CHANGES_RESULT"] != "needs.changes.result" ||
                    step_docs_jobs != "devcontainer-permissions" ||
                    unquote(expected) != "success" || docs_override || docs_job_override) unsafe = 1
                docs_helper = 1
            }
            sub(/^\.\/scripts\/verify-ci-results\.sh[ ]+/, "", line)
            count = 0
            for (key in helper_names) delete helper_names[key]
            # Only quoted name=result arguments are accepted, with no shell
            # operators or ignored trailing words that could mask failure.
            while (match(line, /^"[A-Za-z0-9_-]+=\$[^";`]+"/)) {
                arg = substr(line, RSTART, RLENGTH)
                value = substr(arg, index(arg, "=") + 1)
                sub(/"$/, "", value)
                ref = resolve(value)
                if (ref == "") unsafe = 1
                else {
                    if (docs_seen) {
                        # The helper applies its exception by argument NAME.
                        # Binding only values would let an attacker repeat the
                        # eligible label with a different required jobs result.
                        name = substr(arg, 2, index(arg, "=") - 2)
                        job = ref
                        sub(/^needs\./, "", job)
                        sub(/\.result$/, "", job)
                        if (name != job || helper_names[name]++) unsafe = 1
                    }
                    record_expectation(ref, expected)
                }
                count++
                line = trim(substr(line, RLENGTH + 1))
            }
            if (!count || line != "") unsafe = 1
            safe_helper = 1
        }
        function reset_step(key) {
            for (key in step_env) delete step_env[key]
            for (key in lines) delete lines[key]
            in_step = 0
            nlines = 0
            step_if = step_expected = step_docs_jobs = ""
            boundary = checkout = uses_any = 0
        }
        function finish_step(i, line, run, command, prefix, fork, has_exit, message, function_count, function_body, in_function, helper_step) {
            if (!in_step) return
            step_paths = trusted_paths(step_if)
            trusted = step_paths != ""
            fork = step_if == "env.IS_FORK == " q "true" q
            if (checkout) {
                if (step_paths != "1111" || !safe_boundary) unsafe = 1
                else safe_checkout = 1
            }
            skipped_function = 0
            for (i = 1; i <= nlines; i++) {
                if (index(lines[i], "verify-ci-results.sh")) helper_step = 1
                line = trim(lines[i])
                gsub(/[[:space:]]+/, " ", line)
                if (line ~ /check_skipped/ && line !~ /^check_skipped [A-Za-z0-9_-]+ /) {
                    function_count++
                    in_function = 1
                }
                if (in_function) {
                    function_body = function_body line "\n"
                    if (line == "}") in_function = 0
                }
                if (trim(lines[i]) == "exit 1") has_exit = 1
                if (index(lines[i], "Untrusted fork trust boundary enforced:")) message = 1
            }
            # Certify the entire template function, never independent tokens
            # that an early return or a second definition could make inert.
            skipped_function = function_count == 1 && function_body == canonical_skipped
            if (function_count && !skipped_function) {
                print "aggregate check_skipped must match the canonical template body exactly (one definition)" > "/dev/stderr"
                unsafe = 1
            }
            run = 0
            command = ""
            for (i = 1; i <= nlines; i++) {
                line = lines[i]
                if (line ~ /^        run:/ || line ~ /^      - run:/) {
                    sub(/^.*run:[ ]*/, "", line)
                    run = 1
                    if (line == "|" || line == "|-") continue
                    if (line ~ /^[|>]/) { unsafe = 1; continue }
                } else if (run && line !~ /^          /) run = 0
                if (!run) continue
                line = trim(line)
                if (line ~ /^#/) continue
                if (boundary) {
                    if (line ~ /scripts\// || line ~ /^(\.\/|bash |sh )/) unsafe = 1
                    boundary_line(line)
                }
                command = command line
                if (sub(/\\$/, "", command)) continue
                if (index(command, "verify-ci-results.sh")) helper_call(command)
                else if (helper_step && command != "" && command !~ /^echo "[^$`"]*"$/) {
                    # Multiline support must not count a call hidden behind
                    # shell control flow, or one run after disabling errexit.
                    unsafe = 1
                }
                command = ""
            }
            if (command != "") unsafe = 1
            if (boundary) {
                if (!fork || uses_any || !has_exit || !message) unsafe = 1
                else safe_boundary = 1
            }
            reset_step()
        }
        BEGIN {
            q = sprintf("%c", 39)
            canonical_skipped = "check_skipped() {\n" \
                "if [ \"$2\" != \"skipped\" ]; then\n" \
                "echo \"Job $1 result: $2 (expected skipped for an untrusted fork)\"\n" \
                "fail=1\nfi\n}\n"
            fork_test = "github.event_name == " q "pull_request" q " && github.event.pull_request.head.repo.full_name != github.repository"
            trusted_test = "env.IS_FORK != " q "true" q
            same_repo_test = "github.event_name != " q "pull_request" q " || github.event.pull_request.head.repo.full_name == github.repository"
            merge_test = "github.event_name == " q "merge_group" q
            nonmerge_test = "github.event_name != " q "merge_group" q
            unchanged_test = "env.CHANGED == " q "false" q
            changed_test = "env.CHANGED != " q "false" q
            reset_step()
        }
        # First pass: collect only job-level conditions, including folded if:
        # text. Reading all jobs first also supports leaves after the aggregate.
        NR == FNR {
            line = $0
            if (line ~ /^[[:space:]]*#/) next
            if (line ~ /^[A-Za-z0-9_-]+:/) source_job = ""
            if (line ~ /^  [A-Za-z0-9_-]+:[ ]*(#.*)?$/) {
                source_job = $1
                sub(/:$/, "", source_job)
                job_exists[source_job] = 1
                collecting_if = 0
            }
            if (source_job == "" && line ~ /shell:/) {
                sub(/^.*shell:[ ]*/, "", line)
                if (unquote(trim(line)) != "bash") unsafe = 1
            }
            if (source_job != "" && line ~ /^    if:/) {
                sub(/^    if:[ ]*/, "", line)
                if (line == ">-" || line == "|") line = ""
                job_if[source_job] = line
                collecting_if = 1
            } else if (collecting_if && line ~ /^      /) {
                job_if[source_job] = job_if[source_job] " " trim(line)
            } else collecting_if = 0
            next
        }
        {
            line = $0
            if (!in_job) {
                if (line ~ ("^  " target ":[ ]*(#.*)?$")) in_job = found_job = 1
                next
            }
            if (line ~ /^  [A-Za-z0-9_-]+:[ ]*(#.*)?$/) {
                finish_step()
                in_job = 0
                next
            }
            if (line ~ /^[[:space:]]*#/) next
            # No YAML indirection is resolved by this checker. A result binding
            # must be the value Actions sees, not a default hidden by an alias.
            if (line ~ /(^|[[:space:]:,{]|\[)[&*][A-Za-z0-9_-]+/ || index(line, "<<:")) unsafe = 1
            if (line ~ /^[ ]*(- )?shell:/) {
                shell_value = line
                sub(/^.*shell:[ ]*/, "", shell_value)
                if (unquote(trim(shell_value)) != "bash") unsafe = 1
            }
            if (!in_step && line ~ /^    defaults:[ ]*[^ ]/) unsafe = 1
            if (!in_step && line ~ /^      run:[ ]*[^ ]/) unsafe = 1
            if (line ~ /^      CHANGED:/) {
                changed_source = env_expression(substr(line, index(line, ":") + 1))
                if (changed_source !~ /^needs\.[A-Za-z0-9_-]+\.outputs\.changed$/) unsafe = 1
            }
            if (line ~ /^    if:[ ]*always\(\)[ ]*$/) always_job = 1
            if (line ~ /^      IS_FORK:/ &&
                env_expression(substr(line, index(line, ":") + 1)) == fork_test) fork_expression = 1
            if (in_needs && line ~ /^      - [A-Za-z0-9_-]+[ ]*$/) {
                dependency_name = trim(substr(line, 9))
                all_refs["needs." dependency_name ".result"] = 1
                next
            }
            in_needs = 0
            if (line ~ /^    needs:/) {
                dependencies = line
                sub(/^    needs:[ ]*/, "", dependencies)
                if (dependencies == "") { in_needs = 1; next }
                gsub(/[\[\],]/, " ", dependencies)
                dependency_count = split(trim(dependencies), dependency, /[ ]+/)
                for (d = 1; d <= dependency_count; d++) {
                    if (dependency[d] !~ /^[A-Za-z0-9_-]+$/) unsafe = 1
                    else all_refs["needs." dependency[d] ".result"] = 1
                }
            }
            if (line ~ /^      - /) { finish_step(); in_step = 1 }
            bind_docs(line)
            bind_result(line)
            if (!in_step) next
            lines[++nlines] = line
            if (line ~ /name:/ && index(line, "untrusted-fork boundary")) boundary = 1
            if (line ~ /^        if:/ || line ~ /^      - if:/) {
                sub(/^.*if:[ ]*/, "", line)
                step_if = condition(line)
            }
            if (line ~ /uses:/) uses_any = 1
            if (line ~ ("uses:[ ]*[\"" q "]?actions/checkout@")) checkout = 1
            if (line ~ /^          EXPECTED_RESULT:/) {
                sub(/^.*EXPECTED_RESULT:[ ]*/, "", line)
                step_expected = line
            }
        }
        END {
            finish_step()
            if ((docs_seen && (!docs_leaf || !docs_helper)) || (docs_leaf && !docs_seen)) unsafe = 1
            count = 0
            for (key in all_refs) {
                count++
                if (!(key in fork_refs)) unsafe = 1
                for (path = 1; path <= 4; path++) {
                    if (!((key SUBSEP path) in trusted_refs)) unsafe = 1
                }
            }
            if (!found_job || !always_job || !fork_expression || !safe_boundary ||
                !safe_checkout || !safe_helper || unsafe || !count) exit 1
            for (key in fork_refs) {
                if (fork_refs[key] == "skipped") {
                    sub(/^needs\./, "", key)
                    sub(/\.result$/, "", key)
                    print key
                }
            }
        }
    ' "$workflow" "$workflow"
    }

    workflow_job_has_fork_guard() {
        local workflow="$1"
        local leaf_job="$2"
        local docs_helper_ok=0
        if native_docs_helper_is_safe; then docs_helper_ok=1; fi

        awk -v target="$leaf_job" -v docs_helper_ok="$docs_helper_ok" \
            -v docs_condition="$(native_docs_leaf_condition)" '
        BEGIN { q = sprintf("%c", 39) }
        {
            line = $0
            if (!in_job) {
                if (line ~ ("^  " target ":[ ]*(#.*)?$")) in_job = found = 1
                next
            }
            if (line ~ /^  [A-Za-z0-9_-]+:[ ]*(#.*)?$/) exit
            if (line ~ /^[[:space:]]*#/) next
            # Only the JOB condition suppresses a leaf. Comments and step-level
            # guards cannot prove that the job itself is skipped on fork PRs.
            if (line ~ /^    if:/) {
                sub(/^    if:[ ]*/, "", line)
                if (line == ">-" || line == "|") line = ""
                collecting = 1
            } else if (!collecting || line !~ /^      /) {
                collecting = 0
                next
            }
            expression = expression " " line
        }
        END {
            gsub(/[[:space:]]+/, " ", expression)
            sub(/^ /, "", expression)
            sub(/ $/, "", expression)
            sub(/^\$\{\{ */, "", expression)
            sub(/ *\}\}$/, "", expression)
            same_repo_test = "github.event_name != " q "pull_request" q " || github.event.pull_request.head.repo.full_name == github.repository"
            merge_test = "github.event_name == " q "merge_group" q
            nonmerge_test = "github.event_name != " q "merge_group" q
            # Whole expressions only: a positive-looking comparison inside a
            # negation or another grouping is not a fork exclusion.
            same_repo = expression == same_repo_test
            if (target == "devcontainer-permissions" && docs_helper_ok && expression == docs_condition) same_repo = 1
            merge_only = expression == merge_test
            changed = "needs\\.[A-Za-z0-9_-]+\\.outputs\\.changed == " q "true" q
            suffix = " && " merge_test
            if (length(expression) > length(suffix) &&
                substr(expression, length(expression) - length(suffix) + 1) == suffix &&
                substr(expression, 1, length(expression) - length(suffix)) ~ ("^" changed "$")) merge_only = 1
            suffix = " && " nonmerge_test " && (" same_repo_test ")"
            if (length(expression) > length(suffix) &&
                substr(expression, length(expression) - length(suffix) + 1) == suffix &&
                substr(expression, 1, length(expression) - length(suffix)) ~ ("^" changed "$")) same_repo = 1
            exit(found && (same_repo || merge_only) ? 0 : 1)
        }
    ' "$workflow"
    }

    required_results_helper="scripts/verify-ci-results.sh"
    # The aggregate job is discovered, not hardcoded: split-workflow repos name
    # their rollups per workflow (`build-verify`, `validate-verify`, …) instead of
    # the template's `verify`. The job that runs the trusted-results helper IS the
    # trusted aggregate for that workflow.
    find_aggregate_job() {
        # Only 2-space keys inside the jobs: block are job headers — the same
        # indent appears under on:/permissions:, and a paths: trigger can name
        # verify-ci-results.sh without being an aggregate job.
        awk '
        /^jobs:[ ]*(#.*)?$/ {
            in_jobs = 1
            next
        }
        in_jobs && /^[A-Za-z0-9_-]+:/ {
            in_jobs = 0
        }
        in_jobs && /^  [A-Za-z0-9_-]+:[ ]*(#.*)?$/ {
            job = $1
            sub(/:$/, "", job)
        }
        in_jobs && /verify-ci-results\.sh/ && job != "" {
            print job
            exit
        }
    ' "$1"
    }
    aggregate_workflows=""
    for aggregate_workflow in \
        .github/workflows/build.yml .github/workflows/build.yaml \
        .github/workflows/devcontainer-build.yml .github/workflows/devcontainer-build.yaml; do
        [ -f "$aggregate_workflow" ] || continue
        aggregate_job="$(find_aggregate_job "$aggregate_workflow")"
        if [ -z "$aggregate_job" ]; then
            err "$aggregate_workflow has no job running $required_results_helper — the trusted aggregate is missing"
            continue
        fi
        aggregate_workflows="${aggregate_workflows}${aggregate_workflow}:${aggregate_job}
"
    done

    if [ -n "$aggregate_workflows" ]; then
        if [ ! -f "$required_results_helper" ]; then
            err "aggregate workflows exist but $required_results_helper is missing"
        elif [ ! -x "$required_results_helper" ]; then
            err "$required_results_helper must be executable because trusted aggregates run it directly"
        else
            required_results_contract_ok=true
            if ! EXPECTED_RESULT=success "$required_results_helper" \
                lint=success security=success >/dev/null 2>&1; then
                required_results_contract_ok=false
            fi
            if ! EXPECTED_RESULT=skipped "$required_results_helper" \
                lint=skipped security=skipped >/dev/null 2>&1; then
                required_results_contract_ok=false
            fi
            for rejected_contract in \
                'success lint=success security=skipped' \
                'skipped lint=skipped security=success' \
                'success lint=success security=failure' \
                'success lint=success security=cancelled' \
                'success lint=success security=unknown'; do
                rejected_expected="${rejected_contract%% *}"
                rejected_pairs="${rejected_contract#* }"
                # Intentional word splitting: each fixture token is one name=result pair.
                # shellcheck disable=SC2086
                if EXPECTED_RESULT="$rejected_expected" "$required_results_helper" \
                    $rejected_pairs >/dev/null 2>&1; then
                    required_results_contract_ok=false
                fi
            done
            if [ "$required_results_contract_ok" != true ]; then
                err "$required_results_helper does not enforce one exact expected result for every leaf"
            fi
        fi

        while IFS=: read -r aggregate_workflow aggregate_job; do
            [ -n "$aggregate_workflow" ] || continue
            if ! aggregate_leaves="$(aggregate_job_contract_is_safe "$aggregate_workflow" "$aggregate_job")"; then
                err "$aggregate_workflow job '$aggregate_job' must enforce exact fork-skipped/trusted-success results without fork checkout or repository code"
                continue
            fi
            for aggregate_leaf in $aggregate_leaves; do
                if ! workflow_job_has_fork_guard "$aggregate_workflow" "$aggregate_leaf"; then
                    err "$aggregate_workflow leaf '$aggregate_leaf' is aggregated as fork-skipped but lacks the same-repository PR guard"
                fi
            done
        done <<<"$aggregate_workflows"
    fi

    # The shipped ruleset has an exact answer-derived required-check set.
    use_codeql_answer=""
    if [ -f .copier-answers.yml ]; then
        use_codeql_answer="$(
            sed -n -E 's/^[[:space:]]*use_codeql:[[:space:]]*([^#[:space:]]+).*$/\1/p' .copier-answers.yml |
                tail -n 1 | tr '[:upper:]' '[:lower:]' | tr -d "\"'"
        )"
    fi

    codeql_required=false
    case "$use_codeql_answer" in
    true | yes)
        codeql_required=true
        ;;
    esac

    ruleset_file=".github/Branch Protection Ruleset - Protect Main.json"
    if [ -f "$ruleset_file" ]; then
        ruleset_contexts="$(
            sed -n -E 's/.*"context"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' \
                "$ruleset_file" | sort -u
        )"
        has_ruleset_context() {
            grep -qxF "$1" <<<"$ruleset_contexts"
        }
        # Match a workflow `branches:` pattern. GitHub's Actions filter patterns are
        # NOT shell globs, and every difference points at accepting a filter that
        # never actually runs:
        #   *   any characters EXCEPT `/`   (a shell `*` crosses `/`)
        #   **  any characters including `/`
        #   ?   zero or one of the PRECEDING character   (not "any one character")
        #   +   one or more of the preceding character
        # Translate to an anchored ERE rather than matching with `case`, whose `*`
        # would happily cross `/` and accept `releases/*` for `releases/1/2`.
        # Remaining regex metacharacters are escaped to literals, so a `[abc]`
        # character class (legal but unheard of in a branch filter) simply fails to
        # match — closed. The pattern crosses into awk through the environment, not
        # `-v`: `-v` processes escape sequences in the value, so a pattern's `\+`
        # would arrive as a bare `+` and be read back as a quantifier.
        branch_pattern_matches() {
            BRANCH_PATTERN="$1" BRANCH_NAME="$2" awk '
            BEGIN {
                pattern = ENVIRON["BRANCH_PATTERN"]
                branch = ENVIRON["BRANCH_NAME"]
                expr = "^"
                count = length(pattern)
                for (i = 1; i <= count; i++) {
                    char = substr(pattern, i, 1)
                    if (char == "\\") {
                        # GitHub escapes a literal special character with a
                        # backslash (`release/v1\+`); carry it through as a
                        # literal instead of reading the quantifier.
                        i++
                        escaped = substr(pattern, i, 1)
                        if (escaped != "") {
                            if (index("\\^$.[]|(){}*+?", escaped) > 0) {
                                expr = expr "\\" escaped
                            } else {
                                expr = expr escaped
                            }
                        }
                        continue
                    }
                    if (char == "*") {
                        if (substr(pattern, i + 1, 1) == "*") {
                            expr = expr ".*"
                            i++
                        } else {
                            expr = expr "[^/]*"
                        }
                    } else if (char == "?" || char == "+") {
                        # ERE quantifiers bind to the preceding atom, which is
                        # exactly what these two mean here.
                        expr = expr char
                    } else if (index("\\^$.[]|(){}", char) > 0) {
                        expr = expr "\\" char
                    } else {
                        expr = expr char
                    }
                }
                exit(branch ~ (expr "$") ? 0 : 1)
            }
        '
        }

        # The refs the ruleset protects — the branches a required context must be
        # able to report on. Read `ref_name.include` specifically, not every
        # `refs/heads/…` in the file: `exclude` entries are not protected, and
        # treating one as a protected branch would invent a wedge.
        #
        # The scan is a JSON string walk, not a regex: a ref name may legally
        # contain the very delimiters a regex would key on (`refs/heads/release]`
        # ends an `[^]]*` array early, and the fallback would then audit the wrong
        # branch). Walking characters with quote/escape state also makes member
        # order irrelevant and pretty-printed vs compact JSON identical. Emits
        # `include <ref>` / `exclude <ref>` lines.
        ruleset_ref_selectors() {
            awk '
            function flush_string(   text) {
                text = buffer
                buffer = ""
                return text
            }
            BEGIN {
                RS = "^$"          # slurp the whole file
                depth = 0
                in_string = 0
                escaped = 0
                buffer = ""
                pending_key = ""
                ref_depth = -1
                bucket = ""
                seen_ref_name = 0
            }
            {
                count = length($0)
                for (i = 1; i <= count; i++) {
                    char = substr($0, i, 1)
                    if (in_string) {
                        if (escaped) {
                            buffer = buffer char
                            escaped = 0
                        } else if (char == "\\") {
                            escaped = 1
                        } else if (char == "\"") {
                            in_string = 0
                            text = flush_string()
                            # A string followed by `:` is a key; otherwise it is
                            # a value — and inside ref_name`s arrays, a ref.
                            # JSON allows whitespace before the colon.
                            lookahead = i + 1
                            while (substr($0, lookahead, 1) ~ /[ \t\r\n]/) {
                                lookahead++
                            }
                            if (substr($0, lookahead, 1) == ":") {
                                pending_key = text
                                if (text == "ref_name" && !seen_ref_name) {
                                    seen_ref_name = 1
                                    ref_depth = depth
                                }
                                if (ref_depth >= 0 && depth == ref_depth + 1 &&
                                    (text == "include" || text == "exclude")) {
                                    bucket = text
                                }
                            } else if (bucket != "" && ref_depth >= 0 &&
                                depth == ref_depth + 2) {
                                print bucket " " text
                            }
                        } else {
                            buffer = buffer char
                        }
                        continue
                    }
                    if (char == "\"") {
                        in_string = 1
                        buffer = ""
                        continue
                    }
                    if (char == "{" || char == "[") {
                        depth++
                        continue
                    }
                    if (char == "}" || char == "]") {
                        depth--
                        if (ref_depth >= 0 && depth <= ref_depth) {
                            exit
                        }
                        if (ref_depth >= 0 && depth == ref_depth + 1) {
                            bucket = ""
                        }
                        continue
                    }
                }
            }
        ' "$1"
        }
        ruleset_ref_selector_lines="$(ruleset_ref_selectors "$ruleset_file")"
        protected_selectors="$(
            printf '%s\n' "$ruleset_ref_selector_lines" |
                { grep '^include ' || true; } | cut -d' ' -f2- | sort -u
        )"
        excluded_selectors="$(
            printf '%s\n' "$ruleset_ref_selector_lines" |
                { grep '^exclude ' || true; } | cut -d' ' -f2- | sort -u
        )"
        # `exclude` carves branches back out of `include`, so an excluded branch is
        # not protected and auditing a filter against it would invent a wedge.
        # Only a CONCRETE exclusion is applied. Ruleset ref selectors are matched
        # with `File.fnmatch`, whose treatment of `**` under pathname semantics does
        # not agree with the Actions dialect used everywhere else here (Ruby's
        # `fnmatch("releases/**", "releases/2026/q3", FNM_PATHNAME)` is false, the
        # Actions reading is true), and guessing wrong on an EXCLUSION drops a
        # genuinely protected branch from the audit — the fail-open direction. So a
        # wildcard exclusion is reported and left unapplied: the branch stays
        # protected and its coverage still has to hold.
        ruleset_excludes_branch() {
            local branch="$1" excluded
            for excluded in $excluded_selectors; do
                case "$excluded" in
                *'*'* | *'?'* | *'['*)
                    continue
                    ;;
                "refs/heads/$branch")
                    return 0
                    ;;
                esac
            done
            return 1
        }
        for excluded_selector in $excluded_selectors; do
            case "$excluded_selector" in
            *'*'* | *'?'* | *'['*)
                echo "WARN: ruleset excludes the wildcard ref selector '$excluded_selector';" >&2
                echo "      it is left applied-to-nothing (branches stay protected) — confirm by" >&2
                echo "      hand which refs it actually removes." >&2
                ;;
            esac
        done
        # Resolve `~DEFAULT_BRANCH` to a branch name. GitHub resolves it against the
        # repository's LIVE default branch, so ask the API first and fall back to the
        # local `origin/HEAD` (which a default-branch rename leaves stale). Prints
        # nothing when neither is available — the caller defers to a manual audit
        # rather than guessing a name and vouching for a filter against it.
        # `|| true`: under `pipefail` a repo with no origin remote (every test
        # fixture, a fresh local scaffold) would otherwise abort the whole run.
        live_default_branch() {
            local nwo branch=""
            nwo="$(github_remote_nwo)"
            if [ -n "$nwo" ] && have gh; then
                branch="$(gh api "repos/$nwo" --jq '.default_branch' 2>/dev/null || true)"
            fi
            if [ -z "$branch" ]; then
                branch="$(
                    { git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true; } |
                        sed 's|^origin/||'
                )"
            fi
            printf '%s\n' "$branch"
        }
        # Only a selector that names ONE concrete branch can be matched against a
        # workflow's branch filter. `~ALL`, a glob (`refs/heads/releases/**`), and
        # any selector form this auditor does not model each name a SET of branches,
        # and deciding whether a filter covers the whole set is glob containment —
        # not attempted here, so they are surfaced for manual audit rather than
        # matched as if they were literal branch names (which would silently accept
        # `releases/*` for `releases/2026/q3`). Path and activity-type filters are
        # still checked for those contexts; only branch coverage is deferred.
        protected_branches=""
        for protected_selector in $protected_selectors; do
            case "$protected_selector" in
            '~DEFAULT_BRANCH')
                resolved_default_branch="$(live_default_branch)"
                if [ -n "$resolved_default_branch" ]; then
                    ruleset_excludes_branch "$resolved_default_branch" ||
                        protected_branches="${protected_branches}${resolved_default_branch}
"
                else
                    echo "WARN: ruleset protects '~DEFAULT_BRANCH' but this checkout cannot resolve the" >&2
                    echo "      repository's default branch — audit required-check branch-filter" >&2
                    echo "      coverage for it by hand." >&2
                fi
                ;;
            refs/heads/*'*'* | refs/heads/*'?'* | refs/heads/*'['*)
                echo "WARN: ruleset protects the wildcard ref selector '$protected_selector' —" >&2
                echo "      audit required-check branch-filter coverage for it by hand." >&2
                ;;
            refs/heads/*)
                ruleset_excludes_branch "${protected_selector#refs/heads/}" ||
                    protected_branches="${protected_branches}${protected_selector#refs/heads/}
"
                ;;
            *)
                echo "WARN: ruleset protects the ref selector '$protected_selector', which this" >&2
                echo "      auditor cannot reduce to a single branch — audit required-check" >&2
                echo "      branch-filter coverage for it by hand." >&2
                ;;
            esac
        done
        # A ruleset with no `conditions` at all is not a shape GitHub exports; treat
        # it as protecting the default branch so the rest of the audit still runs,
        # and use `main` when even that is unknowable — unlike the explicit
        # `~DEFAULT_BRANCH` selector above, there is no stated intent to be faithful
        # to here.
        if [ -z "$protected_selectors" ]; then
            protected_branches="$(live_default_branch)"
            [ -n "$protected_branches" ] || protected_branches=main
        fi
        # A split rollup standing in for the template's verify/security must be
        # result-gated — it needs `needs:` and must inspect `needs.<leaf>.result`
        # (or run the trusted-results helper). A job that exists but just echoes
        # success would launder a failing leaf into a green required check.
        # DELIBERATE BOUNDARY: this is a drift auditor, not a proof system — it
        # rejects the launderable shapes (no needs:, or no result inspection at
        # all) but does not statically prove the shell enforces exact outcomes;
        # without `if: always()` branch protection is already fail-closed (a
        # failing leaf skips the rollup and blocks the merge), and exact-contract
        # verification belongs to the repo's own regression (e.g. harmon-infra's
        # test-tasks.sh aggregate assertions).
        # The shipped ruleset stacks a merge_queue rule on the required checks, so
        # a required context must report on BOTH pull_request and merge_group — a
        # PR-only workflow wedges the merge queue exactly like a dispatch-only one.
        workflow_reports_on_protected_events() {
            awk '
            BEGIN { in_on = 0; pr = 0; mg = 0 }
            {
                line = $0
                sub(/#.*$/, "", line)
            }
            line ~ /^on:/ {
                in_on = 1
                if (line ~ /pull_request([^_a-z]|$)/) pr = 1
                if (line ~ /merge_group([^_a-z]|$)/) mg = 1
                next
            }
            in_on && line ~ /^[A-Za-z_-]+:/ { in_on = 0 }
            in_on {
                if (line ~ /pull_request([^_a-z]|$)/) pr = 1
                if (line ~ /merge_group([^_a-z]|$)/) mg = 1
            }
            END { exit(pr && mg ? 0 : 1) }
        ' "$1"
        }
        # A required context must report on EVERY protected-event run, not only the
        # runs a trigger filter lets through. A filter that keeps the workflow from
        # starting means the context never posts a status at all, and branch
        # protection blocks that merge forever — the same wedge as a required check
        # no workflow defines.
        #
        # This is an allowlist, not a blocklist of known-bad filters: under
        # `on.pull_request` / `on.merge_group` only three keys are auditable —
        #   * `branches:`        must cover the protected branch (`branches: [main]`,
        #                        the standard's own shape, is fine)
        #   * `branches-ignore:` must not name it
        #   * `types:`           must keep `synchronize`, or a later push to the PR
        #                        never re-reports and the check stays pending
        # — and ANY other key (`paths`, `paths-ignore`, an unknown one) or any shape
        # this parser cannot read (an inline flow mapping for the whole `on:` block
        # or for an event body) is rejected unread. Enumerating unsafe shapes would
        # fail open on the next legal variant; enumerating auditable ones fails
        # closed on it. The standard keeps path scoping INSIDE the workflow anyway:
        # terraform.yml always starts and an internal `changes` job makes unrelated
        # changes a fast no-op (mode-audit: "internal change detector, not
        # workflow-level path filters").
        #
        # DELIBERATE BOUNDARY: an event-dependent job-level `if:` can wedge the same
        # way, but proving a conditional never evaluates true on a protected event
        # needs expression evaluation, not static analysis — and the standard's
        # aggregates are `if: always()`, so the filtered-*workflow* half is the
        # cheap, unambiguous one and is what this rejects.

        # Judge one protected event from its collected trigger keys/values. Echoes
        # the reason it cannot always report, or nothing.
        protected_event_verdict() {
            local event="$1" keys="$2" values="$3" branches="$4"
            local key value branch state required_types required_type
            for key in $keys; do
                case "$key" in
                branches | branches-ignore | types) ;;
                *)
                    printf "its %s trigger carries a '%s' filter, so a filtered-out run never starts the workflow\n" \
                        "$event" "$key"
                    return 0
                    ;;
                esac
            done
            # A narrowed types: list leaves some protected run unreported. For
            # pull_request the default is [opened, synchronize, reopened] — without
            # `opened` the check is missing until someone pushes, without
            # `synchronize` a pushed commit never re-reports on the new head SHA.
            # merge_group has exactly one activity type, so a list that omits
            # `checks_requested` (an empty list, a typo) never runs in the queue.
            if grep -qx types <<<"$keys"; then
                case "$event" in
                pull_request) required_types="opened synchronize reopened" ;;
                *) required_types="checks_requested" ;;
                esac
                for required_type in $required_types; do
                    if ! grep -qx "types $required_type" <<<"$values"; then
                        printf "its %s types: filter omits '%s', so some protected run never reports\n" \
                            "$event" "$required_type"
                        return 0
                    fi
                done
            fi
            for branch in $branches; do
                if grep -qx branches <<<"$keys"; then
                    # GitHub evaluates the patterns IN ORDER and the last match
                    # wins, so `['!main', main]` does run on main.
                    state=""
                    while read -r key value; do
                        [ "$key" = branches ] || continue
                        case "$value" in
                        '!'*)
                            if branch_pattern_matches "${value#!}" "$branch"; then
                                state=excluded
                            fi
                            ;;
                        *)
                            if branch_pattern_matches "$value" "$branch"; then
                                state=included
                            fi
                            ;;
                        esac
                    done <<<"$values"
                    if [ "$state" != included ]; then
                        printf 'its %s branches: filter excludes %s\n' "$event" "$branch"
                        return 0
                    fi
                fi
                while read -r key value; do
                    [ "$key" = branches-ignore ] || continue
                    if branch_pattern_matches "$value" "$branch"; then
                        printf 'its %s branches-ignore: filter excludes %s\n' "$event" "$branch"
                        return 0
                    fi
                done <<<"$values"
            done
        }

        # Prints why the workflow cannot always report, or nothing when it can.
        protected_event_filter_reason() {
            local workflow="$1" branches="$2"
            local tag rest reason="" event="" keys="" values="" unparsed=0
            local unparsed_reason="its 'on:' triggers use an inline flow mapping this auditor cannot read per event — write them in block form"
            while read -r tag rest; do
                case "$tag" in
                FLOWMAP | UNPARSED)
                    [ -n "$reason" ] || reason="$unparsed_reason"
                    unparsed=1
                    ;;
                EVENT)
                    # An EVENT line closes the previous event; awk emits a final
                    # sentinel so the last one is always closed.
                    if [ -z "$reason" ] && [ -n "$event" ] && [ "$unparsed" -eq 0 ]; then
                        reason="$(
                            protected_event_verdict "$event" "$keys" "$values" "$branches"
                        )"
                    fi
                    event="$rest"
                    keys=""
                    values=""
                    unparsed=0
                    ;;
                K)
                    keys="${keys}${rest}
"
                    ;;
                V)
                    values="${values}${rest}
"
                    ;;
                esac
            done <<<"$(
                awk '
                function indent_of(text) {
                    match(text, /^[ ]*/)
                    return RLENGTH
                }
                # Read one YAML scalar: strip quotes, decode double-quoted
                # escapes, and drop a trailing comment. A `#` only starts a
                # comment at the start of the value or after whitespace, so the
                # branch pattern `main#backup` survives intact.
                function scan_scalar(text,   i, count, char, quote, buffer) {
                    count = length(text)
                    quote = ""
                    buffer = ""
                    for (i = 1; i <= count; i++) {
                        char = substr(text, i, 1)
                        if (quote != "") {
                            if (quote == "\"" && char == "\\") {
                                i++
                                buffer = buffer substr(text, i, 1)
                            } else if (char == quote) {
                                quote = ""
                            } else {
                                buffer = buffer char
                            }
                            continue
                        }
                        if (char == "\"" || char == "\047") {
                            quote = char
                            continue
                        }
                        if (char == "#" &&
                            (i == 1 || substr(text, i - 1, 1) ~ /[ \t]/)) {
                            break
                        }
                        buffer = buffer char
                    }
                    gsub(/^[ \t]+/, "", buffer)
                    gsub(/[ \t]+$/, "", buffer)
                    return buffer
                }
                function emit_item(key, item) {
                    gsub(/^[ \t]+/, "", item)
                    gsub(/[ \t]+$/, "", item)
                    if (item != "") {
                        print "V " key " " item
                    }
                }
                # Emit a key value: a flow sequence ([a, b]) or a scalar.
                # Returns 0 when the value is empty, i.e. a block list follows.
                # The sequence is walked character by character rather than
                # split on /,/ so a comma inside a quoted member stays part of
                # that one pattern ("main,release" is a single branch filter,
                # not two) and a `]` inside quotes does not end the sequence.
                function emit_value(key, value,   i, count, char, quote, buffer) {
                    gsub(/^[ \t]+/, "", value)
                    if (value !~ /^\[/) {
                        buffer = scan_scalar(value)
                        if (buffer != "") {
                            print "V " key " " buffer
                            return 1
                        }
                        return 0
                    }
                    count = length(value)
                    quote = ""
                    buffer = ""
                    for (i = 2; i <= count; i++) {
                        char = substr(value, i, 1)
                        if (quote != "") {
                            # Inside YAML double quotes a backslash escapes the
                            # next character, so `"a\\+"` is the three-character
                            # branch pattern `a\+`. Single quotes take the text
                            # verbatim.
                            if (quote == "\"" && char == "\\") {
                                i++
                                buffer = buffer substr(value, i, 1)
                            } else if (char == quote) {
                                quote = ""
                            } else {
                                buffer = buffer char
                            }
                            continue
                        }
                        if (char == "\"" || char == "\047") {
                            quote = char
                            continue
                        }
                        if (char == "]") {
                            break
                        }
                        if (char == ",") {
                            emit_item(key, buffer)
                            buffer = ""
                            continue
                        }
                        buffer = buffer char
                    }
                    emit_item(key, buffer)
                    return 1
                }
                BEGIN {
                    in_on = 0
                    event_indent = -1
                    in_protected = 0
                    pending = ""
                    pending_indent = -1
                }
                {
                    line = $0
                    if (line ~ /^[ \t]*#/ || line ~ /^[ \t]*$/) {
                        next
                    }
                    if (line ~ /^on:/) {
                        in_on = 1
                        event_indent = -1
                        in_protected = 0
                        pending = ""
                        # `on: [push, pull_request]` is a flow SEQUENCE and
                        # carries no filters; `on: {pull_request: {…}}` is a
                        # flow mapping that hides them all on one line.
                        rest = line
                        sub(/^on:/, "", rest)
                        gsub(/^[ \t]+|[ \t]+$/, "", rest)
                        if (rest ~ /^\{/) {
                            print "FLOWMAP"
                        }
                        next
                    }
                    if (!in_on) {
                        next
                    }
                    if (line ~ /^[^ ]/) {
                        in_on = 0
                        next
                    }
                    indent = indent_of(line)
                    if (event_indent < 0) {
                        event_indent = indent
                    }
                    if (indent <= event_indent) {
                        pending = ""
                        in_protected = 0
                        if (line ~ /^[ ]*["\047]?(pull_request|merge_group)["\047]?[ ]*:/) {
                            in_protected = 1
                            name = line
                            sub(/^[ ]*["\047]?/, "", name)
                            sub(/["\047]?[ ]*:.*$/, "", name)
                            print "EVENT " name
                            rest = line
                            sub(/^[^:]*:/, "", rest)
                            sub(/[ \t]*#.*$/, "", rest)
                            gsub(/^[ \t]+|[ \t]+$/, "", rest)
                            # A block event body is empty here; anything else
                            # (`pull_request: {branches: main}`) is unreadable.
                            if (rest != "") {
                                print "UNPARSED"
                            }
                        }
                        next
                    }
                    if (!in_protected) {
                        next
                    }
                    if (pending != "" && indent > pending_indent && line ~ /^[ ]*-[ ]*/) {
                        item = line
                        sub(/^[ ]*-[ ]*/, "", item)
                        item = scan_scalar(item)
                        if (item != "") {
                            print "V " pending " " item
                        }
                        next
                    }
                    pending = ""
                    if (line !~ /^[ ]*["\047]?[A-Za-z0-9_-]+["\047]?[ ]*:/) {
                        print "UNPARSED"
                        next
                    }
                    key = line
                    sub(/^[ ]*["\047]?/, "", key)
                    sub(/["\047]?[ ]*:.*$/, "", key)
                    print "K " key
                    rest = line
                    sub(/^[^:]*:/, "", rest)
                    if (!emit_value(key, rest)) {
                        pending = key
                        pending_indent = indent
                    }
                }
                END { print "EVENT --end--" }
            ' "$workflow"
            )"
            [ -z "$reason" ] || printf '%s\n' "$reason"
        }
        ruleset_job_is_result_gated() {
            local context="$1" workflow_file
            for workflow_file in .github/workflows/*.y*ml; do
                [ -f "$workflow_file" ] || continue
                # Bind gating to a workflow that actually reports on protected
                # events — a stale dispatch-only file containing a gated job must
                # not vouch for an echo-only job in the reporting workflow.
                workflow_reports_on_protected_events "$workflow_file" || continue
                if awk -v target="$context" '
                function finalize() {
                    if ((key_match || name_match) && has_needs && gated && always) ok = 1
                }
                BEGIN { in_jobs = 0; ok = 0 }
                {
                    line = $0
                    sub(/#.*$/, "", line)
                }
                line ~ /^jobs:[ ]*$/ { in_jobs = 1; next }
                in_jobs && line ~ /^[A-Za-z_-]+:/ { finalize(); in_jobs = 0 }
                in_jobs && line ~ /^  [A-Za-z0-9_-]+:[ ]*$/ {
                    finalize()
                    key_match = (line ~ ("^  " target ":[ ]*$"))
                    name_match = 0
                    has_needs = 0
                    gated = 0
                    always = 0
                    next
                }
                in_jobs && line ~ ("^    name:[ ]*[\"\047]?" target "[\"\047]?[ ]*$") { name_match = 1 }
                in_jobs && line ~ /^    needs:/ { has_needs = 1 }
                in_jobs && line ~ /always\(\)/ { always = 1 }
                in_jobs && (line ~ /needs\.[A-Za-z0-9_-]+\.result/ || line ~ /verify-ci-results\.sh/) { gated = 1 }
                END {
                    finalize()
                    exit(ok ? 0 : 1)
                }
            ' "$workflow_file"; then
                    return 0
                fi
            done
            return 1
        }
        require_result_gated_substitute() {
            local context="$1"
            if ! ruleset_job_is_result_gated "$context"; then
                err "$ruleset_file accepts '$context' in place of a template aggregate, but that job is not result-gated (if: always() + needs: + needs.<leaf>.result or verify-ci-results.sh) — GitHub counts a skipped required check as successful, so a non-always() or echo-only rollup launders failing leaves"
            fi
        }
        # Coverage, not exact match: a split-workflow repo satisfies the template's
        # `verify` with its per-workflow rollups (`build-verify` + `validate-verify`)
        # and `security` with `security-verify`. Extra required contexts are fine
        # only when a workflow actually defines that aggregate job — a context no
        # workflow reports wedges every PR.
        if has_ruleset_context verify; then
            # The canonical verify context is an aggregate by design — an
            # echo-only job named verify outside the audited build workflow must
            # not satisfy it. (Canonical security is deliberately NOT gated: the
            # template's security job is a working leaf, not a rollup.)
            require_result_gated_substitute verify
        elif has_ruleset_context build-verify && has_ruleset_context validate-verify; then
            require_result_gated_substitute build-verify
            require_result_gated_substitute validate-verify
        else
            err "$ruleset_file must require 'verify' (or the split 'build-verify' + 'validate-verify'); found: $(printf '%s' "$ruleset_contexts" | tr '\n' ' ')"
        fi
        if ! has_ruleset_context security; then
            if has_ruleset_context security-verify; then
                require_result_gated_substitute security-verify
            else
                err "$ruleset_file must require 'security' (or the split 'security-verify'); found: $(printf '%s' "$ruleset_contexts" | tr '\n' ' ')"
            fi
        fi
        if [ "$has_terraform" = true ] && ! has_ruleset_context terraform-verify; then
            err "$ruleset_file must require 'terraform-verify' when Terraform is present"
        fi
        if [ "$has_terraform" = false ] && has_ruleset_context terraform-verify; then
            err "$ruleset_file requires 'terraform-verify' but the repo has no Terraform — the stale check can stop reporting and wedge every PR"
        fi
        if [ "$has_terraform" = true ] && has_ruleset_context terraform-verify; then
            # terraform-verify is an aggregate in the standard (mode-audit: emits
            # on push/pull_request/merge_group/workflow_dispatch for the trusted
            # main-apply and manual paths) — existence is not enough.
            require_result_gated_substitute terraform-verify
            terraform_events_ok=false
            for workflow_file in .github/workflows/*.y*ml; do
                [ -f "$workflow_file" ] || continue
                grep -qE "^  terraform-verify:[ ]*(#.*)?$" "$workflow_file" || continue
                if awk '
                BEGIN { in_on = 0; pr = 0; mg = 0; pu = 0; wd = 0 }
                {
                    line = $0
                    sub(/#.*$/, "", line)
                }
                line ~ /^on:/ {
                    in_on = 1
                    if (line ~ /pull_request([^_a-z]|$)/) pr = 1
                    if (line ~ /merge_group([^_a-z]|$)/) mg = 1
                    if (line ~ /push([^_a-z]|$)/) pu = 1
                    if (line ~ /workflow_dispatch([^_a-z]|$)/) wd = 1
                    next
                }
                in_on && line ~ /^[A-Za-z_-]+:/ { in_on = 0 }
                in_on {
                    if (line ~ /pull_request([^_a-z]|$)/) pr = 1
                    if (line ~ /merge_group([^_a-z]|$)/) mg = 1
                    if (line ~ /push([^_a-z]|$)/) pu = 1
                    if (line ~ /workflow_dispatch([^_a-z]|$)/) wd = 1
                }
                END { exit(pr && mg && pu && wd ? 0 : 1) }
            ' "$workflow_file"; then
                    terraform_events_ok=true
                    break
                fi
            done
            if [ "$terraform_events_ok" = false ]; then
                err "terraform-verify must emit on push, pull_request, merge_group, and workflow_dispatch (trusted main apply + manual paths) — its workflow is missing one of those triggers"
            fi
        fi
        if [ "$codeql_required" = false ] && has_ruleset_context codeql-verify; then
            err "$ruleset_file requires 'codeql-verify' but use_codeql is off — the check would never report and wedge every PR"
        fi
        if [ "$codeql_required" = true ] && ! has_ruleset_context codeql-verify; then
            err "$ruleset_file must require 'codeql-verify' when use_codeql is on"
        fi
        while IFS= read -r ruleset_context; do
            [ -n "$ruleset_context" ] || continue
            context_defined=false
            context_reports=false
            context_filter_reason=""
            context_filtered_workflow=""
            for workflow_file in .github/workflows/*.y*ml; do
                [ -f "$workflow_file" ] || continue
                # GitHub reports a check under the job-level name: when present,
                # falling back to the job key — accept either. The name: match is
                # anchored to the job level (exactly 4-space indent, no list dash)
                # so a step's `- name:` cannot masquerade as a defined context.
                if ! grep -qE "^  ${ruleset_context}:[ ]*(#.*)?$" "$workflow_file" &&
                    ! grep -qE "^    name:[[:space:]]*[\"']?${ruleset_context}[\"']?[[:space:]]*(#.*)?$" "$workflow_file"; then
                    continue
                fi
                context_defined=true
                workflow_reports_on_protected_events "$workflow_file" || continue
                workflow_filter_reason="$(
                    protected_event_filter_reason "$workflow_file" "$protected_branches"
                )"
                if [ -n "$workflow_filter_reason" ]; then
                    # Keep looking: another workflow may define the same context
                    # without filters. Remember the first filtered one to name it.
                    if [ -z "$context_filtered_workflow" ]; then
                        context_filtered_workflow="$workflow_file"
                        context_filter_reason="$workflow_filter_reason"
                    fi
                    continue
                fi
                context_reports=true
                break
            done
            if [ "$context_defined" = false ]; then
                err "$ruleset_file requires check '$ruleset_context' but no workflow defines that job — it would never report and wedge every PR"
            elif [ "$context_reports" = true ]; then
                :
            elif [ -n "$context_filtered_workflow" ]; then
                err "$ruleset_file requires check '$ruleset_context' but $context_filtered_workflow cannot always report: $context_filter_reason — the check never reports on a filtered-out run and wedges that merge; make the workflow always start on the protected events and gate the work on an internal change-detection job"
            else
                err "$ruleset_file requires check '$ruleset_context' but its workflow never triggers on pull_request/merge_group — it would never report and wedge every protected merge"
            fi
        done <<<"$ruleset_contexts"
    fi

    # ── 3f. CodeQL selection, result truth table, and live capability ──
    # CodeQL is not universal merely because a repo contains Node/Python. The Copier
    # answer selects it, FULL_SECURITY_SCAN starts it, and GitHub must accept SARIF.
    # Public repositories have Code Security by default; private/internal repos need
    # the live feature enabled. The API check below is GET-only. Missing permissions
    # produce a manual-audit warning, never a guessed claim of coverage.
    codeql_workflow=""
    for candidate in .github/workflows/codeql.yml .github/workflows/codeql.yaml; do
        if [ -f "$candidate" ]; then
            codeql_workflow="$candidate"
            break
        fi
    done

    if [ -n "$codeql_workflow" ] && ! awk '
    function record_event(value) {
        gsub(/^[[:space:]]+/, "", value)
        gsub(/[[:space:]]+$/, "", value)
        if (value == "pull_request") {
            has_pull_request = 1
        } else if (value == "merge_group") {
            has_merge_group = 1
        }
    }
    function record_inline_events(value, count, events, i) {
        sub(/^on:[ ]*\[/, "", value)
        sub(/\].*$/, "", value)
        count = split(value, events, /[ ]*,[ ]*/)
        for (i = 1; i <= count; i++) {
            record_event(events[i])
        }
    }
    BEGIN {
        in_events = 0
        has_pull_request = 0
        has_merge_group = 0
    }
    /^on:[ ]*\[/ {
        record_inline_events($0)
        in_events = 0
        next
    }
    /^on:[ ]*(#.*)?$/ {
        in_events = 1
        next
    }
    in_events && /^[^[:space:]#]/ {
        in_events = 0
    }
    in_events && /^  pull_request:/ {
        has_pull_request = 1
    }
    in_events && /^  merge_group:/ {
        has_merge_group = 1
    }
    in_events && /^  -[ ]*(pull_request|merge_group)([ ]*(#.*)?)?$/ {
        event = $0
        sub(/^  -[ ]*/, "", event)
        sub(/[ ]*#.*/, "", event)
        record_event(event)
    }
    END {
        exit(has_pull_request && has_merge_group ? 0 : 1)
    }
' "$codeql_workflow"; then
        err "$codeql_workflow must trigger on pull_request and merge_group so required codeql-verify checks are reported"
    fi

    if [ -n "$codeql_workflow" ] && awk '
    function indentation(value) {
        match(value, /^[ ]*/)
        return RLENGTH
    }
    function finish_step() {
        if (step_is_analyze && step_continues) {
            fail_open = 1
        }
        step_is_analyze = 0
        step_continues = 0
    }
    BEGIN {
        in_analyze_job = 0
        job_indent = -1
        steps_indent = -1
        step_indent = -1
        fail_open = 0
    }
    {
        line = $0
        normalized = tolower(line)
        if (line ~ /^[[:space:]]*(#|$)/) {
            next
        }
        indent = indentation(line)
        if (!in_analyze_job) {
            if (line ~ /^[ ]*analyze:[ ]*(#.*)?$/) {
                in_analyze_job = 1
                job_indent = indent
            }
            next
        }
        if (indent <= job_indent) {
            finish_step()
            in_analyze_job = 0
            next
        }
        if (indent == job_indent + 2 &&
            normalized ~ /^[ ]*continue-on-error:[ ]*true([ ]|$)/) {
            fail_open = 1
        }
        if (indent == job_indent + 2 && line ~ /^[ ]*steps:[ ]*$/) {
            steps_indent = indent
            next
        }
        if (steps_indent >= 0) {
            if (indent == steps_indent + 2 && line ~ /^[ ]*-[ ]/) {
                finish_step()
                step_indent = indent
            }
            if (step_indent >= 0) {
                if (normalized ~ /uses:[ ]*github\/codeql-action\/analyze@/) {
                    step_is_analyze = 1
                }
                if (normalized ~ /^[ ]*continue-on-error:[ ]*true([ ]|$)/) {
                    step_continues = 1
                }
            }
        }
    }
    END {
        finish_step()
        exit(fail_open ? 0 : 1)
    }
' "$codeql_workflow"; then
        err "$codeql_workflow lets the CodeQL analyze job/action fail via 'continue-on-error: true'"
    fi

    if [ -n "$codeql_workflow" ] && ! awk '
    BEGIN {
        in_analyze = 0
        scan_gate = 0
        trusted_event = 0
        trusted_repo = 0
    }
    {
        line = $0
        if (!in_analyze) {
            if (line ~ /^  analyze:[ ]*(#.*)?$/) {
                in_analyze = 1
            }
            next
        }
        if (line ~ /^  [A-Za-z0-9_-]+:[ ]*(#.*)?$/) {
            in_analyze = 0
            next
        }
        if (index(line, "vars.FULL_SECURITY_SCAN ==") && index(line, "true")) {
            scan_gate = 1
        }
        if (index(line, "github.event_name !=") && index(line, "pull_request")) {
            trusted_event = 1
        }
        if (index(line, "head.repo.full_name == github.repository")) {
            trusted_repo = 1
        }
    }
    END {
        exit(scan_gate && trusted_event && trusted_repo ? 0 : 1)
    }
' "$codeql_workflow"; then
        err "$codeql_workflow analyze job must require FULL_SECURITY_SCAN=true and a trusted same-repository event"
    fi

    if [ -n "$codeql_workflow" ]; then
        for workflow_contract in \
            'EXPECTED_RESULT:' \
            'vars.FULL_SECURITY_SCAN' \
            'github.event.pull_request.head.repo.full_name != github.repository' \
            'ANALYZE_RESULT:' \
            'needs.analyze.result' \
            'run: ./scripts/verify-ci-results.sh'; do
            if ! grep -qF "$workflow_contract" "$codeql_workflow"; then
                err "$codeql_workflow does not wire the aggregate result contract: $workflow_contract"
            fi
        done

        # A fork PR must not make a potentially self-hosted aggregate runner check
        # out and execute fork-controlled repository code. Trusted events may run the
        # tested helper; forks use a tiny workflow-defined diagnostic instead.
        if ! awk '
        function reset_step() {
            is_checkout = 0
            is_helper = 0
            is_fork_check = 0
            trusted_event = 0
            trusted_repo = 0
            fork_event = 0
            fork_repo = 0
            validates_skip = 0
            executes_repo_code = 0
        }
        function finish_step() {
            if (is_checkout && trusted_event && trusted_repo) {
                safe_checkout = 1
            }
            if (is_helper && trusted_event && trusted_repo) {
                safe_helper = 1
            }
            if (is_fork_check && fork_event && fork_repo && validates_skip &&
                !executes_repo_code) {
                safe_fork_check = 1
            }
            reset_step()
        }
        BEGIN {
            in_verify = 0
            in_step = 0
            safe_checkout = 0
            safe_helper = 0
            safe_fork_check = 0
            reset_step()
        }
        {
            line = $0
            if (!in_verify) {
                if (line ~ /^  codeql-verify:[ ]*(#.*)?$/) {
                    in_verify = 1
                }
                next
            }
            if (line ~ /^  [A-Za-z0-9_-]+:[ ]*(#.*)?$/) {
                finish_step()
                in_verify = 0
                next
            }
            if (line ~ /^      - /) {
                if (in_step) {
                    finish_step()
                }
                in_step = 1
            }
            if (!in_step || line ~ /^[[:space:]]*#/) {
                next
            }
            if (line ~ /uses:[ ]*actions\/checkout@/) {
                is_checkout = 1
            }
            if (line ~ /run:[ ]*\.\/scripts\/verify-ci-results\.sh/) {
                is_helper = 1
            }
            if (line ~ /name:[ ]*Check deliberate fork skip/) {
                is_fork_check = 1
            }
            if (index(line, "github.event_name !=") && index(line, "pull_request")) {
                trusted_event = 1
            }
            if (index(line, "head.repo.full_name == github.repository")) {
                trusted_repo = 1
            }
            if (index(line, "github.event_name ==") && index(line, "pull_request")) {
                fork_event = 1
            }
            if (index(line, "head.repo.full_name != github.repository")) {
                fork_repo = 1
            }
            if (index(line, "ANALYZE_RESULT") && index(line, "!=") &&
                index(line, "skipped")) {
                validates_skip = 1
            }
            if (is_fork_check &&
                (line ~ /uses:/ || line ~ /run:[ ]*(\.\/|bash |sh ).*scripts\// ||
                 line ~ /(^|[ ])\.\/scripts\//)) {
                executes_repo_code = 1
            }
        }
        END {
            if (in_step) {
                finish_step()
            }
            exit(safe_checkout && safe_helper && safe_fork_check ? 0 : 1)
        }
    ' "$codeql_workflow"; then
            err "$codeql_workflow must guard aggregate checkout/helper execution to trusted events and validate fork skips without repository code"
        fi

        # The Copier stack flags decide which languages can be rendered, but they do
        # not prove that a repository actually contains that first-party language.
        # Warn on source/matrix drift so an audit can choose the explicit language
        # set rather than silently scanning only tooling or missing real code.
        first_party_source_files="$(
            printf '%s\n' "$repo_files" |
                grep -vE '(^|/)(\.git|\.github|\.claude|\.codex|\.agents|node_modules|\.venv|\.terraform|vendor|dist|build|coverage|generated|_generated)/' |
                grep -vE '(^|/)(astro|commitlint|eslint|knip|playwright|postcss|prettier|tailwind|vite|vitest|webpack)\.config\.(cjs|mjs|js|jsx|ts|tsx)$' |
                grep -vE '(^|/)scripts/summarize-gitleaks\.mjs$' || true
        )"
        has_javascript_source=false
        has_python_source=false
        if grep -qE '\.(cjs|mjs|js|jsx|cts|mts|ts|tsx)$' <<<"$first_party_source_files"; then
            has_javascript_source=true
        fi
        if grep -qE '\.py$' <<<"$first_party_source_files"; then
            has_python_source=true
        fi

        matrix_has_javascript=false
        matrix_has_python=false
        if grep -qF 'javascript-typescript' "$codeql_workflow"; then
            matrix_has_javascript=true
        fi
        if grep -qE '(^|[^[:alnum:]_-])python([^[:alnum:]_-]|$)' "$codeql_workflow"; then
            matrix_has_python=true
        fi

        if [ "$matrix_has_javascript" = true ] && [ "$has_javascript_source" = false ]; then
            echo "WARN: CodeQL matrix includes javascript-typescript but no first-party JS/TS source was found." >&2
        elif [ "$matrix_has_javascript" = false ] && [ "$has_javascript_source" = true ]; then
            echo "WARN: first-party JS/TS source exists but CodeQL omits javascript-typescript." >&2
        fi
        if [ "$matrix_has_python" = true ] && [ "$has_python_source" = false ]; then
            echo "WARN: CodeQL matrix includes python but no first-party Python source was found." >&2
        elif [ "$matrix_has_python" = false ] && [ "$has_python_source" = true ]; then
            echo "WARN: first-party Python source exists but CodeQL omits python." >&2
        fi
    fi

    if [ -n "$codeql_workflow" ]; then
        echo "INFO: CodeQL workflow presence and FULL_SECURITY_SCAN are configuration only;" >&2
        echo "      verify a successful analysis/SARIF upload before claiming coverage." >&2

        codeql_nwo="$(github_remote_nwo)"

        if [ -n "$codeql_nwo" ] && have gh; then
            if repo_security="$(gh api "repos/$codeql_nwo" \
                --jq '[.visibility, (.security_and_analysis.code_security.status // "unknown")] | @tsv' \
                2>/dev/null)"; then
                IFS=$'\t' read -r visibility code_security <<<"$repo_security"
                [ -n "$code_security" ] || code_security="unknown"
                case "$visibility" in
                public)
                    echo "INFO: $codeql_nwo is public; GitHub Code Security is available by default." >&2
                    ;;
                private | internal)
                    case "$code_security" in
                    enabled)
                        echo "INFO: $codeql_nwo reports GitHub Code Security enabled." >&2
                        ;;
                    disabled)
                        err "CodeQL workflow exists but $codeql_nwo is $visibility with GitHub Code Security disabled; enable it first or select use_codeql=false and remove the workflow/coverage claims"
                        ;;
                    *)
                        echo "WARN: $codeql_nwo is $visibility but Code Security capability is '$code_security' —" >&2
                        echo "      verify Settings > Code security manually; do not infer CodeQL coverage." >&2
                        ;;
                    esac
                    ;;
                *)
                    echo "WARN: could not classify repository visibility for $codeql_nwo —" >&2
                    echo "      verify Code Security capability manually; do not infer coverage." >&2
                    ;;
                esac
            else
                echo "WARN: read-only Code Security API audit failed for $codeql_nwo —" >&2
                echo "      verify Settings > Code security manually; do not infer CodeQL coverage." >&2
            fi
        else
            echo "WARN: no queryable GitHub origin/gh CLI for the CodeQL capability audit —" >&2
            echo "      verify Code Security manually; do not infer coverage from workflow files." >&2
        fi
    fi

    case "$use_codeql_answer" in
    true | yes)
        if [ -z "$codeql_workflow" ]; then
            err "use_codeql=true but no .github/workflows/codeql.yml or codeql.yaml exists"
        fi
        if [ -f docs/architecture/security.md ] &&
            grep -qF 'CodeQL is deliberately omitted' docs/architecture/security.md; then
            err "use_codeql=true but security docs still say CodeQL is deliberately omitted"
        fi
        ;;
    false | no)
        if [ -n "$codeql_workflow" ]; then
            err "use_codeql=false but $codeql_workflow still exists"
        fi
        for taskfile in Taskfile.yml Taskfile.yaml; do
            if [ -f "$taskfile" ] && grep -qF 'FULL_SECURITY_SCAN' "$taskfile"; then
                err "use_codeql=false but $taskfile still configures FULL_SECURITY_SCAN"
            fi
        done
        if [ -f README.md ] && grep -qE 'actions/workflows/codeql\.ya?ml' README.md; then
            err "use_codeql=false but README.md still advertises the CodeQL workflow"
        fi
        if [ -f docs/architecture/security.md ] &&
            ! grep -qF 'CodeQL is deliberately omitted' docs/architecture/security.md; then
            err "use_codeql=false but security docs do not explicitly document the SAST gap"
        fi
        ;;
    "")
        if [ -n "$codeql_workflow" ]; then
            echo "WARN: CodeQL workflow exists but .copier-answers.yml has no explicit use_codeql answer —" >&2
            echo "      review stack + live capability on the next template update." >&2
        fi
        ;;
    *)
        err "invalid use_codeql value in .copier-answers.yml: $use_codeql_answer"
        ;;
    esac

    # ── 4. No unrendered template markers leaked into the repo ──────────
    # harmon-init uses CUSTOM jinja delimiters ([[ var ]], [% block %]). Legitimate
    # look-alikes must NOT trip this: go-task uses {{.VAR}} (dot, no space), GitHub
    # Actions uses ${{ }}, bash uses [[ -n "$x" ]] / array[idx], and terminfo uses
    # \E[%p1%d — none of which have the "<delim><optional-ws-dash><space><token>"
    # shape we match. We anchor variable markers on the copier answer-variable name
    # stems (kept in sync with copier.yml; every question variable must be covered
    # by one stem) so a real leak ([[ git_init ]], {{ author_full_name }}) is caught
    # while bash bare-word tests ([[ true ]]) are not. Block markers anchor on the
    # jinja keyword set, including the raw/endraw the template actually emits and the
    # [%- whitespace-control form used in LICENSE.jinja.
    #
    # Literal markers in test programs, Jinja emitters, and quoted .jinja template
    # paths are source data. Keep checking executable text and non-path strings in
    # scripts, and keep checking *all* text in rendered configs/docs: quotes in
    # YAML, Markdown, etc. do not establish a fixture. This is deliberately not a
    # filename allowlist or an opt-out annotation. Only complete, quoted markers
    # qualify; malformed/unquoted markers still fail.
    scan_template_markers() {
        python3 -B - <<'PY_MARKERS'
import os
from pathlib import Path
import re
import shlex
import subprocess

varpfx = r'project_|author_|github_|organization|repo_url|ci_runner|include_|use_|devcontainer|git_init|bunch_add|obsidian_|run_task_install|projects_directory|bunches_directory|license|current_|country|state'
blockkw = r'if|for|set|else|elif|endif|endfor|endset|raw|endraw|macro|endmacro|block|endblock|include|extends|with|endwith|filter|endfilter'
answer_marker = re.compile(r'\[\[-? (' + varpfx + r')|\{\{-? (' + varpfx + r')')
marker = re.compile(answer_marker.pattern + r'|\[%-? (' + blockkw + r') ')
complete = re.compile(r'\[\[.*?\]\]|\{\{.*?\}\}|\[%.*?%\]')
# A single physical line only: an unterminated literal never hides later code.
quoted = re.compile(r"""'(?:\\.|[^'\\\n])*'|"(?:\\.|[^"\\\n])*"|`(?:\\.|[^`\\\n])*`""")
shell_quoted = re.compile(r"\$'(?:\\.|[^'\\\n])*'|'[^'\n]*'|\"(?:\\.|[^\"\\\n])*\"")
ignored_dirs = {'.git', 'node_modules', '.venv', '.terraform', '.task', '.worktrees', 'dist', 'skills'}


def fixture_heredoc(line):
    # Only a literal, single-quoted delimiter on a standalone cat command.
    # Shell/interpreter heredocs, pipelines and substitutions remain checked.
    matches = list(re.finditer(r"<<(-?)[ \t]*'([A-Za-z_][A-Za-z0-9_]*)'", line))
    if len(matches) != 1 or '$(' in line or '`' in line:
        return None
    try:
        lexer = shlex.shlex(line, posix=True, punctuation_chars=';&|<>()')
        lexer.whitespace_split = True
        words = list(lexer)
    except ValueError:
        return None
    match = matches[0]
    if not words or words[0] != 'cat' or words.count('<<') != 1:
        return None
    if any(any(char in word for char in ';&|()') for word in words):
        return None
    index = words.index('<<')
    if index + 1 >= len(words) or words[index + 1] != match[1] + match[2]:
        return None
    return match[2], bool(match[1])


direct_path = re.compile(
    r'''\$\([ \t]*[A-Za-z_][A-Za-z0-9_]*[ \t]+(?:"(?P<double>[^"\n$`\\]*)"|'(?P<single>[^'\n$`\\]*)')[ \t]*\)''')


def mask_substitution_path(line):
    # Recognize only $(command "template/literal-path") / its single-quote
    # form. Track quote boundaries so an escaped opener or a closing quote
    # cannot turn executable text into a supposed literal. Any other expansion
    # makes this line ambiguous, so leave the original line fully checked.
    if '`' in line or '${' in line:
        return line
    original, result, quote, ansi, i = line, list(line), None, False, 0
    while i < len(line):
        char = line[i]
        if char == '\\' and (quote != "'" or ansi):
            i += 2
            continue
        if quote == "'":
            if char == "'":
                quote, ansi = None, False
            i += 1
            continue
        if line.startswith('$(', i):
            match = direct_path.match(line, i)
            if not match:
                return original
            name = 'double' if match['double'] is not None else 'single'
            body = match[name]
            stripped = complete.sub('', body)
            if (not body.startswith('template/') or answer_marker.search(body)
                    or any(c.isspace() for c in stripped)):
                return original
            masked = complete.sub(lambda m: ' ' * len(m.group()), body)
            result[match.start(name):match.end(name)] = masked
            i = match.end()
            continue
        if quote == '"':
            if char == '"':
                quote = None
        elif char in "'\"":
            quote = char
            ansi = char == "'" and i > 0 and line[i - 1] == '$'
        elif char == '#':
            return original
        i += 1
    return ''.join(result) if quote is None else original


def is_jinja_path(body):
    if not body.endswith('.jinja') or '{{' in body:
        return False
    stripped = complete.sub('', body)
    return (
        '/' in stripped
        and not any(c.isspace() for c in stripped)
        and not stripped.endswith('/.jinja')
    )


if subprocess.run(['git', 'rev-parse', '--is-inside-work-tree'],
                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
    files = subprocess.check_output(['git', 'ls-files', '--cached', '--others',
                                     '--exclude-standard', '-z']).split(b'\0')
    paths = [Path(os.fsdecode(p)) for p in files if p]
else:
    paths = []
    for root, dirs, files in os.walk('.'):
        dirs[:] = [d for d in dirs if d not in ignored_dirs]
        paths.extend(Path(root) / name for name in files)

for path in sorted(set(paths)):
    if path.suffix in {'.j2', '.jinja'} or 'skills' in path.parts or path.is_symlink() or not path.is_file():
        continue
    data = path.read_bytes()
    if b'\0' in data:
        continue
    text = data.decode('utf-8', errors='surrogateescape')
    shell = path.suffix in {'.sh', '.bash'}
    shell_test = shell and path.name.startswith('test-')
    javascript = path.suffix in {'.js', '.mjs', '.cjs'}
    lines = text.splitlines()
    literal_until = -1
    for index, line in enumerate(lines):
        if index <= literal_until:
            continue
        # Never infer literal shell data on a line containing executable
        # substitutions: nested quotes can split the opener from the marker.
        # This deliberately keeps ambiguous lines checked without a shell parser.
        mask_literals = shell or javascript
        if shell:
            if shell_test and line.lstrip().startswith('#'):
                continue
            if shell_test:
                heredoc = fixture_heredoc(line)
                if heredoc:
                    delimiter, strip_tabs = heredoc
                    # An unclosed heredoc cannot hide the rest of a file.
                    for end in range(index + 1, len(lines)):
                        candidate = lines[end].lstrip('\t') if strip_tabs else lines[end]
                        if candidate == delimiter:
                            literal_until = end
                            break
                line = mask_substitution_path(line)
            mask_literals = '$' + '(' not in line and '`' not in line
        # Do not skip JavaScript comment-looking lines: they may be part of a
        # multiline template string whose answer-variable markers must fail.
        if mask_literals:
            def literal(match):
                value = match.group()
                # Exempt only an entire Jinja-block string, never a marker
                # substring behind a quote from a comment or regex literal.
                if javascript:
                    body = value[1:-1]
                    if not body.startswith('[%') or body.count('%]') != 1 or not complete.fullmatch(body):
                        return value
                    # A block literal cannot hide a leaked answer variable.
                    if answer_marker.search(body):
                        return value
                # In JS template strings, a marker after an interpolation opens
                # might be executable. Only the earlier literal text is safe.
                # The emitter's `[% if ${answer} %]` starts in that literal text.
                if javascript and value.startswith('`') and '${' in value:
                    if marker.search(value.split('${', 1)[1]):
                        return value
                jinja_path = False
                if shell and not shell_test:
                    body = value[2:-1] if value.startswith("$'") else value[1:-1]
                    jinja_path = is_jinja_path(body)
                    if not jinja_path:
                        return value
                # Tests may embed any marker family as fixture data; quoted
                # .jinja paths in shell scripts contain no {{ (checked above)
                # and mask [[ ]] / [% %]. A JS emitter's block strings are
                # data, but answer variables in JS strings are still checked
                # (e.g. a leaked project_name).
                return complete.sub(lambda m: ' ' * len(m.group())
                                    if shell_test or jinja_path or m.group().startswith('[%')
                                    else m.group(), value)
            line = (shell_quoted if shell else quoted).sub(literal, line)
        if marker.search(line):
            print(path)
            break
PY_MARKERS
    }
    if ! leaks=$(scan_template_markers); then
        err "could not scan unrendered template markers"
    fi
    if [ -n "$leaks" ]; then
        err "unrendered template markers found in:"
        # Print one path per line for readability; indented so it groups under the FAIL.
        echo "$leaks" | sed 's/^/    /' >&2
    fi

    # ── 5. No secrets committed/sitting in the tree (gitleaks) ──────────
    # Matches test-template.sh: gitleaks is best-effort locally, but if it is
    # installed a finding is a hard failure.
    if have gitleaks; then
        if ! gitleaks detect --no-banner --redact --source .; then
            err "gitleaks reported findings"
        fi
    else
        echo "WARN: gitleaks not installed — skipping secrets scan"
    fi
fi

# ── 5a. Renovate config must match its recorded template baseline ───
# Unlike ordinary local customizations, stale Renovate keys silently disable
# dependency maintenance. Compare JSON values, keeping array order significant.
verify_renovate() (
    local work ref template tool canonical_source recorded_source remote_tag_object
    local recorded_commit boundary_commit skills_source_identity missing=0
    if [ ! -f .copier-answers.yml ]; then
        err "renovate.json: .copier-answers.yml with _commit is required"
        return 2
    fi
    for tool in jq yq copier git; do
        if ! have "$tool"; then
            err "renovate.json: required tool '$tool' missing for template comparison"
            missing=1
        fi
    done
    [ "$missing" -eq 0 ] || return 2
    if ! yq -e 'tag == "!!map"' .copier-answers.yml >/dev/null 2>&1; then
        err "renovate.json: .copier-answers.yml must parse as a YAML mapping"
        return 2
    fi
    work="$(mktemp -d "${TMPDIR:-/tmp}/verify-renovate.XXXXXX")" || return 2
    trap 'chmod -R u+w "$work" 2>/dev/null || true; rm -rf "$work"' EXIT
    ref="$(yq -r '._commit // ""' .copier-answers.yml)" || return 2
    if [ -z "$ref" ]; then
        err "renovate.json: .copier-answers.yml has no _commit"
        return 2
    fi
    # An explicit checkout is prepared by the guarded-update caller (or a
    # hermetic fixture). Ordinary audits must snapshot only canonical source.
    canonical_source=https://github.com/evanharmon1/harmon-init
    template="${HARMON_INIT:-}"
    if [ "${HARMON_INIT+x}" != x ]; then
        recorded_source="$(yq -r '._src_path // ""' .copier-answers.yml)" || return 2
        case "$recorded_source" in
        "$canonical_source" | "$canonical_source.git" | gh:evanharmon1/harmon-init) ;;
        *)
            err "renovate.json: recorded _src_path is not canonical harmon-init"
            return 2
            ;;
        esac
    elif [ ! -d "$template" ]; then
        err "renovate.json: prepared HARMON_INIT checkout is missing"
        return 2
    fi
    if [ -n "${HARMON_INIT_RECORDED_COMMIT:-}" ]; then
        if ! grep -Eq '^[0-9a-fA-F]{40}$' <<<"$HARMON_INIT_RECORDED_COMMIT"; then
            err "renovate.json: HARMON_INIT_RECORDED_COMMIT must be a 40-character commit"
            return 2
        fi
        ref="$HARMON_INIT_RECORDED_COMMIT"
    fi
    if [ "${HARMON_INIT+x}" != x ]; then
        if [ "$ref" = HEAD ]; then
            err "renovate.json: recorded _commit must not be HEAD for a guarded audit"
            return 2
        fi
        remote_tag_object=""
        if grep -Eq '^[0-9a-fA-F]{40}$' <<<"$ref"; then
            :
        elif grep -Eq '^[0-9a-fA-F]{7,39}$' <<<"$ref"; then
            err "renovate.json: abbreviated recorded commits are not accepted"
            return 2
        else
            if [ "${ACCEPT_LEGACY_BASELINE:-}" != true ]; then
                err "renovate.json: tag-valued baseline requires maintainer-approved ACCEPT_LEGACY_BASELINE=true"
                return 2
            fi
            if ! remote_tag_object="$(git ls-remote --exit-code "$canonical_source" "refs/tags/$ref" |
                awk 'NR == 1 { print $1 }')" || [ -z "$remote_tag_object" ]; then
                err "renovate.json: recorded tag is not present on canonical harmon-init"
                return 2
            fi
        fi
        template="$work/guarded-template"
        if ! git clone --no-checkout "$canonical_source" "$template" >/dev/null 2>&1; then
            err "renovate.json: cannot snapshot canonical harmon-init"
            return 2
        fi
        if [ -n "$remote_tag_object" ] &&
            [ "$(git -C "$template" rev-parse "refs/tags/$ref")" != "$remote_tag_object" ]; then
            err "renovate.json: recorded tag changed during guarded audit preparation"
            return 2
        fi
        recorded_commit="$(git -C "$template" rev-parse --verify -q "$ref^{commit}")" || {
            err "renovate.json: recorded baseline is not a commit in canonical harmon-init"
            return 2
        }
        if ! git -C "$template" merge-base --is-ancestor "$recorded_commit" origin/main; then
            err "renovate.json: recorded baseline is not on canonical origin/main"
            return 2
        fi
        boundary_commit="$(git -C "$template" rev-parse --verify -q 'v3.0.0^{commit}')" || {
            err "renovate.json: cannot resolve the v3 migration boundary"
            return 2
        }
        if ! git -C "$template" merge-base --is-ancestor "$boundary_commit" "$recorded_commit"; then
            err "renovate.json: recorded baseline predates v3; use adoption mode"
            return 2
        fi
        if git -C "$template" cat-file -e "$recorded_commit:.gitmodules" 2>/dev/null; then
            err "renovate.json: guarded audits do not support template submodules (.gitmodules)"
            return 2
        fi
        if ! git -C "$template" checkout --detach "$recorded_commit" >/dev/null 2>&1 ||
            ! git -C "$template" remote remove origin || ! chmod -R a-w "$template"; then
            err "renovate.json: cannot freeze the guarded template checkout"
            return 2
        fi
        ref="$recorded_commit"
    fi
    # Freeze even a prepared checkout's tag before passing it to Copier.
    ref="$(git -C "$template" rev-parse --verify -q "$ref^{commit}")" || {
        err "renovate.json: cannot resolve recorded template ref to a commit"
        return 2
    }
    if ! yq 'with_entries(select((.key | test("^_") | not) and (.value != null)))' \
        .copier-answers.yml >"$work/answers.yml"; then
        err "renovate.json: cannot read recorded template answers"
        return 2
    fi
    # Never run template post-generation tasks during this read-only audit.
    if ! copier copy "$template" "$work/render" --vcs-ref="$ref" --trust \
        --defaults --skip-tasks --data-file "$work/answers.yml" \
        --data git_init=false --data github_remote_create=false \
        --data github_release_init=false --data run_task_install=false \
        --data bunch_add=false --data obsidian_project_add=false >"$work/render.log" 2>&1; then
        err "renovate.json: template render failed at _commit=$ref"
        return 2
    fi
    if [ -f renovate.json ] && ! jq -S -e 'if type == "object" then . else error("expected object") end' \
        renovate.json >"$work/actual.json"; then
        err "renovate.json: invalid JSON object"
        return 1
    fi
    if ! jq -S -e 'if type == "object" then . else error("expected object") end' \
        "$work/render/renovate.json" >"$work/expected.json"; then
        err "renovate.json: template render at _commit=$ref lacks a valid config"
        return 2
    fi
    if [ ! -f renovate.json ]; then
        err "renovate.json: invalid JSON object"
        return 1
    fi
    # A skills source uses its own native links, not its consumer sync job.
    # Prove BOTH repository identity and that layout before changing only the
    # expected self-sync manager and consumer note. Actual JSON is never edited;
    # every other key, value and array position still owes exact comparison.
    if [ -f .skills-sync.yaml ] && [ ! -L .skills-sync.yaml ]; then
        if ! have python3 ||
            ! yq -o=json '.' .skills-sync.yaml >"$work/skills-source.json" ||
            ! yq -o=json '.' .copier-answers.yml >"$work/source-answers.json"; then
            err "renovate.json: cannot inspect skills-source identity"
            return 2
        fi
        if ! skills_source_identity="$(
            python3 -I - "$work/skills-source.json" \
                "$work/source-answers.json" <<'PY_SKILLS_SOURCE'
import json
from pathlib import Path
import re
import subprocess
import sys


def github_repository(value):
    if not isinstance(value, str):
        return None
    match = re.fullmatch(
        r"(?:https://github\.com/|ssh://git@github\.com/|git@github\.com:)?"
        r"([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?", value)
    return match.group(1).lower() if match else None


def skills_source(manifest, answers):
    if not isinstance(manifest, dict) or not isinstance(answers, dict):
        return
    source = manifest.get('source')
    if not isinstance(source, dict):
        return
    identity = github_repository(source.get('repo'))
    owner, name = answers.get('github_org'), answers.get('project_slug')
    if not identity or not isinstance(owner, str) or not isinstance(name, str):
        return
    if github_repository(owner + '/' + name) != identity:
        return
    remote = subprocess.run(['git', 'remote', 'get-url', 'origin'],
                            text=True, capture_output=True)
    if remote.returncode == 0 and github_repository(remote.stdout.strip()) != identity:
        return
    destination = manifest.get('dest')
    if not isinstance(destination, str) or Path(destination).is_absolute():
        return
    root = Path.cwd().resolve()
    try:
        native = (root / 'ai/skills').resolve(strict=True)
        dest = (root / destination).resolve(strict=True)
        if not native.is_dir() or not native.is_relative_to(root) or not dest.is_relative_to(root):
            return
        stamp = dest / '.SKILLS_PROVENANCE'
        if stamp.exists() or stamp.is_symlink():
            return
        linked = (dest.is_relative_to(native) and any(dest.rglob('SKILL.md'))) or any(
            entry.is_symlink() and entry.resolve(strict=True).is_relative_to(native)
            and (entry / 'SKILL.md').is_file() for entry in dest.iterdir())
        if not linked:
            return
    except (OSError, RuntimeError):
        return
    return identity


identity = skills_source(json.loads(Path(sys.argv[1]).read_text()),
                         json.loads(Path(sys.argv[2]).read_text()))
if identity:
    print(identity)
PY_SKILLS_SOURCE
        )"; then
            err "renovate.json: skills-source comparison preparation failed"
            return 2
        fi
        if [ -n "$skills_source_identity" ]; then
            jq -S --arg repo "$skills_source_identity" \
                --arg consumer 'After approving this update, run `task sync:skills` and push the refreshed `.claude/skills/` as a separate commit; do not amend Renovate'\''s commit.' \
                --arg note 'This repository is the skills source and uses source dogfood links. Keep those links intact; do not self-vendor. A consumer pin-and-sync refresh does not apply here.' '
                if (.customManagers | type) == "array" and
                   ([.customManagers[] | select(.managerFilePatterns == ["/\\.skills-sync\\.ya?ml/"])] | length) == 1
                then .customManagers |= map(select(.managerFilePatterns != ["/\\.skills-sync\\.ya?ml/"])) |
                     if .customManagers == [] then del(.customManagers) else . end
                else . end |
                if (.packageRules | type) == "array" and
                   ([.packageRules[] | select(.matchManagers == ["custom.regex"] and
                       .matchPackageNames == [$repo] and .prBodyNotes == [$consumer])] | length) == 1
                then .packageRules |= map(if .matchManagers == ["custom.regex"] and
                     .matchPackageNames == [$repo] and .prBodyNotes == [$consumer]
                     then .prBodyNotes = [$note] else . end)
                else . end
            ' "$work/expected.json" >"$work/normalized.json" || return 2
            mv "$work/normalized.json" "$work/expected.json" || return 2
        fi
    fi
    if ! cmp -s "$work/actual.json" "$work/expected.json"; then
        # Include container paths as well as leaves so empty objects, absent
        # keys, nulls and array-length changes cannot disappear from the report.
        jq -nr --slurpfile actual "$work/actual.json" \
            --slurpfile expected "$work/expected.json" '
            $actual[0] as $a | $expected[0] as $e |
            [ $a | paths ] as $ap | [ $e | paths ] as $ep |
            ($ap + $ep | unique)[] as $p |
            select(($a | try getpath($p) catch null) !=
                ($e | try getpath($p) catch null) or
                ($ap | any(. == $p)) != ($ep | any(. == $p))) |
            $p | tojson' >"$work/keys"
        err "renovate.json: semantic drift from template at _commit=$ref"
        while IFS= read -r key; do
            echo "    renovate.json key $key differs" >&2
        done <"$work/keys"
        return 1
    fi
)
renovate_compare=0
renovate_status=0
if [ -L renovate.json ]; then
    err "renovate.json: symlinked or dangling config is a structural failure"
    renovate_status=1
elif [ -f renovate.json ]; then
    # A present config always owes a baseline, even without an answers file.
    renovate_compare=1
elif [ -f .copier-answers.yml ]; then
    # Minimal non-Renovate fixtures have answers but no template baseline.
    # A recorded baseline, however, must detect a missing Renovate config.
    if ! have yq; then
        err "renovate.json: yq is required to inspect the recorded template baseline"
        renovate_status=2
    elif ! yq -e 'tag == "!!map"' .copier-answers.yml >/dev/null 2>&1; then
        err "renovate.json: .copier-answers.yml must parse as a YAML mapping"
        renovate_status=2
    elif renovate_has_commit="$(yq -r 'has("_commit")' .copier-answers.yml)"; then
        if [ "$renovate_has_commit" = true ]; then
            renovate_compare=1
        else
            renovate_status=2
        fi
    else
        err "renovate.json: cannot inspect .copier-answers.yml template baseline"
        renovate_status=2
    fi
else
    renovate_status=2
fi
if [ "$renovate_compare" -eq 1 ]; then
    renovate_rc=0
    verify_renovate || renovate_rc=$?
    if [ "$renovate_rc" -ne 0 ]; then
        err "renovate.json template comparison failed"
        renovate_status="$renovate_rc"
    fi
fi
if [ "${renovate_only:-0}" -eq 1 ]; then
    if [ "$renovate_status" -eq 2 ] && [ "$renovate_compare" -eq 0 ] && [ "$fail" -eq 0 ]; then
        err "renovate.json: no config or recorded template baseline"
    fi
    exit "$renovate_status"
fi
if [ ! -L renovate.json ] && [ -f renovate.json ]; then
    # Prefer an installed validator; npx is the documented Renovate entrypoint
    # for consumers that do not install the package globally.
    renovate_validator=()
    if have renovate-config-validator; then
        renovate_validator=(renovate-config-validator)
    elif have npx; then
        renovate_validator=(npx --yes --package renovate -- renovate-config-validator)
    fi
    if [ "${#renovate_validator[@]}" -eq 0 ]; then
        err "renovate.json: renovate-config-validator or npx is required"
    elif ! "${renovate_validator[@]}" --strict renovate.json; then
        err "renovate.json: strict validation failed (invalid config or migration-needed drift)"
    fi
fi

# ── 6. Template-owned file content drift (advisory) ─────────────────
# Renders harmon-init from this repo's .copier-answers.yml and diffs the
# template-owned file set (see diff-template.sh / template-owned-files.txt).
# Advisory here — some drift is legitimate local customization, and the
# update/audit modes review and reconcile it. After a `copier update` it should
# show only intentional customizations.
diff_tool="$(dirname "$0")/diff-template.sh"
if [ -f .copier-answers.yml ] && [ -x "$diff_tool" ] && have copier && have yq; then
    if ! "$diff_tool" . >/dev/null 2>&1; then
        echo "WARN: template-owned files differ from a fresh harmon-init render —" >&2
        echo "      review with $diff_tool --show . and reconcile (mode-update.md /" >&2
        echo "      mode-audit.md drift class K). Legit customizations are expected." >&2
    fi
fi

# ── 7. CODEOWNERS must not lose owners on adopt (access-control regression) ─
# CODEOWNERS is rendered from the single `code_owner` answer (`* @owner`), so a
# Path-B adopt over a repo with MORE owners (or a team) silently drops them — an
# access-control change that must be surfaced and confirmed, never auto-applied.
# harmon-init also freezes CODEOWNERS via _skip_if_exists; this is the belt to
# that suspenders (and catches a hand-overwritten CODEOWNERS too). Compare the
# @owners in the pre-adopt CODEOWNERS (on `main`) against the current one. An
# intentional migration is acknowledged only with an exact
# `--ack-codeowner-change @old=@new` mapping: @old must truly be dropped and
# @new must be present now. Extra/stale mappings fail, so this cannot become a
# blanket bypass. Skip cleanly only when there is no main or not a git tree.
co=".github/CODEOWNERS"
codeowners_compared=0
if git rev-parse --is-inside-work-tree >/dev/null 2>&1 &&
    git cat-file -e "main:$co" 2>/dev/null; then
    codeowners_compared=1
    # LC_ALL=C on the producers AND the consumer: `comm` re-derives the ordering
    # its inputs must already be in, so both sides have to agree on collation,
    # and owner tokens carry `_`/`-`/`/`, which UTF-8 locales order differently
    # than byte value does.
    before="$(git show "main:$co" 2>/dev/null | grep -oE '@[A-Za-z0-9_/-]+' | LC_ALL=C sort -u)"
    if [ -f "$co" ]; then
        after="$(grep -oE '@[A-Za-z0-9_/-]+' "$co" 2>/dev/null | LC_ALL=C sort -u)"
    else
        after=""
    fi
    dropped="$(LC_ALL=C comm -23 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep -v '^$' || true)"
    acknowledged_old=""
    if [ "$codeowner_ack_count" -gt 0 ]; then
        for ack in "${codeowner_acks[@]}"; do
            old="${ack%%=*}"
            new="${ack#*=}"
            if ! grep -qxF "$old" <<<"$before"; then
                err "CODEOWNERS acknowledgement is stale: $old was not present on main"
                continue
            fi
            if ! grep -qxF "$old" <<<"$dropped"; then
                err "CODEOWNERS acknowledgement is extra: $old was not actually dropped"
                continue
            fi
            if ! grep -qxF "$new" <<<"$after"; then
                err "CODEOWNERS acknowledgement is not materialized: replacement $new is absent"
                continue
            fi
            if grep -qxF "$old" <<<"$acknowledged_old"; then
                err "CODEOWNERS owner acknowledged more than once: $old"
                continue
            fi
            acknowledged_old="${acknowledged_old}${old}
"
            echo "ACK: intentional CODEOWNERS migration $old -> $new"
        done
    fi

    unacknowledged=""
    for owner in $dropped; do
        if ! grep -qxF "$owner" <<<"$acknowledged_old"; then
            unacknowledged="${unacknowledged}${owner}
"
        fi
    done
    if [ -n "$unacknowledged" ]; then
        err "CODEOWNERS dropped owner(s) present on main without an exact migration acknowledgement: $(printf '%s ' $unacknowledged)— restore them, or repeat --ack-codeowner-change @old=@new for each intentional migration after confirming it with the user."
    fi
fi
if [ "$codeowner_ack_count" -gt 0 ] && [ "$codeowners_compared" -eq 0 ]; then
    err "CODEOWNERS acknowledgement supplied, but main has no comparable .github/CODEOWNERS"
fi

# ── Result ──────────────────────────────────────────────────────────
if [ "$fail" -ne 0 ]; then
    echo "verify-applied: FAILED — checks that did not pass:" >&2
    printf '%s' "$fail_msgs" >&2
    exit 1
fi
echo "verify-applied: PASS"
