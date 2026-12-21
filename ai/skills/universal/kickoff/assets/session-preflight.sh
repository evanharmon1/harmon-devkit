#!/usr/bin/env bash
# session-preflight.sh — shared read-only session preflight for /kickoff and /orchestrate.
#
# Checks six host/repo conditions, each bounded by its own timeout, and prints
# every result with one explicit label:
#   [blocker]         — dispatching lanes would fail or be unsafe (exits 1)
#   [warning]         — reported, never blocks dispatch (exits 0)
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
  --repo OWNER/REPO    Target GitHub repository (defaults to origin remote)
  --repo-root DIR      Repository root (defaults to git toplevel, else PWD)
  --slate ID           Slate ID to inspect for locks (default: all active locks)
  --session ID         Current session ID (treats own slate lock as clean)
  --harness NAME       Harness login to verify (repeatable or comma-separated)
  --timeout SECS       Per-check timeout in seconds (default: 5)
  --no-network         Skip network-requiring probes (reported as could not check)
  -h, --help           Show this help message

Exit codes:
  0  No blockers found (ok, warning, and/or could not check only)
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
    local raw="$1" item
    local old_ifs="${IFS}"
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
'' | *[!0-9]* | 0)
    echo "session-preflight: --timeout must be a positive integer (got: ${CHECK_TIMEOUT})" >&2
    exit 2
    ;;
esac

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
# Falls back to a shell watchdog when neither timeout nor gtimeout is present.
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

    # Portable fallback when timeout(1)/gtimeout(1) is absent.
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

# ── Repository and host resolution ──────────────────────────────────────────

resolve_remote_url() {
    local remote=""
    if git -C "${REPO_ROOT}" remote 2>/dev/null | grep -x origin >/dev/null; then
        remote=origin
    else
        remote="$(git -C "${REPO_ROOT}" remote 2>/dev/null | sed -n '1p')"
    fi
    [ -n "${remote}" ] || return 1
    git -C "${REPO_ROOT}" remote get-url "${remote}" 2>/dev/null
}

resolve_target_host() {
    local url="" authority="" host=""
    if [ -n "${GH_HOST:-}" ]; then
        printf '%s' "${GH_HOST}"
        return 0
    fi
    if url="$(resolve_remote_url)"; then
        case "${url}" in
        *://*)
            authority="${url#*://}"
            authority="${authority%%/*}"
            authority="${authority#*@}"
            host="${authority%%:*}"
            ;;
        *:*)
            authority="${url%%:*}"
            host="${authority#*@}"
            ;;
        esac
    fi
    if [ -n "${host}" ]; then
        printf '%s' "${host}"
    else
        printf '%s' "github.com"
    fi
}

