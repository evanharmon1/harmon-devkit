#!/usr/bin/env bash
# session-preflight.sh — shared read-only session preflight for /kickoff and /orchestrate.
#
# Checks six host/repo conditions, each bounded by its own timeout, and prints
# every result with one explicit label:
#   [blocker]         — dispatching lanes would fail or be refused (exits 1)
#   [warning]         — reported, never blocks dispatch (exits 0)
#   [info]            — plain information, never blocks dispatch (exits 0)
#   [could not check] — check could not run; neither clean nor a blocker (exits 0)
#   [ok]              — check ran and found no issue (exits 0)
#
# Read-only by construction: writes nothing to GitHub, the repository, or any
# slate directory. Works in harmon-devkit's source tree and in consumer repos
# where skills are vendored flat under .agents/skills/ or .claude/skills/.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: session-preflight.sh [OPTIONS]

Shared read-only session preflight for /kickoff and /orchestrate.

Options:
  --repo [HOST/]OWNER/REPO  Target GitHub repository (defaults to gh repo resolution)
  --repo-root DIR           Repository root (defaults to git toplevel, else PWD)
  --slate ID                Slate ID to inspect for locks (default: list held locks as info)
  --session ID              Current session ID (compared against slate lock holder)
  --harness NAME            Harness login to verify (repeatable or comma-separated)
  --timeout SECS            Per-check timeout in seconds (positive integer, default: 5)
  --no-network              Skip network-requiring probes (reported as could not check)
  -h, --help                Show this help message

Exit codes:
  0  No blockers found (ok, warning, info, and/or could not check only)
  1  One or more blockers found
  2  Invalid usage
EOF
}

# Resolve physical skill paths so sibling assets work through symlinks and in
# flattened consumer installations (.agents/skills/, .claude/skills/).
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SKILL_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
SUPPORT_DIR=""
if [ -d "${SKILL_DIR}/../dev-flow-support/assets" ]; then
    SUPPORT_DIR="$(cd -- "${SKILL_DIR}/../dev-flow-support/assets" && pwd -P)"
fi
RUN_RECORD_MJS=""
if [ -n "${SUPPORT_DIR}" ] && [ -f "${SUPPORT_DIR}/run-record.mjs" ]; then
    RUN_RECORD_MJS="${SUPPORT_DIR}/run-record.mjs"
fi

TARGET_REPO=""
REPO_ROOT=""
SLATE_ID=""
SESSION_ID=""
CHECK_TIMEOUT="${SESSION_PREFLIGHT_TIMEOUT:-5}"
NO_NETWORK=0
HARNESSES=()

add_harness_arg() {
    local raw="$1" item old_ifs="${IFS}"
    IFS=','
    for item in $raw; do
        item="$(printf '%s' "${item}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [ -n "${item}" ] && HARNESSES+=("${item}")
    done
    IFS="${old_ifs}"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
    --repo)
        [ "$#" -ge 2 ] || {
            echo "session-preflight: --repo requires a value" >&2
            exit 2
        }
        TARGET_REPO="$2"
        shift 2
        ;;
    --repo-root)
        [ "$#" -ge 2 ] || {
            echo "session-preflight: --repo-root requires a value" >&2
            exit 2
        }
        REPO_ROOT="$2"
        shift 2
        ;;
    --slate)
        [ "$#" -ge 2 ] || {
            echo "session-preflight: --slate requires a value" >&2
            exit 2
        }
        SLATE_ID="$2"
        shift 2
        ;;
    --session)
        [ "$#" -ge 2 ] || {
            echo "session-preflight: --session requires a value" >&2
            exit 2
        }
        SESSION_ID="$2"
        shift 2
        ;;
    --harness)
        [ "$#" -ge 2 ] || {
            echo "session-preflight: --harness requires a value" >&2
            exit 2
        }
        add_harness_arg "$2"
        shift 2
        ;;
    --timeout)
        [ "$#" -ge 2 ] || {
            echo "session-preflight: --timeout requires a value" >&2
            exit 2
        }
        CHECK_TIMEOUT="$2"
        shift 2
        ;;
    --no-network)
        NO_NETWORK=1
        shift
        ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        echo "session-preflight: unknown option: $1" >&2
        usage >&2
        exit 2
        ;;
    esac