resolve_target_repo() {
    local raw="" url="" path="" owner="" name=""
    if [ -n "${TARGET_REPO}" ]; then
        raw="${TARGET_REPO}"
    elif [ -n "${GH_REPO:-}" ]; then
        raw="${GH_REPO}"
    fi
    if [ -n "${raw}" ]; then
        case "${raw}" in */*/*) raw="${raw#*/}" ;; esac
        printf '%s' "${raw}"
        return 0
    fi
    url="$(resolve_remote_url)" || return 1
    url="${url%.git}"
    case "${url}" in
    *://*)
        path="${url#*://}"
        case "${path%%/*}" in '' | *@) return 1 ;; esac
        path="${path#*@}"
        path="${path#*/}"
        ;;
    *:*)
        path="${url#*:}"
        ;;
    *)
        return 1
        ;;
    esac
    path="${path#/}"
    name="${path##*/}"
    path="${path%/*}"
    owner="${path##*/}"
    if [ -n "${owner}" ] && [ -n "${name}" ] && [ "${owner}" != "${path##*:}" ] || [ -n "${owner}" ] && [ -n "${name}" ]; then
        case "${owner}/${name}" in
        */*)
            printf '%s/%s' "${owner}" "${name}"
            return 0
            ;;
        esac
    fi
    return 1
}

TARGET_HOST="$(resolve_target_host)"

# ── Shared process / herdr snapshots (collected lazily once) ────────────────

PS_COLLECTED=0
PS_OK=0
PS_OUTPUT=""

collect_ps_snapshot() {
    if [ "${PS_COLLECTED}" -eq 1 ]; then
        return 0
    fi
    PS_COLLECTED=1
    if ! command -v ps >/dev/null 2>&1; then
        PS_OK=0
        return 0
    fi
    local rc=0
    PS_OUTPUT="$(run_bounded "${CHECK_TIMEOUT}" ps -eo pid=,args= 2>/dev/null)" || rc=$?
    if [ "${rc}" -eq 0 ]; then
        PS_OK=1
    else
        PS_OK=0
    fi
    return 0
}

HERDR_COLLECTED=0
HERDR_STATE="absent" # absent | ok | failed | timeout
HERDR_OUTPUT=""

collect_herdr_snapshot() {
    if [ "${HERDR_COLLECTED}" -eq 1 ]; then
        return 0
    fi
    HERDR_COLLECTED=1
    if ! command -v herdr >/dev/null 2>&1; then
        HERDR_STATE="absent"
        return 0
    fi
    local rc=0
    HERDR_OUTPUT="$(run_bounded "${CHECK_TIMEOUT}" herdr agent list 2>/dev/null)" || rc=$?
    case "${rc}" in
    0) HERDR_STATE="ok" ;;
    124 | 137) HERDR_STATE="timeout" ;;
    *) HERDR_STATE="failed" ;;
    esac
    return 0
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
            emit_warning "devcontainer-image" "${header} (${items}) — run: task devcontainer:rebuild"
        else
            emit_warning "devcontainer-image" "${header} — run: task devcontainer:rebuild"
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

check_token_scopes() {
    if [ "${NO_NETWORK}" -eq 1 ]; then
        emit_unknown "token-scopes" "skipped (--no-network)"
        return 0
    fi
    if ! command -v gh >/dev/null 2>&1; then
        emit_unknown "token-scopes" "gh CLI not installed"
        return 0
    fi

    local out="" rc=0
    out="$(run_bounded "${CHECK_TIMEOUT}" gh auth status --active --hostname "${TARGET_HOST}" 2>&1)" || rc=$?
    if [ "${rc}" -ne 0 ] && [ "${rc}" -ne 124 ] && [ "${rc}" -ne 137 ] && grep -i 'unknown flag' <<<"${out}" >/dev/null; then
        rc=0
        out="$(run_bounded "${CHECK_TIMEOUT}" gh auth status --hostname "${TARGET_HOST}" 2>&1)" || rc=$?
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

    local remedy="run: task setup:gh-scopes"
    case "${out}" in
    *"(GH_TOKEN)"*) remedy="reissue GH_TOKEN with the missing scopes" ;;
    *"(GITHUB_TOKEN)"*) remedy="reissue GITHUB_TOKEN with the missing scopes" ;;
    *"(GH_ENTERPRISE_TOKEN)"*) remedy="reissue GH_ENTERPRISE_TOKEN with the missing scopes" ;;
    *"(GITHUB_ENTERPRISE_TOKEN)"*) remedy="reissue GITHUB_ENTERPRISE_TOKEN with the missing scopes" ;;
    esac

    local missing=""
    if [ -r "${REPO_ROOT}/scripts/gh-scopes.sh" ]; then
        missing="$(
            export GH_SCOPES_ROOT="${REPO_ROOT}"
            # shellcheck disable=SC1090,SC1091
            . "${REPO_ROOT}/scripts/gh-scopes.sh"
            m="$(gh_scopes_missing "${scopes_line}")"
            if [ -n "${m}" ]; then
                gh_scopes_human "${m}"
            fi
        )" || {
            emit_unknown "token-scopes" "could not evaluate required scopes via scripts/gh-scopes.sh"
            return 0
        }
    else
        local reqs="repo workflow"
        if [ -f "${REPO_ROOT}/scripts/setup-github-project.sh" ]; then
            reqs="${reqs} project|read:project"
        fi
        local req alt sat item_list=""
        for req in ${reqs}; do
            sat=0
            local old_ifs="${IFS}"
            IFS='|'
            for alt in ${req}; do
                case "${scopes_line}" in
                *"'${alt}'"*)
                    sat=1
                    break
                    ;;
                esac
            done
            IFS="${old_ifs}"
            if [ "${sat}" -eq 0 ]; then
                local human_req
                human_req="$(printf '%s' "${req}" | sed 's/|/ or /g')"
                item_list="${item_list:+${item_list}, }${human_req}"
            fi
        done
        missing="${item_list}"
    fi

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

    emit_ok "token-scopes" "required scopes present on ${TARGET_HOST}"
    return 0
}

# ── Check 3: Slate lock (live foreign session = blocker; dead = warning) ────

# classify_lock_liveness SLATE COMMON_GIT_DIR LOCK_SESSION LOCK_PID
# Prints one line: "live|<reason>", "dead|<reason>", or "unknown|<reason>".
classify_lock_liveness() {
    local slate="$1" common_dir="$2" lock_session="$3" lock_pid="$4"
    local pid_to_check="${lock_pid}"

    if [ -z "${pid_to_check}" ]; then
        local pid_file="${common_dir}/dev-flow-v2/locks/sessions/${slate}/${lock_session}.pid"
        if [ -r "${pid_file}" ]; then
            local candidate=""
            candidate="$(tr -d '[:space:]' <"${pid_file}" 2>/dev/null || true)"
            case "${candidate}" in
            '' | *[!0-9]*) ;;
            *) pid_to_check="${candidate}" ;;
            esac
        fi
    fi

    if [ -n "${pid_to_check}" ]; then
        if kill -0 "${pid_to_check}" 2>/dev/null; then
            printf 'live|pid %s is running\n' "${pid_to_check}"
            return 0
        fi
        printf 'dead|pid %s is not running\n' "${pid_to_check}"
        return 0
    fi

    collect_ps_snapshot
    if [ "${PS_OK}" -ne 1 ]; then
        printf 'unknown|could not inspect running processes\n'
        return 0
    fi

    local ps_match=""
    ps_match="$(awk -v self="$$" -v sess="${lock_session}" -v sl="${slate}" '
        {
            pid = $1
            if (pid == self) next
            line = $0
            if (index(line, "session-preflight.sh") > 0) next
            if (sess != "" && index(line, sess) > 0) {
                print "process pid " pid " matches session " sess
                exit
            }
            if (index(line, "lane-watch.sh") > 0 && index(line, "slates/" sl "/") > 0) {
                print "lane-watch.sh pid " pid " is watching slate " sl
                exit
            }
        }
    ' <<<"${PS_OUTPUT}")"
    if [ -n "${ps_match}" ]; then
        printf 'live|%s\n' "${ps_match}"
        return 0
    fi

    collect_herdr_snapshot
    if [ "${HERDR_STATE}" = "timeout" ]; then
        printf 'unknown|herdr agent list timed out\n'
        return 0
    fi
    if [ "${HERDR_STATE}" = "ok" ] && [ -n "${HERDR_OUTPUT}" ] && command -v node >/dev/null 2>&1; then
        local plan_file="${common_dir}/dev-flow-v2/slates/${slate}/plan.json"
        local herdr_match=""
        herdr_match="$(node -e '
            const fs = require("node:fs");
            const [raw, sess, planPath] = process.argv.slice(1);
            let doc;
            try { doc = JSON.parse(raw); } catch { process.exit(0); }
            const agents = Array.isArray(doc && doc.result && doc.result.agents) ? doc.result.agents : [];
            const laneNames = new Set();
            const worktrees = new Set();
            try {
                if (planPath && fs.existsSync(planPath)) {
                    const planDoc = JSON.parse(fs.readFileSync(planPath, "utf8"));
                    const revs = Array.isArray(planDoc && planDoc.revisions) ? planDoc.revisions : [];
                    const latest = revs.length > 0 && revs[revs.length - 1] ? revs[revs.length - 1].plan : null;
                    for (const entry of (latest && latest.lanes) || []) {
                        if (typeof entry.lane === "string" && entry.lane) laneNames.add(entry.lane);
                        if (typeof entry.name === "string" && entry.name) laneNames.add(entry.name);
                        if (typeof entry.worktree === "string" && entry.worktree) worktrees.add(entry.worktree);
                    }
                }
            } catch {}
            for (const a of agents) {
                const st = String((a && a.agent_status) || "").toLowerCase();
                if (st === "stopped" || st === "exited" || st === "dead") continue;
                const fields = [a && a.name, a && a.agent_session && a.agent_session.value, a && a.terminal_title, a && a.terminal_title_stripped];
                if (sess && fields.some(f => typeof f === "string" && f.includes(sess))) {
                    console.log("herdr agent " + (a.name || a.pane_id || "unknown") + " matches session " + sess);
                    process.exit(0);
                }
                const cwd = typeof (a && a.cwd) === "string" ? a.cwd : "";
                if (cwd && worktrees.has(cwd)) {
                    console.log("herdr agent " + (a.name || a.pane_id || "unknown") + " active in slate worktree");
                    process.exit(0);
                }
                if (typeof (a && a.name) === "string" && laneNames.has(a.name)) {
                    console.log("herdr lane " + a.name + " is active (" + (st || "running") + ")");
                    process.exit(0);
                }
                for (const ln of laneNames) {
                    if (cwd && (cwd.endsWith("/.worktrees/" + ln) || cwd.endsWith("/" + ln))) {
                        console.log("herdr agent " + (a.name || a.pane_id || "unknown") + " active in lane " + ln);
                        process.exit(0);
                    }
                }
            }
        ' "${HERDR_OUTPUT}" "${lock_session}" "${plan_file}" 2>/dev/null || true)"
        if [ -n "${herdr_match}" ]; then
            printf 'live|%s\n' "${herdr_match}"
            return 0
        fi
    fi

    printf 'dead|no running process or active session found for %s\n' "${lock_session}"
    return 0
}

check_slate_locks() {
    local common_rel="" common_dir=""
    if ! common_rel="$(git -C "${REPO_ROOT}" rev-parse --git-common-dir 2>/dev/null)"; then
        emit_unknown "slate-lock" "could not resolve git common directory"
        return 0
    fi
    case "${common_rel}" in
    /*) common_dir="$(cd -- "${common_rel}" && pwd -P)" ;;
    *) common_dir="$(cd -- "${REPO_ROOT}/${common_rel}" && pwd -P)" ;;
    esac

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
            local f base
            for f in "${locks_dir}"/*.json; do
                [ -f "${f}" ] || continue
                base="$(basename "${f}" .json)"
                slates+=("${base}")
            done
        fi
    fi

    if [ "${#slates[@]}" -eq 0 ]; then
        emit_ok "slate-lock" "no active slate locks"
        return 0
    fi

    local slate out rc parsed lock_session lock_pid liveness liveness_kind liveness_reason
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
                const pid = Number.isInteger(lock.pid) && lock.pid > 0 ? String(lock.pid) : "";
                console.log(lock.session + "\t" + pid);
            } catch {
                process.exit(1);
            }
        ' "${out}" 2>/dev/null)" || {
            emit_unknown "slate-lock" "lock status for ${slate} returned unreadable output"
            continue
        }

        lock_session="${parsed%%$'\t'*}"
        lock_pid="${parsed#*$'\t'}"

        if [ -n "${SESSION_ID}" ] && [ "${lock_session}" = "${SESSION_ID}" ]; then
            emit_ok "slate-lock" "slate ${slate} is held by this session (${lock_session})"
            continue
        fi

        liveness="$(classify_lock_liveness "${slate}" "${common_dir}" "${lock_session}" "${lock_pid}")"
        liveness_kind="${liveness%%|*}"
        liveness_reason="${liveness#*|}"
        case "${liveness_kind}" in
        live)
            emit_blocker "slate-lock" "slate ${slate} is locked by live session ${lock_session} (${liveness_reason}) — wait for it to finish or coordinate before dispatching"
            ;;
        dead)
            emit_warning "slate-lock" "slate ${slate} lock left by dead session ${lock_session} (${liveness_reason}) — after confirming it stopped, recover with: node ${RUN_RECORD_MJS} lock release --slate ${slate} --session ${SESSION_ID:-<session>} --force --reason \"<operator confirmation>\""
            ;;
        *)
            emit_unknown "slate-lock" "slate ${slate} is locked by ${lock_session}, but session liveness could not be determined (${liveness_reason})"
            ;;
        esac
    done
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
    local repo=""
    if ! repo="$(resolve_target_repo)"; then
        emit_unknown "prs-behind-base" "could not determine GitHub repository"
        return 0
    fi

    local out="" rc=0
    out="$(run_bounded "${CHECK_TIMEOUT}" gh pr list --repo "${repo}" --state open --limit 100 --json number,title,headRefName,baseRefName,mergeStateStatus 2>&1)" || rc=$?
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
    if command -v node >/dev/null 2>&1; then
        parsed="$(node -e '
            try {
                const prs = JSON.parse(process.argv[1]);
                if (!Array.isArray(prs)) process.exit(1);
                console.log("TOTAL:" + prs.length);
                for (const pr of prs) {
                    if (pr && pr.mergeStateStatus === "BEHIND") {
                        const title = String(pr.title || "").replace(/[\r\n]+/g, " ");
                        console.log("BEHIND:#" + pr.number + " (" + (pr.headRefName || "?") + " behind " + (pr.baseRefName || "?") + "): " + title);
                    }
                }
            } catch {
                process.exit(1);
            }
        ' "${out}" 2>/dev/null)" || {
            emit_unknown "prs-behind-base" "could not parse gh pr list output"
            return 0
        }
    elif command -v jq >/dev/null 2>&1; then
        parsed="$(jq -r '
            if type != "array" then error("not array") else
            "TOTAL:\(length)",
            (.[] | select(.mergeStateStatus == "BEHIND") |
                "BEHIND:#\(.number) (\(.headRefName // "?") behind \(.baseRefName // "?")): \((.title // "") | gsub("[\r\n]+"; " "))")
            end
        ' <<<"${out}" 2>/dev/null)" || {
            emit_unknown "prs-behind-base" "could not parse gh pr list output"
            return 0
        }
    else
        emit_unknown "prs-behind-base" "neither node nor jq is installed to parse gh pr list output"
        return 0
    fi

    local total=0 behind_count=0 line
    while IFS= read -r line; do
        case "${line}" in
        TOTAL:*)
            total="${line#TOTAL:}"
            ;;
        BEHIND:*)
            behind_count=$((behind_count + 1))
            emit_warning "prs-behind-base" "${line#BEHIND:}"
            ;;
        esac
    done <<<"${parsed}"

    if [ "${behind_count}" -eq 0 ]; then
        emit_ok "prs-behind-base" "no open pull requests behind base (${total} open checked)"
    fi
    return 0
}

# ── Check 5: Leftover watcher process (warning) ─────────────────────────────

check_leftover_watcher() {
    collect_ps_snapshot
    if [ "${PS_OK}" -ne 1 ]; then
        emit_unknown "leftover-watcher" "could not inspect running processes"
        return 0
    fi

    local matches=""
    matches="$(awk -v self="$$" '
        {
            pid = $1
            if (pid == self) next
            cmd = $0
            sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", cmd)
            if (index(cmd, "session-preflight.sh") > 0) next
            if (index(cmd, "test-lane-watch.sh") > 0) next
            if (cmd ~ /(^|[\/[:space:]])lane-watch\.sh([[:space:]]|$)/) {
                print pid "|" cmd
            }
        }
    ' <<<"${PS_OUTPUT}")"

    if [ -z "${matches}" ]; then
        emit_ok "leftover-watcher" "no leftover watcher processes running"
        return 0
    fi

    local line wpid wcmd
    while IFS= read -r line; do
        [ -n "${line}" ] || continue
        wpid="${line%%|*}"
        wcmd="${line#*|}"
        emit_warning "leftover-watcher" "running watcher process detected (pid ${wpid}): ${wcmd}"
    done <<<"${matches}"
    return 0
}

# ── Check 6: Named harness login (blocker when not logged in / missing) ─────

check_single_harness() {
    local requested="$1" norm out rc compact lower_out
    norm="$(to_lower "${requested}")"

    case "${norm}" in
    claude | claude-code)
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
    codex | codex-cli)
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
    gh | github)
        if ! command -v gh >/dev/null 2>&1; then
            emit_blocker "harness-login (${requested})" "CLI 'gh' is not installed"
            return 0
        fi
        out=""
        rc=0
        # Capture only stderr; send token stdout straight to /dev/null.
        out="$(run_bounded "${CHECK_TIMEOUT}" gh auth token --hostname "${TARGET_HOST}" 2>&1 >/dev/null)" || rc=$?
        case "${rc}" in
        0)
            emit_ok "harness-login (${requested})" "credential stored for ${TARGET_HOST}"
            ;;
        124 | 137)
            emit_unknown "harness-login (${requested})" "credential probe timed out after ${CHECK_TIMEOUT}s"
            ;;
        *)
            lower_out="$(to_lower "${out}")"
            case "${lower_out}" in
            *"no oauth token"* | *"not logged in"*)
                emit_blocker "harness-login (${requested})" "not logged in — run: gh auth login"
                ;;
            *)
                emit_unknown "harness-login (${requested})" "credential probe failed (exit ${rc})"
                ;;
            esac
            ;;
        esac
        ;;
    antigravity | agy)
        if ! command -v agy >/dev/null 2>&1; then
            emit_blocker "harness-login (${requested})" "CLI 'agy' is not installed"
            return 0
        fi
        emit_unknown "harness-login (${requested})" "CLI 'agy' is installed, but exposes no read-only login-status probe"
        ;;
    copilot | copilot-cli)
        if ! command -v copilot >/dev/null 2>&1; then
            emit_blocker "harness-login (${requested})" "CLI 'copilot' is not installed"
            return 0
        fi
        emit_unknown "harness-login (${requested})" "CLI 'copilot' is installed, but exposes no read-only login-status probe"
        ;;
    gemini | gemini-cli)
        if ! command -v gemini >/dev/null 2>&1; then
            emit_blocker "harness-login (${requested})" "CLI 'gemini' is not installed"
            return 0
        fi
        emit_unknown "harness-login (${requested})" "CLI 'gemini' is installed, but exposes no read-only login-status probe"
        ;;
    opencode)
        if ! command -v opencode >/dev/null 2>&1; then
            emit_blocker "harness-login (${requested})" "CLI 'opencode' is not installed"
            return 0
        fi
        emit_unknown "harness-login (${requested})" "CLI 'opencode' is installed, but exposes no read-only login-status probe"
        ;;
    claude-code-*)
        if ! command -v claude >/dev/null 2>&1; then
            emit_blocker "harness-login (${requested})" "CLI 'claude' is not installed"
            return 0
        fi
        emit_unknown "harness-login (${requested})" "provider wrapper '${requested}' uses wrapper-managed credentials with no read-only login probe"
        ;;
    *)
        emit_unknown "harness-login (${requested})" "unknown harness '${requested}' (no login probe configured)"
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