done

case "${CHECK_TIMEOUT}" in
'' | *[!0-9]*)
    echo "session-preflight: --timeout must be a positive integer (got: ${CHECK_TIMEOUT})" >&2
    exit 2
    ;;
esac
if [ "$((10#${CHECK_TIMEOUT}))" -le 0 ]; then
    echo "session-preflight: --timeout must be a positive integer (got: ${CHECK_TIMEOUT})" >&2
    exit 2
fi
CHECK_TIMEOUT="$((10#${CHECK_TIMEOUT}))"

if [ -z "${REPO_ROOT}" ]; then
    if REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)"; then
        REPO_ROOT="$(cd -- "${REPO_ROOT}" && pwd -P)"
    else
        REPO_ROOT="$(pwd -P)"
    fi
else
    if [ ! -d "${REPO_ROOT}" ]; then
        echo "session-preflight: --repo-root does not exist: ${REPO_ROOT}" >&2
        exit 2
    fi
    REPO_ROOT="$(cd -- "${REPO_ROOT}" && pwd -P)"
fi

# ── Reporting counters and helpers ──────────────────────────────────────────

BLOCKERS=0
WARNINGS=0
UNCHECKED=0
OK_COUNT=0

emit_blocker() {
    BLOCKERS=$((BLOCKERS + 1))
    printf '[blocker] %s: %s\n' "$1" "$2"
    return 0
}

emit_warning() {
    WARNINGS=$((WARNINGS + 1))
    printf '[warning] %s: %s\n' "$1" "$2"
    return 0
}

emit_info() {
    printf '[info] %s: %s\n' "$1" "$2"
    return 0
}

emit_unknown() {
    UNCHECKED=$((UNCHECKED + 1))
    printf '[could not check] %s: %s\n' "$1" "$2"
    return 0
}

emit_ok() {
    OK_COUNT=$((OK_COUNT + 1))
    printf '[ok] %s: %s\n' "$1" "$2"
    return 0
}

to_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

resolve_common_git_dir() {
    local common_rel=""
    common_rel="$(git -C "${REPO_ROOT}" rev-parse --git-common-dir 2>/dev/null)" || return 1
    case "${common_rel}" in
    /*) (cd -- "${common_rel}" && pwd -P) ;;
    *) (cd -- "${REPO_ROOT}/${common_rel}" && pwd -P) ;;
    esac
}

# ── Bounded command runner ──────────────────────────────────────────────────

TIMEOUT_BIN=""
if [ -n "${SESSION_PREFLIGHT_TIMEOUT_BIN:-}" ]; then
    TIMEOUT_BIN="${SESSION_PREFLIGHT_TIMEOUT_BIN}"
elif command -v timeout >/dev/null 2>&1; then
    TIMEOUT_BIN="timeout"
elif command -v gtimeout >/dev/null 2>&1; then
    TIMEOUT_BIN="gtimeout"
fi

TIMEOUT_KILL_AFTER=no
if [ -n "${TIMEOUT_BIN}" ] && "${TIMEOUT_BIN}" -k 1 1 true >/dev/null 2>&1; then
    TIMEOUT_KILL_AFTER=yes
fi

# run_bounded SECS CMD [ARGS...]
# Captures stdout and stderr into unlinked temp files so a surviving descendant
# cannot hold a command-substitution pipe open past the deadline. Closes stdin.
run_bounded() {
    local secs="$1" out_file err_file flag_file
    shift
    out_file="$(mktemp "${TMPDIR:-/tmp}/session-preflight.XXXXXX")" || return 125
    err_file="$(mktemp "${TMPDIR:-/tmp}/session-preflight.XXXXXX")" || {
        rm -f "${out_file}"
        return 125
    }

    if [ -n "${TIMEOUT_BIN}" ]; then
        local bound=("${TIMEOUT_BIN}")
        if [ "${TIMEOUT_KILL_AFTER}" = yes ]; then
            bound+=(-k 1)
        fi
        bound+=("${secs}")
        (
            # shellcheck disable=SC2094
            exec 6>"${out_file}" 7<"${out_file}" 8>"${err_file}" 9<"${err_file}"
            rm -f "${out_file}" "${err_file}"
            rc=0
            "${bound[@]}" "$@" </dev/null >&6 2>&8 6>&- 7<&- 8>&- 9<&- || rc=$?
            cat <&7
            cat <&9 >&2
            exit "${rc}"
        )
        return
    fi

    flag_file="$(mktemp "${TMPDIR:-/tmp}/session-preflight.XXXXXX")" || {
        rm -f "${out_file}" "${err_file}"
        return 125
    }
    (
        # shellcheck disable=SC2094
        exec 6>"${out_file}" 7<"${out_file}" 8>"${err_file}" 9<"${err_file}"
        rm -f "${out_file}" "${err_file}"
        "$@" </dev/null >&6 2>&8 6>&- 7<&- 8>&- 9<&- &
        child_pid=$!
        (
            sleep "${secs}"
            if kill -0 "${child_pid}" 2>/dev/null; then
                printf '1\n' >"${flag_file}"
                kill -TERM "${child_pid}" 2>/dev/null || true
                sleep 1
                kill -KILL "${child_pid}" 2>/dev/null || true
            fi
        ) </dev/null >/dev/null 2>&1 &
        watchdog_pid=$!
        rc=0
        wait "${child_pid}" 2>/dev/null || rc=$?
        kill "${watchdog_pid}" 2>/dev/null || true
        wait "${watchdog_pid}" 2>/dev/null || true
        timed_out=0
        if [ -s "${flag_file}" ]; then
            timed_out=1
        fi
        rm -f "${flag_file}"
        cat <&7
        cat <&9 >&2
        if [ "${timed_out}" -eq 1 ]; then
            exit 124
        fi
        exit "${rc}"
    )
}

# ── Check 1: Devcontainer image staleness (warning) ─────────────────────────

check_devcontainer_image() {
    local script="${REPO_ROOT}/.devcontainer/scripts/check-image-staleness.sh"
    if [ ! -r "${script}" ]; then
        emit_unknown "devcontainer-image" ".devcontainer/scripts/check-image-staleness.sh not found"
        return 0
    fi
    local out="" rc=0
    out="$(run_bounded "${CHECK_TIMEOUT}" env DEVCONTAINER_STALENESS_ALWAYS=1 bash "${script}" 2>&1)" || rc=$?
    case "${rc}" in
    124 | 137)
        emit_unknown "devcontainer-image" "image staleness check timed out after ${CHECK_TIMEOUT}s"
        return 0
        ;;
    0) ;;
    *)
        emit_unknown "devcontainer-image" "check-image-staleness.sh failed (exit ${rc})"
        return 0
        ;;
    esac

    if grep -F "image is stale" <<<"${out}" >/dev/null; then
        local header="" items=""
        header="$(grep -F "image is stale" <<<"${out}" | head -n 1 | sed 's/^==> *//')"
        items="$(awk '/image is stale/ { on = 1; next } on && /^[[:space:]]+[^[:space:]]/ { gsub(/^[[:space:]]+|[[:space:]]+$/, ""); list = (list ? list ", " : "") $0 } END { print list }' <<<"${out}")"
        if [ -n "${items}" ]; then
            emit_warning "devcontainer-image" "${header} (${items})"
        else
            emit_warning "devcontainer-image" "${header}"
        fi
        return 0
    fi

    if grep -F "image staleness: no drift detected" <<<"${out}" >/dev/null; then
        emit_ok "devcontainer-image" "no drift detected"
        return 0
    fi

    if grep -E "image staleness unavailable|image staleness indeterminate|image inputs could not be verified" <<<"${out}" >/dev/null; then
        local msg=""
        msg="$(grep -E "image staleness unavailable|image staleness indeterminate|image inputs could not be verified" <<<"${out}" | head -n 1 | sed 's/^==> *//')"
        emit_unknown "devcontainer-image" "${msg}"
        return 0
    fi

    emit_unknown "devcontainer-image" "check-image-staleness.sh produced unrecognized output"
    return 0
}

# ── Check 2: GitHub token scopes (warning) ──────────────────────────────────

scope_remedy_for_auth() {
    local auth_out="$1"
    case "${auth_out}" in
    *"(GH_TOKEN)"*)
        printf '%s' "reissue GH_TOKEN with the missing scopes"
        return 0
        ;;
    *"(GITHUB_TOKEN)"*)
        printf '%s' "reissue GITHUB_TOKEN with the missing scopes"
        return 0
        ;;
    *"(GH_ENTERPRISE_TOKEN)"*)
        printf '%s' "reissue GH_ENTERPRISE_TOKEN with the missing scopes"
        return 0
        ;;
    *"(GITHUB_ENTERPRISE_TOKEN)"*)
        printf '%s' "reissue GITHUB_ENTERPRISE_TOKEN with the missing scopes"
        return 0
        ;;
    esac
    if [ "${FOREMAN_DEVCONTAINER:-}" = "bot" ]; then
        printf '%s' "bot profile: re-provision GH_TOKEN with the required permissions — never widen the current login here"
    elif [ "${FOREMAN_DEVCONTAINER:-}" = "agent" ]; then
        printf '%s' "agent posture: re-provision AGENT_GH_TOKEN with the required permissions — never widen the current login here"
    else
        printf '%s' "run: task setup:gh-scopes"
    fi
}

check_token_scopes() {
    if [ "${NO_NETWORK}" -eq 1 ]; then
        emit_unknown "token-scopes" "skipped (--no-network)"
        return 0
    fi
    if ! command -v gh >/dev/null 2>&1; then
        emit_unknown "token-scopes" "gh CLI not installed"
        return 0
    fi

    local helper="${REPO_ROOT}/scripts/gh-scopes.sh"
    if [ ! -r "${helper}" ]; then
        emit_unknown "token-scopes" "scripts/gh-scopes.sh not found"
        return 0
    fi

    local target_host=""
    if ! target_host="$(
        cd -- "${REPO_ROOT}" || exit 1
        export GH_SCOPES_ROOT="${REPO_ROOT}"
        # shellcheck disable=SC1090,SC1091
        . "${helper}" || exit 1
        declare -F gh_target_host >/dev/null || exit 1
        declare -F gh_scopes_missing >/dev/null || exit 1
        declare -F gh_scopes_human >/dev/null || exit 1
        gh_target_host
    )" || [ -z "${target_host}" ]; then
        emit_unknown "token-scopes" "scripts/gh-scopes.sh could not be loaded or lacks required scope helpers"
        return 0
    fi

    local out="" rc=0
    out="$(run_bounded "${CHECK_TIMEOUT}" gh auth status --active --hostname "${target_host}" 2>&1)" || rc=$?
    if [ "${rc}" -ne 0 ] && [ "${rc}" -ne 124 ] && [ "${rc}" -ne 137 ] && grep -i 'unknown flag' <<<"${out}" >/dev/null; then
        rc=0
        out="$(run_bounded "${CHECK_TIMEOUT}" gh auth status --hostname "${target_host}" 2>&1)" || rc=$?
    fi

    case "${rc}" in
    124 | 137)
        emit_unknown "token-scopes" "gh auth status timed out after ${CHECK_TIMEOUT}s"
        return 0
        ;;
    0) ;;
    *)
        emit_unknown "token-scopes" "gh auth status failed (exit ${rc}) — could not verify token scopes"
        return 0
        ;;
    esac

    local scopes_line=""
    scopes_line="$(grep -i 'token scopes:' <<<"${out}" | head -n 1 || true)"
    if [ -z "${scopes_line}" ]; then
        emit_unknown "token-scopes" "could not read token scopes from gh auth status"
        return 0
    fi
    if [ "${scopes_line#*"'"}" = "${scopes_line}" ]; then
        emit_unknown "token-scopes" "no OAuth scopes reported (fine-grained or App token)"
        return 0
    fi

    local missing=""
    if ! missing="$(
        cd -- "${REPO_ROOT}" || exit 1
        export GH_SCOPES_ROOT="${REPO_ROOT}"
        # shellcheck disable=SC1090,SC1091
        . "${helper}" || exit 1
        declare -F gh_scopes_missing >/dev/null || exit 1
        declare -F gh_scopes_human >/dev/null || exit 1
        m="$(gh_scopes_missing "${scopes_line}")" || exit 1
        if [ -n "${m}" ]; then
            gh_scopes_human "${m}"
        fi
    )"; then
        emit_unknown "token-scopes" "could not evaluate required scopes via scripts/gh-scopes.sh"
        return 0
    fi

    local remedy=""
    remedy="$(scope_remedy_for_auth "${out}")"
    if [ -n "${missing}" ]; then
        emit_warning "token-scopes" "missing ${missing} — ${remedy}"
        return 0
    fi

    if [ -f "${REPO_ROOT}/scripts/setup-github-project.sh" ]; then
        case "${scopes_line}" in
        *"'project'"*) ;;
        *"'read:project'"*)
            emit_warning "token-scopes" "'read:project' is read-only (lacks 'project') — ${remedy}"
            return 0
            ;;
        esac
    fi

    emit_ok "token-scopes" "required scopes present on ${target_host}"
    return 0
}

# ── Check 3: Slate lock (blocker only when --slate held by another session) ─

check_slate_locks() {
    local common_dir=""
    if ! common_dir="$(resolve_common_git_dir)"; then
        emit_unknown "slate-lock" "could not resolve git common directory"
        return 0
    fi
    if [ -z "${RUN_RECORD_MJS}" ] || ! command -v node >/dev/null 2>&1; then
        emit_unknown "slate-lock" "dev-flow-support/assets/run-record.mjs or node unavailable"
        return 0
    fi

    local slates=()
    if [ -n "${SLATE_ID}" ]; then
        slates+=("${SLATE_ID}")
    else
        local locks_dir="${common_dir}/dev-flow-v2/locks"
        if [ -d "${locks_dir}" ]; then
            local f
            for f in "${locks_dir}"/*.json; do
                [ -f "${f}" ] || continue
                slates+=("$(basename "${f}" .json)")
            done
        fi
    fi

    if [ "${#slates[@]}" -eq 0 ]; then
        emit_ok "slate-lock" "no active slate locks"
        emit_info "slate-lock" "contention over issues or a milestone is decided when the lock is acquired, not by this preflight"
        return 0
    fi

    local slate out rc parsed lock_session acquired_at
    for slate in "${slates[@]}"; do
        out=""
        rc=0
        out="$(
            cd -- "${REPO_ROOT}" &&
                run_bounded "${CHECK_TIMEOUT}" node "${RUN_RECORD_MJS}" lock status --slate "${slate}" 2>&1
        )" || rc=$?
        case "${rc}" in
        124 | 137)
            emit_unknown "slate-lock" "lock status for ${slate} timed out after ${CHECK_TIMEOUT}s"
            continue
            ;;
        0) ;;
        *)
            emit_unknown "slate-lock" "lock status for ${slate} failed (exit ${rc})"
            continue
            ;;
        esac

        if grep -Eq '^slate .* is unlocked$' <<<"${out}"; then
            emit_ok "slate-lock" "slate ${slate} is unlocked"
            continue
        fi

        parsed=""
        parsed="$(node -e '
            try {
                const lock = JSON.parse(process.argv[1]);
                if (typeof lock.session !== "string" || !lock.session) process.exit(1);
                const acquired = typeof lock.acquired_at === "string" ? lock.acquired_at : "unknown";
                console.log(lock.session + "\t" + acquired);
            } catch {
                process.exit(1);
            }
        ' "${out}" 2>/dev/null)" || {
            emit_unknown "slate-lock" "lock status for ${slate} returned unreadable output"
            continue
        }

        lock_session="${parsed%%$'\t'*}"
        acquired_at="${parsed#*$'\t'}"

        if [ -n "${SESSION_ID}" ] && [ "${lock_session}" = "${SESSION_ID}" ]; then
            emit_unknown "slate-lock" "slate ${slate} is held under this session name (${lock_session}, acquired ${acquired_at}); ownership not verified (the owner token is required)"
        elif [ -n "${SLATE_ID}" ]; then
            emit_blocker "slate-lock" "slate ${slate} is locked by session ${lock_session} (acquired ${acquired_at}) — see orchestrate/SKILL.md (Durable orchestrator state) for recovery"
        else
            emit_info "slate-lock" "slate ${slate} is locked by session ${lock_session} (acquired ${acquired_at}) — see orchestrate/SKILL.md (Durable orchestrator state) for recovery"
        fi
    done

    emit_info "slate-lock" "contention over issues or a milestone is decided when the lock is acquired, not by this preflight"
    return 0
}

# ── Check 4: Open pull requests behind their base (warning) ─────────────────

check_prs_behind_base() {
    if [ "${NO_NETWORK}" -eq 1 ]; then
        emit_unknown "prs-behind-base" "skipped (--no-network)"
        return 0
    fi
    if ! command -v gh >/dev/null 2>&1; then
        emit_unknown "prs-behind-base" "gh CLI not installed"
        return 0
    fi
    if ! command -v node >/dev/null 2>&1; then
        emit_unknown "prs-behind-base" "node is required to parse pull request compare responses"
        return 0
    fi

    local list_args=(pr list --state open --limit 100 --json "number,title,headRefName,baseRefName,headRefOid")
    local api_repo_prefix="repos/{owner}/{repo}"
    local api_host_args=()
    if [ -n "${TARGET_REPO}" ]; then
        list_args+=(--repo "${TARGET_REPO}")
        case "${TARGET_REPO}" in
        */*/*/* | /* | */ | *//*)
            emit_unknown "prs-behind-base" "invalid --repo value: ${TARGET_REPO}"
            return 0
            ;;
        */*/*)
            api_host_args=(--hostname "${TARGET_REPO%%/*}")
            api_repo_prefix="repos/${TARGET_REPO#*/}"
            ;;
        */*)
            api_repo_prefix="repos/${TARGET_REPO}"
            ;;
        *)
            emit_unknown "prs-behind-base" "invalid --repo value: ${TARGET_REPO}"
            return 0
            ;;
        esac
    fi

    local out="" rc=0
    out="$(
        cd -- "${REPO_ROOT}" &&
            run_bounded "${CHECK_TIMEOUT}" gh "${list_args[@]}" 2>&1
    )" || rc=$?
    case "${rc}" in
    124 | 137)
        emit_unknown "prs-behind-base" "gh pr list timed out after ${CHECK_TIMEOUT}s"
        return 0
        ;;
    0) ;;
    *)
        emit_unknown "prs-behind-base" "gh pr list failed (exit ${rc})"
        return 0
        ;;
    esac

    local parsed=""
    parsed="$(node -e '
        try {
            const prs = JSON.parse(process.argv[1]);
            if (!Array.isArray(prs)) process.exit(1);
            console.log("TOTAL\t" + prs.length);
            for (const pr of prs) {
                const num = pr && Number.isInteger(pr.number) ? String(pr.number) : "";
                const base = typeof (pr && pr.baseRefName) === "string" ? pr.baseRefName : "";
                const headRef = typeof (pr && pr.headRefName) === "string" ? pr.headRefName : "";
                const headOid = typeof (pr && pr.headRefOid) === "string" ? pr.headRefOid : "";
                const title = String((pr && pr.title) || "").replace(/[\t\r\n]+/g, " ");
                const encBase = base ? encodeURIComponent(base).replace(/%2F/g, "/") : "";
                console.log(["PR", num, base, encBase, headRef, headOid, title].join("\t"));
            }
        } catch {
            process.exit(1);
        }
    ' "${out}" 2>/dev/null)" || {
        emit_unknown "prs-behind-base" "could not parse gh pr list output"
        return 0
    }

    local total=0 truncated=0 behind_count=0 failed_count=0
    local kind num base enc_base head_ref head_oid title comp_out comp_rc behind_by
    while IFS=$'\t' read -r kind num base enc_base head_ref head_oid title; do
        case "${kind}" in
        TOTAL)
            total="${num}"
            if [ "${total}" -ge 100 ]; then
                truncated=1
                emit_unknown "prs-behind-base" "list truncated at limit (100); cannot confirm all open pull requests"
            fi
            ;;
        PR)
            if [ -z "${num}" ] || [ -z "${enc_base}" ] || ! grep -Eq '^[0-9a-fA-F]{40,64}$' <<<"${head_oid}"; then
                failed_count=$((failed_count + 1))
                emit_unknown "prs-behind-base" "#${num:-?} (${head_ref:-?}): missing baseRefName or valid headRefOid"
                continue
            fi
            comp_out=""
            comp_rc=0
            comp_out="$(
                cd -- "${REPO_ROOT}" &&
                    run_bounded "${CHECK_TIMEOUT}" gh api "${api_host_args[@]}" "${api_repo_prefix}/compare/${enc_base}...${head_oid}" 2>&1
            )" || comp_rc=$?
            case "${comp_rc}" in
            124 | 137)
                failed_count=$((failed_count + 1))
                emit_unknown "prs-behind-base" "#${num} (${head_ref}): compare timed out after ${CHECK_TIMEOUT}s"
                continue
                ;;
            0) ;;
            *)
                failed_count=$((failed_count + 1))
                emit_unknown "prs-behind-base" "#${num} (${head_ref}): compare failed (exit ${comp_rc})"
                continue
                ;;
            esac

            behind_by=""
            behind_by="$(node -e '
                try {
                    const c = JSON.parse(process.argv[1]);
                    if (typeof c.behind_by !== "number" || !Number.isInteger(c.behind_by) || c.behind_by < 0) process.exit(1);
                    const baseSha = c && c.base_commit && c.base_commit.sha;
                    if (typeof baseSha !== "string" || !/^[0-9a-fA-F]{40,64}$/.test(baseSha)) process.exit(1);
                    console.log(String(c.behind_by));
                } catch {
                    process.exit(1);
                }
            ' "${comp_out}" 2>/dev/null)" || {
                failed_count=$((failed_count + 1))
                emit_unknown "prs-behind-base" "#${num} (${head_ref}): compare payload missing valid behind_by or base_commit.sha"
                continue
            }

            if [ "${behind_by}" -gt 0 ]; then
                behind_count=$((behind_count + 1))
                emit_warning "prs-behind-base" "#${num} (${head_ref} behind ${base} by ${behind_by}): ${title}"
            fi
            ;;
        esac
    done <<<"${parsed}"

    if [ "${truncated}" -eq 0 ] && [ "${failed_count}" -eq 0 ] && [ "${behind_count}" -eq 0 ]; then
        emit_ok "prs-behind-base" "no open pull requests behind base (${total} open compared)"
    fi
    return 0
}

# ── Check 5: Leftover watcher process (warning) ─────────────────────────────

check_leftover_watcher() {
    local common_dir=""
    if ! common_dir="$(resolve_common_git_dir)"; then
        emit_unknown "leftover-watcher" "could not resolve git common directory"
        return 0
    fi
    if ! command -v ps >/dev/null 2>&1; then
        emit_unknown "leftover-watcher" "ps is not installed"
        return 0
    fi

    local ps_out="" ps_rc=0
    ps_out="$(run_bounded "${CHECK_TIMEOUT}" ps -eo pid=,args= 2>/dev/null)" || ps_rc=$?
    case "${ps_rc}" in
    124 | 137)
        emit_unknown "leftover-watcher" "ps timed out after ${CHECK_TIMEOUT}s"
        return 0
        ;;
    0) ;;
    *)
        emit_unknown "leftover-watcher" "could not inspect running processes (exit ${ps_rc})"
        return 0
        ;;
    esac

    local slates_prefix="${common_dir}/dev-flow-v2/slates/"
    local locks_dir="${common_dir}/dev-flow-v2/locks"
    local candidates=""
    candidates="$(awk -v self="$$" '
        {
            pid = $1
            if (pid == self) next
            cmd = $0
            sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", cmd)
            if (index(cmd, "session-preflight.sh") > 0) next
            if (index(cmd, "test-lane-watch.sh") > 0) next
            if (cmd !~ /(^|[\/[:space:]])lane-watch\.sh([[:space:]]|$)/) next
            sf = ""
            n = split(cmd, tok, /[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                if (tok[i] == "--state-file" && i < n) {
                    sf = tok[i + 1]
                    break
                }
                if (substr(tok[i], 1, 13) == "--state-file=") {
                    sf = substr(tok[i], 14)
                    break
                }
            }
            if (sf != "") {
                print pid "\t" sf
            }
        }
    ' <<<"${ps_out}")"

    local found=0 wpid sf sf_dir sf_norm rest slate
    while IFS=$'\t' read -r wpid sf; do
        [ -n "${wpid}" ] && [ -n "${sf}" ] || continue
        sf_dir="$(dirname -- "${sf}")"
        if [ -d "${sf_dir}" ]; then
            sf_norm="$(cd -- "${sf_dir}" && pwd -P)/$(basename -- "${sf}")"
        else
            sf_norm="${sf}"
        fi
        case "${sf_norm}" in
        "${slates_prefix}"*)
            rest="${sf_norm#"${slates_prefix}"}"
            case "${rest}" in
            */*) ;;
            *) continue ;;
            esac
            slate="${rest%%/*}"
            case "${slate}" in
            '' | '.' | '..') continue ;;
            esac
            if [ ! -e "${locks_dir}/${slate}.json" ]; then
                found=$((found + 1))
                emit_warning "leftover-watcher" "pid ${wpid} watching unlocked slate ${slate}"
            fi
            ;;
        esac
    done <<<"${candidates}"

    if [ "${found}" -eq 0 ]; then
        emit_ok "leftover-watcher" "no leftover watcher processes for unlocked slates"
    fi
    return 0
}

# ── Check 6: Named harness login (blocker when probed harness logged out) ───

check_single_harness() {
    local requested="$1" norm out rc compact lower_out
    norm="$(to_lower "${requested}")"

    case "${norm}" in
    claude-code)
        if ! command -v claude >/dev/null 2>&1; then
            emit_blocker "harness-login (${requested})" "CLI 'claude' is not installed"
            return 0
        fi
        out=""
        rc=0
        out="$(run_bounded "${CHECK_TIMEOUT}" claude auth status --json 2>/dev/null)" || rc=$?
        compact="$(printf '%s' "${out}" | tr -d ' \n\r\t')"
        case "${compact}" in
        *'"loggedIn":true'*)
            emit_ok "harness-login (${requested})" "logged in"
            ;;
        *'"loggedIn":false'*)
            emit_blocker "harness-login (${requested})" "not logged in — run: claude auth login"
            ;;
        *)
            case "${rc}" in
            124 | 137)
                emit_unknown "harness-login (${requested})" "auth status timed out after ${CHECK_TIMEOUT}s"
                ;;
            *)
                emit_unknown "harness-login (${requested})" "auth status reported nothing readable (exit ${rc})"
                ;;
            esac
            ;;
        esac
        ;;
    codex-cli)
        if ! command -v codex >/dev/null 2>&1; then
            emit_blocker "harness-login (${requested})" "CLI 'codex' is not installed"
            return 0
        fi
        out=""
        rc=0
        out="$(run_bounded "${CHECK_TIMEOUT}" codex login status 2>&1)" || rc=$?
        case "${rc}" in
        0)
            emit_ok "harness-login (${requested})" "logged in"
            ;;
        124 | 137)
            emit_unknown "harness-login (${requested})" "login status timed out after ${CHECK_TIMEOUT}s"
            ;;
        *)
            lower_out="$(to_lower "${out}")"
            case "${lower_out}" in
            *"not logged in"*)
                emit_blocker "harness-login (${requested})" "not logged in — run: codex login"
                ;;
            *)
                emit_unknown "harness-login (${requested})" "login status failed (exit ${rc})"
                ;;
            esac
            ;;
        esac
        ;;
    *)
        emit_unknown "harness-login (${requested})" "preflight does not probe login for harness '${requested}'"
        ;;
    esac
    return 0
}

check_harness_logins() {
    if [ "${#HARNESSES[@]}" -eq 0 ]; then
        emit_ok "harness-login" "no named harnesses requested"
        return 0
    fi
    local h
    for h in "${HARNESSES[@]}"; do
        check_single_harness "${h}"
    done
    return 0
}

# ── Main ────────────────────────────────────────────────────────────────────

check_devcontainer_image
check_token_scopes
check_slate_locks
check_prs_behind_base
check_leftover_watcher
check_harness_logins

printf 'Summary: blockers=%d warnings=%d could_not_check=%d ok=%d\n' \
    "${BLOCKERS}" "${WARNINGS}" "${UNCHECKED}" "${OK_COUNT}"

if [ "${BLOCKERS}" -gt 0 ]; then
    exit 1
fi
exit 0
