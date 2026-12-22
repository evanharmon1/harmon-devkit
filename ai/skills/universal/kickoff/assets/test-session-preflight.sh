#!/usr/bin/env bash
# test-session-preflight.sh — offline unit tests for the shared session preflight
# (ai/skills/universal/kickoff/assets/session-preflight.sh).
#
# Uses isolated temporary repositories and stubbed binaries (zero network, zero
# mutation of the live repository, no wall-clock assertions).
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_NOSYSTEM=1
git_config_count="${GIT_CONFIG_COUNT:-0}"
case "${git_config_count}" in
'' | *[!0-9]*) git_config_count=0 ;;
esac
_gi=0
while [ "${_gi}" -lt "${git_config_count}" ]; do
    unset "GIT_CONFIG_KEY_${_gi}" "GIT_CONFIG_VALUE_${_gi}"
    _gi=$((_gi + 1))
done
unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
unset GH_TOKEN GITHUB_TOKEN GH_HOST GH_REPO GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN FOREMAN_DEVCONTAINER GH_EXTRA_SCOPES GH_REQUIRED_SCOPES

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
PREFLIGHT="${SCRIPT_DIR}/session-preflight.sh"
RUN_RECORD_MJS="${REPO_ROOT}/ai/skills/universal/dev-flow-support/assets/run-record.mjs"

command -v node >/dev/null 2>&1 || {
    echo "TEST FAIL: node is required" >&2
    exit 1
}
command -v git >/dev/null 2>&1 || {
    echo "TEST FAIL: git is required" >&2
    exit 1
}

PASS_COUNT=0
FAIL_COUNT=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "  PASS: $*" || true
    return 0
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    echo "  FAIL: $*" >&2 || true
    return 0
}

assert_eq() {
    local actual="$1" expected="$2" label="$3"
    if [ "${actual}" = "${expected}" ]; then
        pass "${label}"
    else
        fail "${label} (expected '${expected}', got '${actual}')"
    fi
    return 0
}

assert_contains() {
    local haystack="$1" needle="$2" label="$3"
    if grep -F -- "${needle}" <<<"${haystack}" >/dev/null; then
        pass "${label}"
    else
        fail "${label} (missing '${needle}' in output: ${haystack})"
    fi
    return 0
}

assert_not_contains() {
    local haystack="$1" needle="$2" label="$3"
    if grep -F -- "${needle}" <<<"${haystack}" >/dev/null; then
        fail "${label} (unexpected '${needle}' in output: ${haystack})"
    else
        pass "${label}"
    fi
    return 0
}

TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-session-preflight.XXXXXX")"
trap 'chmod -R u+rwx "${TEST_TMP}" 2>/dev/null || true; rm -rf "${TEST_TMP}"' EXIT

SHA_BASE="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
SHA_HEAD="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

# Create an isolated fixture repository with clean defaults and a stub bin dir.
make_fixture() {
    local name="$1"
    local dir="${TEST_TMP}/${name}"
    local repo="${dir}/repo"
    local bin="${dir}/bin"
    mkdir -p "${repo}/.devcontainer/scripts" "${repo}/scripts" "${bin}"
    git -C "${repo}" init -q -b main
    git -C "${repo}" remote add origin https://github.com/example/sample-repo.git
    git -C "${repo}" -c user.name=test -c user.email=test@example.test commit --allow-empty -qm 'init'

    # Copy real gh-scopes.sh so tests exercise the actual scope/host helper.
    cp "${REPO_ROOT}/scripts/gh-scopes.sh" "${repo}/scripts/gh-scopes.sh"
    printf '#!/usr/bin/env bash\n' >"${repo}/scripts/setup-github-project.sh"
    chmod +x "${repo}/scripts/setup-github-project.sh"

    # Default fresh image staleness script
    cat >"${repo}/.devcontainer/scripts/check-image-staleness.sh" <<'EOF'
#!/usr/bin/env bash
echo "==> image staleness: no drift detected"
EOF
    chmod +x "${repo}/.devcontainer/scripts/check-image-staleness.sh"

    # Default clean stub binaries (honors --jq via jq -r)
    cat >"${bin}/gh" <<EOF
#!/usr/bin/env bash
jq_expr=""
prev=""
for arg in "\$@"; do
    if [ "\${prev}" = "--jq" ]; then
        jq_expr="\${arg}"
        prev=""
    elif [ "\${arg}" = "--jq" ]; then
        prev="--jq"
    fi
done
emit_json() {
    if [ -n "\${jq_expr}" ]; then
        printf '%s\n' "\$1" | jq -r "\${jq_expr}"
    else
        printf '%s\n' "\$1"
    fi
}
case "\$1 \$2" in
"auth status")
    auth_help="\$(cat <<'HELP'
Display active account and authentication state on each known GitHub host.

Any expired or near-expiry token that supports refreshing is refreshed automatically, unless \`--no-refresh\` is given.

FLAGS
  -a, --active            Display the active account only
  -h, --hostname string   Check only a specific hostname's auth status
      --no-refresh        Do not automatically refresh expired tokens
HELP
)"
    for arg in "\${@:3}"; do
        if [ "\${arg}" = "--help" ]; then
            printf '%s\n' "\${auth_help}"
            exit 0
        fi
    done
    for arg in "\${@:3}"; do
        case "\${arg}" in
        --*)
            if ! grep -Fq -- "\${arg}" <<<"\${auth_help}"; then
                echo "unknown flag: \${arg}" >&2
                exit 1
            fi
            ;;
        esac
    done
    printf '%s\n' "\$*" >>"${dir}/gh-auth-status-args.log"
    cat <<'OUT'
github.com
  ✓ Logged in to github.com account tester (keyring)
  - Active account: true
  - Token scopes: 'gist', 'project', 'read:org', 'repo', 'workflow'
OUT
    exit 0
    ;;
"pr list")
    emit_json '[{"number":10,"title":"Clean PR","headRefName":"feat/clean","baseRefName":"main","headRefOid":"${SHA_HEAD}"}]'
    exit 0
    ;;
"api repos/"*)
    emit_json '{"behind_by":0,"base_commit":{"sha":"${SHA_BASE}"}}'
    exit 0
    ;;
esac
echo "unexpected gh args: \$*" >&2
exit 1
EOF
    cat >"${bin}/claude" <<'EOF'
#!/usr/bin/env bash
echo '{"loggedIn": true, "authMethod": "oauth"}'
EOF
    cat >"${bin}/codex" <<'EOF'
#!/usr/bin/env bash
echo "Logged in using ChatGPT" >&2
exit 0
EOF
    cat >"${bin}/ps" <<'EOF'
#!/usr/bin/env bash
echo "  100 /bin/bash"
EOF
    chmod +x "${bin}/gh" "${bin}/claude" "${bin}/codex" "${bin}/ps"

    printf '%s\n' "${dir}"
}

run_preflight() {
    local cwd="$1" bin="$2" script_path="$3"
    shift 3
    local sys_bin="${bin}/../sysbin"
    if [ ! -d "${sys_bin}" ]; then
        mkdir -p "${sys_bin}"
        local tool resolved
        for tool in bash sh env cat grep sed awk tr cut head tail wc cksum basename dirname mkdir rm mktemp sleep kill git node jq timeout gtimeout; do
            if resolved="$(command -v "${tool}" 2>/dev/null)"; then
                ln -sf "${resolved}" "${sys_bin}/${tool}"
            fi
        done
    fi
    (
        cd -- "${cwd}" &&
            PATH="${bin}:${sys_bin}" "${script_path}" "$@"
    )
}

snapshot_tree() {
    local root="$1"
    (
        cd -- "${root}" &&
            find . | LC_ALL=C sort | while IFS= read -r p; do
                if [ -f "${p}" ]; then
                    printf 'F %s %s\n' "${p}" "$(cksum <"${p}" | awk '{print $1 ":" $2}')"
                elif [ -d "${p}" ]; then
                    printf 'D %s\n' "${p}"
                fi
            done
    )
}

echo "=== session-preflight.sh unit tests ==="

# ── 1. Clean run + read-only invariant (checksums, no exclusions) ───────────
echo "==> clean run and read-only invariant"
fix="$(make_fixture clean)"
before_snap="$(snapshot_tree "${fix}/repo")"
out=""
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --harness claude-code --harness codex-cli --timeout 3 2>&1)" || rc=$?
after_snap="$(snapshot_tree "${fix}/repo")"
assert_eq "${rc}" "0" "clean run exits 0"
assert_eq "${after_snap}" "${before_snap}" "preflight writes nothing to repo or .git (checksum match)"
assert_contains "${out}" "[ok] devcontainer-image:" "clean devcontainer image reported ok"
assert_contains "${out}" "[ok] token-scopes:" "clean token scopes reported ok"
auth_calls_total="$(wc -l <"${fix}/gh-auth-status-args.log" | tr -d ' ')"
auth_calls_no_refresh="$(grep -c -- '--no-refresh' "${fix}/gh-auth-status-args.log" || true)"
assert_eq "${auth_calls_total}" "1" "clean run records one gh auth status call"
assert_eq "${auth_calls_no_refresh}" "${auth_calls_total}" "every gh auth status call carries --no-refresh"
assert_contains "${out}" "[ok] slate-lock: no active slate locks" "clean slate locks reported ok"
assert_contains "${out}" "contention over issues or a milestone is decided when the lock is acquired" "lock contention disclaimer printed"
assert_contains "${out}" "[ok] prs-behind-base: no open pull requests behind base (1 open compared)" "clean PR compare reported ok"
assert_contains "${out}" "[ok] leftover-watcher:" "clean watcher reported ok"
assert_contains "${out}" "[ok] harness-login (claude-code): logged in" "claude-code login reported ok"
assert_contains "${out}" "[ok] harness-login (codex-cli): logged in" "codex-cli login reported ok"
assert_contains "${out}" "Summary: blockers=0 warnings=0 could_not_check=0" "clean summary counts zero findings"

# ── 2. Stale devcontainer image (warning, passes through staleness wording) ─
echo "==> stale devcontainer image"
fix="$(make_fixture stale-image)"
cat >"${fix}/repo/.devcontainer/scripts/check-image-staleness.sh" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
==> image is stale: 2 baked inputs differ from the checkout — rebuild the container
      claude-statusline.sh
      .devcontainer/Dockerfile or devcontainer feature pins
OUT
EOF
chmod +x "${fix}/repo/.devcontainer/scripts/check-image-staleness.sh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "stale image does not block (exits 0)"
assert_contains "${out}" "[warning] devcontainer-image: image is stale: 2 baked inputs differ from the checkout — rebuild the container (claude-statusline.sh, .devcontainer/Dockerfile or devcontainer feature pins)" "stale image passes through staleness script wording"
assert_not_contains "${out}" "task devcontainer:rebuild" "stale image does not append invalid rebuild task remedy"
assert_not_contains "${out}" "[blocker] devcontainer-image:" "stale image is never a blocker"

# ── 3. Missing token scopes, bot/agent profile remedies, missing/broken helper
echo "==> token scopes (missing scope, bot/agent profiles, SSH-443 host, missing/broken helper)"
fix="$(make_fixture missing-scopes)"
git -C "${fix}/repo" remote set-url origin ssh://git@ssh.github.com:443/example/sample-repo.git
cat >"${fix}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
"auth status")
    auth_help="$(cat <<'HELP'
Display active account and authentication state on each known GitHub host.

Any expired or near-expiry token that supports refreshing is refreshed automatically, unless `--no-refresh` is given.

FLAGS
  -a, --active            Display the active account only
  -h, --hostname string   Check only a specific hostname's auth status
      --no-refresh        Do not automatically refresh expired tokens
HELP
)"
    for arg in "${@:3}"; do
        if [ "${arg}" = "--help" ]; then
            printf '%s\n' "${auth_help}"
            exit 0
        fi
    done
    for arg in "${@:3}"; do
        case "${arg}" in
        --*)
            if ! grep -Fq -- "${arg}" <<<"${auth_help}"; then
                echo "unknown flag: ${arg}" >&2
                exit 1
            fi
            ;;
        esac
    done
    # Verify gh_target_host normalized ssh.github.com -> github.com
    for arg in "$@"; do
        if [ "$arg" = "ssh.github.com" ]; then
            echo "unexpected unnormalized host ssh.github.com" >&2
            exit 1
        fi
    done
    cat <<'OUT'
github.com
  ✓ Logged in to github.com account tester (keyring)
  - Active account: true
  - Token scopes: 'repo', 'workflow'
OUT
    exit 0
    ;;
"pr list")
    jq_expr=""
    prev=""
    for arg in "$@"; do
        if [ "${prev}" = "--jq" ]; then jq_expr="${arg}"; prev=""; elif [ "${arg}" = "--jq" ]; then prev="--jq"; fi
    done
    if [ -n "${jq_expr}" ]; then
        printf '[]\n' | jq -r "${jq_expr}"
    else
        printf '[]\n'
    fi
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "missing optional token scope does not block (exits 0)"
assert_contains "${out}" "[warning] token-scopes: missing project or read:project — run: task setup:gh-scopes" "missing project scope reported as warning in dev profile"

# Bot and agent profiles must never advise task setup:gh-scopes
rc=0
out="$(FOREMAN_DEVCONTAINER=bot run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_contains "${out}" "bot profile: re-provision GH_TOKEN" "bot profile prints bot token remedy"
assert_not_contains "${out}" "task setup:gh-scopes" "bot profile does not advise task setup:gh-scopes"

rc=0
out="$(FOREMAN_DEVCONTAINER=agent run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_contains "${out}" "agent posture: re-provision AGENT_GH_TOKEN" "agent posture prints agent token remedy"
assert_not_contains "${out}" "task setup:gh-scopes" "agent posture does not advise task setup:gh-scopes"

# Broken or missing scripts/gh-scopes.sh -> could not check (never falsely ok)
printf '#!/usr/bin/env bash\n# no functions defined\n' >"${fix}/repo/scripts/gh-scopes.sh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "unusable gh-scopes helper does not block"
assert_contains "${out}" "[could not check] token-scopes:" "unusable gh-scopes helper reported as could not check"
assert_not_contains "${out}" "[ok] token-scopes:" "unusable gh-scopes helper is never ok"

rm -f "${fix}/repo/scripts/gh-scopes.sh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_contains "${out}" "[could not check] token-scopes: scripts/gh-scopes.sh not found" "missing gh-scopes helper reported as could not check"

# Older gh without --active -> could not check (never falls back to first account's scopes)
cp "${REPO_ROOT}/scripts/gh-scopes.sh" "${fix}/repo/scripts/gh-scopes.sh"
cat >"${fix}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
"auth status")
    auth_help="$(cat <<'HELP'
Display authentication state on each known GitHub host.

FLAGS
  -h, --hostname string   Check only a specific hostname's auth status
HELP
)"
    for arg in "${@:3}"; do
        if [ "${arg}" = "--help" ]; then
            printf '%s\n' "${auth_help}"
            exit 0
        fi
    done
    for arg in "${@:3}"; do
        case "${arg}" in
        --*)
            if ! grep -Fq -- "${arg}" <<<"${auth_help}"; then
                echo "unknown flag: ${arg}" >&2
                exit 1
            fi
            ;;
        esac
    done
    echo "  - Token scopes: 'project', 'repo', 'workflow'"
    exit 0
    ;;
"pr list")
    echo "TOTAL	0"
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "gh without --active does not block (exits 0)"
assert_contains "${out}" "[could not check] token-scopes: gh auth status does not support --active or --no-refresh" "gh without --active reported as could not check"
assert_not_contains "${out}" "[ok] token-scopes:" "gh without --active never reports ok"

# Case 2: gh help omits --no-refresh AND has no mention of refreshing (e.g. gh 2.96.0)
# -> preflight omits --no-refresh, stub rejects unlisted flags, missing scope is reported
gh_no_refresh_log="${fix}/gh-auth-no-refresh.log"
: >"${gh_no_refresh_log}"
cat >"${fix}/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
"auth status")
    auth_help="\$(cat <<'HELP'
Display active account and authentication state on each known GitHub host.

FLAGS
  -a, --active            Display the active account only
  -h, --hostname string   Check only a specific hostname's auth status
HELP
)"
    for arg in "\${@:3}"; do
        if [ "\${arg}" = "--help" ]; then
            printf '%s\n' "\${auth_help}"
            exit 0
        fi
    done
    for arg in "\${@:3}"; do
        case "\${arg}" in
        --*)
            if ! grep -Fq -- "\${arg}" <<<"\${auth_help}"; then
                echo "unknown flag: \${arg}" >&2
                exit 1
            fi
            ;;
        esac
    done
    printf '%s\n' "\$*" >>"${gh_no_refresh_log}"
    cat <<'OUT'
github.com
  ✓ Logged in to github.com account tester (keyring)
  - Active account: true
  - Token scopes: 'repo', 'workflow'
OUT
    exit 0
    ;;
"pr list")
    echo "TOTAL	0"
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
no_refresh_calls="$(wc -l <"${gh_no_refresh_log}" | tr -d ' ')"
no_refresh_flag_seen="$(grep -c -- '--no-refresh' "${gh_no_refresh_log}" || true)"
assert_eq "${rc}" "0" "gh without --no-refresh or refresh mention exits 0"
assert_eq "${no_refresh_calls}" "1" "gh without refresh mention runs one auth status probe"
assert_eq "${no_refresh_flag_seen}" "0" "gh without refresh mention omits --no-refresh"
assert_contains "${out}" "[warning] token-scopes: missing project or read:project — run: task setup:gh-scopes" "gh without refresh mention still reports missing scopes"

# Case 3: gh help mentions refreshing WITHOUT listing --no-refresh -> could not check, probe skipped
gh_refresh_only_log="${fix}/gh-auth-refresh-only.log"
: >"${gh_refresh_only_log}"
cat >"${fix}/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
"auth status")
    auth_help="\$(cat <<'HELP'
Display active account and authentication state on each known GitHub host.

Expired tokens are refreshed automatically during status checks.

FLAGS
  -a, --active            Display the active account only
  -h, --hostname string   Check only a specific hostname's auth status
HELP
)"
    for arg in "\${@:3}"; do
        if [ "\${arg}" = "--help" ]; then
            printf '%s\n' "\${auth_help}"
            exit 0
        fi
    done
    printf '%s\n' "\$*" >>"${gh_refresh_only_log}"
    echo "  - Token scopes: 'project', 'repo', 'workflow'"
    exit 0
    ;;
"pr list")
    echo "TOTAL	0"
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
refresh_only_calls="$(wc -l <"${gh_refresh_only_log}" | tr -d ' ')"
assert_eq "${rc}" "0" "gh mentioning refresh without --no-refresh does not block (exits 0)"
assert_eq "${refresh_only_calls}" "0" "gh mentioning refresh without --no-refresh skips auth status probe"
assert_contains "${out}" "[could not check] token-scopes: gh auth status help mentions refreshing but does not list --no-refresh" "gh mentioning refresh without --no-refresh reported as could not check"
assert_not_contains "${out}" "[ok] token-scopes:" "gh mentioning refresh without --no-refresh never reports ok"

# gh auth status --help failure -> could not check
cat >"${fix}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
"auth status")
    echo "help unavailable" >&2
    exit 1
    ;;
"pr list")
    echo "TOTAL	0"
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "gh auth status --help failure does not block (exits 0)"
assert_contains "${out}" "[could not check] token-scopes: gh auth status --help failed" "gh auth status --help failure reported as could not check"
assert_not_contains "${out}" "[ok] token-scopes:" "gh auth status --help failure never reports ok"

# ── 4. Slate lock: revised severity ruling ──────────────────────────────────
echo "==> slate lock (foreign with --slate blocks, without --slate info, same-name could not check)"
fix="$(make_fixture slate-locks)"
(
    cd -- "${fix}/repo" &&
        node "${RUN_RECORD_MJS}" lock acquire --slate test-slate --session other-sess --issues 2512 >/dev/null
)

# 4a. Foreign lock WITH --slate -> blocker, exit 1, NO force-release command printed
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --slate test-slate --session my-sess --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "1" "foreign slate lock with --slate exits 1 (blocker)"
assert_contains "${out}" "[blocker] slate-lock: slate test-slate is locked by session other-sess (acquired " "foreign lock with --slate names slate, holder, and acquired_at"
assert_contains "${out}" "orchestrate/SKILL.md" "foreign lock points to orchestrate/SKILL.md recovery section"
assert_not_contains "${out}" "lock release" "foreign lock never prints a force-release command"
assert_not_contains "${out}" "--force" "foreign lock never prints --force"

# 4b. Foreign lock WITHOUT --slate -> [info], exit 0, never blocker or warning
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --session my-sess --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "held slate lock without --slate exits 0"
assert_contains "${out}" "[info] slate-lock: slate test-slate is locked by session other-sess (acquired " "held lock without --slate listed as info"
assert_not_contains "${out}" "[blocker] slate-lock:" "held lock without --slate is never a blocker"
assert_not_contains "${out}" "[warning] slate-lock:" "held lock without --slate is never a warning"

# 4c. Same session name -> could not check (owner token not verified), exit 0, NOT ok
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --slate test-slate --session other-sess --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "same-session slate lock does not block (exits 0)"
assert_contains "${out}" "[could not check] slate-lock: slate test-slate is held under this session name (other-sess" "same-session lock reported as could not check"
assert_contains "${out}" "ownership not verified (the owner token is required)" "same-session lock states owner token is required"
assert_not_contains "${out}" "[ok] slate-lock:" "same-session lock is never ok"

# 4d. --slate WITHOUT --session -> could not check (needs session to compare), exit 0
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --slate test-slate --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "--slate without --session does not block (exits 0)"
assert_contains "${out}" "[could not check] slate-lock: slate test-slate is locked by session other-sess" "--slate without --session reported as could not check"
assert_not_contains "${out}" "[blocker] slate-lock:" "--slate without --session is never a blocker"
assert_not_contains "${out}" "[ok] slate-lock:" "--slate without --session is never ok"

# 4e. Dot-prefixed slate lock file is listed when no --slate is passed
(
    cd -- "${fix}/repo" &&
        node "${RUN_RECORD_MJS}" lock acquire --slate .dot-slate --session dot-sess --issues 2513 >/dev/null
)
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --session my-sess --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "dot-prefixed lock listing exits 0"
assert_contains "${out}" "[info] slate-lock: slate .dot-slate is locked by session dot-sess" "dot-prefixed lock file is listed as info"

# 4f. Unreadable locks area -> could not check, no all-clear or unlocked (skip as root)
if [ "$(id -u)" -ne 0 ]; then
    chmod 000 "${fix}/repo/.git/dev-flow-v2/locks"
    rc=0
    out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --session my-sess --timeout 3 2>&1)" || rc=$?
    assert_eq "${rc}" "0" "unreadable locks directory does not block (exits 0)"
    assert_contains "${out}" "[could not check] slate-lock: locks directory cannot be read or searched" "unreadable locks directory reported as could not check"
    assert_not_contains "${out}" "[ok] slate-lock:" "unreadable locks directory prints no all-clear"

    rc=0
    out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --slate test-slate --session my-sess --timeout 3 2>&1)" || rc=$?
    chmod 755 "${fix}/repo/.git/dev-flow-v2/locks"
    assert_eq "${rc}" "0" "unreadable locks directory with --slate does not block (exits 0)"
    assert_contains "${out}" "[could not check] slate-lock: locks directory cannot be read or searched" "unreadable locks directory with --slate reported as could not check"
    assert_not_contains "${out}" "is unlocked" "unreadable locks directory with --slate never prints unlocked"

    chmod 000 "${fix}/repo/.git/dev-flow-v2"
    rc=0
    out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --session my-sess --timeout 3 2>&1)" || rc=$?
    chmod 755 "${fix}/repo/.git/dev-flow-v2"
    assert_eq "${rc}" "0" "unreadable dev-flow-v2 parent directory does not block (exits 0)"
    assert_contains "${out}" "[could not check] slate-lock: locks directory cannot be read or searched" "unreadable dev-flow-v2 parent directory reported as could not check"
    assert_not_contains "${out}" "[ok] slate-lock:" "unreadable dev-flow-v2 parent directory prints no all-clear"
fi

# ── 5. Open PRs behind base via gh --jq (+ >200 KiB compare + timeout stop + truncation)
echo "==> open PRs behind base (gh --jq, >200 KiB compare, failed compare, timeout stop, truncation)"
fix="$(make_fixture behind-prs)"
cat >"${fix}/bin/gh" <<EOF
#!/usr/bin/env bash
jq_expr=""
prev=""
for arg in "\$@"; do
    if [ "\${prev}" = "--jq" ]; then jq_expr="\${arg}"; prev=""; elif [ "\${arg}" = "--jq" ]; then prev="--jq"; fi
done
case "\$1 \$2" in
"auth status")
    cat <<'OUT'
github.com
  - Token scopes: 'project', 'repo', 'workflow'
OUT
    exit 0
    ;;
"pr list")
    # PR #42 has mergeStateStatus CLEAN (stale cache), but compare says behind_by=3 (>200 KiB payload)
    printf '%s\n' '[{"number":42,"title":"Behind despite cached CLEAN","headRefName":"feat/old","baseRefName":"release#1/main","headRefOid":"${SHA_HEAD}","mergeStateStatus":"CLEAN"},{"number":43,"title":"Up to date","headRefName":"feat/new","baseRefName":"main","headRefOid":"${SHA_BASE}","mergeStateStatus":"CLEAN"}]' | jq -r "\${jq_expr}"
    exit 0
    ;;
"api repos/{owner}/{repo}/compare/release%231/main...${SHA_HEAD}")
    # Generate a >200 KiB compare JSON response and let jq -r honour --jq .behind_by
    node -e 'console.log(JSON.stringify({behind_by: 3, base_commit: {sha: "${SHA_BASE}"}, pad: "x".repeat(220000)}))' | jq -r "\${jq_expr}"
    exit 0
    ;;
"api repos/{owner}/{repo}/compare/main...${SHA_BASE}")
    printf '%s\n' '{"behind_by":0,"base_commit":{"sha":"${SHA_BASE}"}}' | jq -r "\${jq_expr}"
    exit 0
    ;;
esac
echo "unexpected gh args: \$*" >&2
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "behind-base PR does not block (exits 0)"
assert_contains "${out}" "[warning] prs-behind-base: #42 (feat/old behind release#1/main by 3): Behind despite cached CLEAN" "compare >200 KiB detects behind PR even when mergeStateStatus says CLEAN (and encodes # in base ref)"
assert_not_contains "${out}" "#43" "up-to-date PR not flagged"

# Failed compare for one PR -> could not check, and NO all-clear
cat >"${fix}/bin/gh" <<EOF
#!/usr/bin/env bash
jq_expr=""
prev=""
for arg in "\$@"; do
    if [ "\${prev}" = "--jq" ]; then jq_expr="\${arg}"; prev=""; elif [ "\${arg}" = "--jq" ]; then prev="--jq"; fi
done
case "\$1 \$2" in
"auth status")
    echo "  - Token scopes: 'project', 'repo', 'workflow'"
    exit 0
    ;;
"pr list")
    printf '%s\n' '[{"number":44,"title":"Compare fails","headRefName":"feat/err","baseRefName":"main","headRefOid":"${SHA_HEAD}"}]' | jq -r "\${jq_expr}"
    exit 0
    ;;
"api "*)
    echo "HTTP 502" >&2
    exit 1
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "failed compare does not block (exits 0)"
assert_contains "${out}" "[could not check] prs-behind-base: #44 (feat/err): compare failed" "failed compare reported as could not check"
assert_not_contains "${out}" "[ok] prs-behind-base:" "failed compare suppresses all-clear"

# Compare loop stops after the first timed-out compare and reports the rest as could not check
api_calls_log="${fix}/api-calls.log"
: >"${api_calls_log}"
cat >"${fix}/bin/gh" <<EOF
#!/usr/bin/env bash
jq_expr=""
prev=""
for arg in "\$@"; do
    if [ "\${prev}" = "--jq" ]; then jq_expr="\${arg}"; prev=""; elif [ "\${arg}" = "--jq" ]; then prev="--jq"; fi
done
case "\$1 \$2" in
"auth status")
    echo "  - Token scopes: 'project', 'repo', 'workflow'"
    exit 0
    ;;
"pr list")
    printf '%s\n' '[{"number":51,"title":"Stalls","headRefName":"feat/hang","baseRefName":"main","headRefOid":"${SHA_HEAD}"},{"number":52,"title":"Skipped second","headRefName":"feat/two","baseRefName":"main","headRefOid":"${SHA_BASE}"},{"number":53,"title":"Skipped third","headRefName":"feat/three","baseRefName":"main","headRefOid":"${SHA_BASE}"}]' | jq -r "\${jq_expr}"
    exit 0
    ;;
"api "*)
    printf '%s\n' "\$2" >>"${api_calls_log}"
    sleep 30
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 1 2>&1)" || rc=$?
api_call_count="$(wc -l <"${api_calls_log}" | tr -d ' ')"
assert_eq "${rc}" "0" "timed-out compare does not block (exits 0)"
assert_eq "${api_call_count}" "1" "compare loop stops after first timed-out compare"
assert_contains "${out}" "[could not check] prs-behind-base: #51 (feat/hang): compare timed out after 1s" "first timed-out PR reported as could not check"
assert_contains "${out}" "[could not check] prs-behind-base: stopped after compare timeout; 2 remaining pull request(s) not checked" "remaining PRs reported as could not check after timeout"
assert_not_contains "${out}" "[ok] prs-behind-base:" "timed-out compare suppresses all-clear"

# Overall loop time budget (4 * CHECK_TIMEOUT): slow compares under 1s stop once budget elapses
cat >"${fix}/bin/gh" <<EOF
#!/usr/bin/env bash
jq_expr=""
prev=""
for arg in "\$@"; do
    if [ "\${prev}" = "--jq" ]; then jq_expr="\${arg}"; prev=""; elif [ "\${arg}" = "--jq" ]; then prev="--jq"; fi
done
case "\$1 \$2" in
"auth status")
    echo "  - Token scopes: 'project', 'repo', 'workflow'"
    exit 0
    ;;
"pr list")
    node -e 'console.log(JSON.stringify(Array.from({length:10}, (_, i) => ({number:61+i,title:"Slow PR "+(i+1),headRefName:"feat/slow-"+(i+1),baseRefName:"main",headRefOid:i===0?"${SHA_HEAD}":"${SHA_BASE}"}))))' | jq -r "\${jq_expr}"
    exit 0
    ;;
"api "*)
    sleep 0.7
    case "\$2" in
    *"${SHA_HEAD}") printf '%s\n' '{"behind_by":2}' | jq -r "\${jq_expr}" ;;
    *) printf '%s\n' '{"behind_by":0}' | jq -r "\${jq_expr}" ;;
    esac
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 1 2>&1)" || rc=$?
assert_eq "${rc}" "0" "loop time budget exhaustion does not block (exits 0)"
assert_contains "${out}" "[could not check] prs-behind-base: stopped after compare timeout;" "remaining slow PRs reported as could not check once loop budget elapsed"
assert_not_contains "${out}" "[ok] prs-behind-base:" "loop budget cutoff suppresses all-clear"

# Truncated list (100 PRs) -> could not check: list truncated, NO all-clear
cat >"${fix}/bin/gh" <<EOF
#!/usr/bin/env bash
jq_expr=""
prev=""
for arg in "\$@"; do
    if [ "\${prev}" = "--jq" ]; then jq_expr="\${arg}"; prev=""; elif [ "\${arg}" = "--jq" ]; then prev="--jq"; fi
done
case "\$1 \$2" in
"auth status")
    echo "  - Token scopes: 'project', 'repo', 'workflow'"
    exit 0
    ;;
"pr list")
    node -e 'console.log(JSON.stringify(Array.from({length:100}, (_, i) => ({number:i+1,title:"PR "+i,headRefName:"b"+i,baseRefName:"main",headRefOid:"${SHA_HEAD}"}))))' | jq -r "\${jq_expr}"
    exit 0
    ;;
"api "*)
    printf '%s\n' '{"behind_by":0,"base_commit":{"sha":"${SHA_BASE}"}}' | jq -r "\${jq_expr}"
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "truncated PR list does not block"
assert_contains "${out}" "[could not check] prs-behind-base: list truncated at limit (100)" "100-item list reported as truncated could not check"
assert_not_contains "${out}" "[ok] prs-behind-base:" "truncated list prints no all-clear"

# ── 6. Leftover watcher process (decidable: unlocked slate in this repo only)
echo "==> leftover watcher process (unlocked reported, locked & foreign ignored, no cmdline printed)"
fix="$(make_fixture watcher)"
(
    cd -- "${fix}/repo" &&
        node "${RUN_RECORD_MJS}" lock acquire --slate locked-slate --session s1 --issues 1 >/dev/null
)
common_git="$(cd -- "${fix}/repo/.git" && pwd -P)"
mkdir -p "${common_git}/dev-flow-v2/slates/locked-slate" "${common_git}/dev-flow-v2/slates/orphan-slate"
cat >"${fix}/bin/ps" <<EOF
#!/usr/bin/env bash
case " \$* " in
*" -ww "*) ;;
*) echo "missing -ww flag: \$*" >&2; exit 1 ;;
esac
echo "  100 /bin/bash"
echo "  7001 bash /x/lane-watch.sh --state-file ${common_git}/dev-flow-v2/slates/locked-slate/lane-watch.state --secret-arg=DO_NOT_PRINT"
echo "  7002 bash /x/lane-watch.sh --state-file /other/repo/.git/dev-flow-v2/slates/other-slate/lane-watch.state"
echo "  7003 bash /x/lane-watch.sh --state-file=${common_git}/dev-flow-v2/slates/orphan-slate/lane-watch.state --extra-secret=HIDDEN"
EOF
chmod +x "${fix}/bin/ps"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "leftover watcher does not block (exits 0)"
assert_contains "${out}" "[warning] leftover-watcher: pid 7003 watching unlocked slate orphan-slate" "unlocked slate watcher reported with pid and slate"
assert_not_contains "${out}" "7001" "watcher for locked slate is not reported"
assert_not_contains "${out}" "7002" "watcher for another repository is not reported"
assert_not_contains "${out}" "HIDDEN" "watcher warning never prints command line"

# Unsearchable locks directory with matching watcher -> could not check, not leftover warning (skip as root)
if [ "$(id -u)" -ne 0 ]; then
    chmod 000 "${fix}/repo/.git/dev-flow-v2/locks"
    rc=0
    out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --no-network --timeout 3 2>&1)" || rc=$?
    chmod 755 "${fix}/repo/.git/dev-flow-v2/locks"
    assert_eq "${rc}" "0" "watcher check with unreadable locks dir exits 0"
    assert_contains "${out}" "[could not check] leftover-watcher: locks directory cannot be read or searched" "watcher check with unreadable locks dir reported as could not check"
    assert_not_contains "${out}" "[warning] leftover-watcher:" "watcher check with unreadable locks dir emits no leftover warning"
    assert_not_contains "${out}" "[ok] leftover-watcher:" "watcher check with unreadable locks dir prints no all-clear"
fi

# Whitespace in repository common Git directory -> could not check (never falsely ok)
ws_dir="${TEST_TMP}/repo with space"
mkdir -p "${ws_dir}"
git -C "${ws_dir}" init -q -b main
rc=0
out="$(run_preflight "${ws_dir}" "${fix}/bin" "${PREFLIGHT}" --no-network --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "whitespace git dir does not block (exits 0)"
assert_contains "${out}" "[could not check] leftover-watcher: git common directory contains whitespace" "whitespace git dir reported as could not check for watcher"
assert_not_contains "${out}" "[ok] leftover-watcher:" "whitespace git dir watcher check is never ok"

# Relative watcher --state-file path -> could not check (ownership unknown), no all-clear
cat >"${fix}/bin/ps" <<'EOF'
#!/usr/bin/env bash
echo "  100 /bin/bash"
echo "  7004 bash /x/lane-watch.sh --state-file .git/dev-flow-v2/slates/rel-slate/lane-watch.state"
EOF
chmod +x "${fix}/bin/ps"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --no-network --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "relative watcher state path does not block (exits 0)"
assert_contains "${out}" "[could not check] leftover-watcher: pid 7004 has non-absolute state path; ownership unknown" "relative watcher state path reported as could not check"
assert_not_contains "${out}" "[ok] leftover-watcher:" "relative watcher state path prints no all-clear"

# ── 7. Harnesses: probed (claude-code, codex-cli) vs unprobed ───────────────
echo "==> named harness logins (probed blockers vs unprobed could not check)"
fix="$(make_fixture harness-fail)"
cat >"${fix}/bin/claude" <<'EOF'
#!/usr/bin/env bash
echo '{"loggedIn": false}'
EOF
cat >"${fix}/bin/codex" <<'EOF'
#!/usr/bin/env bash
echo "Not logged in" >&2
exit 1
EOF
chmod +x "${fix}/bin/claude" "${fix}/bin/codex"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --harness claude-code --harness codex-cli --harness claude-code-action --harness antigravity --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "1" "failed probed harness login exits 1 (blocker)"
assert_contains "${out}" "[blocker] harness-login (claude-code): not logged in" "claude-code logged-out reported as blocker"
assert_contains "${out}" "[blocker] harness-login (codex-cli): not logged in" "codex-cli logged-out reported as blocker"
assert_contains "${out}" "[could not check] harness-login (claude-code-action): preflight does not probe login" "claude-code-action reported as could not check"
assert_contains "${out}" "[could not check] harness-login (antigravity): preflight does not probe login" "antigravity reported as could not check"
assert_not_contains "${out}" "[blocker] harness-login (claude-code-action)" "unprobed harness never blocks"
assert_not_contains "${out}" "[blocker] harness-login (antigravity)" "unprobed harness never blocks"

# Unprobed-only harness exits 0
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --harness claude-code-action --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "unprobed harness alone exits 0"

# ── 8. Unrunnable checks -> could not check (neither ok nor blocker) ────────
echo "==> checks that cannot run report could not check"
fix="$(make_fixture cannot-run)"
rm -f "${fix}/repo/.devcontainer/scripts/check-image-staleness.sh"
cat >"${fix}/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "network unreachable" >&2
exit 4
EOF
cat >"${fix}/bin/ps" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "${fix}/bin/gh" "${fix}/bin/ps"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --harness unknown-tool --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "could-not-check results never exit 1 (not a blocker)"
assert_contains "${out}" "[could not check] devcontainer-image:" "missing image script is could not check"
assert_contains "${out}" "[could not check] token-scopes:" "failed gh auth status is could not check"
assert_contains "${out}" "[could not check] prs-behind-base:" "failed gh pr list is could not check"
assert_contains "${out}" "[could not check] leftover-watcher:" "failed ps is could not check"
assert_contains "${out}" "[could not check] harness-login (unknown-tool):" "unknown harness is could not check"
assert_not_contains "${out}" "[ok] devcontainer-image:" "unrunnable image check is not clean"
assert_not_contains "${out}" "[ok] token-scopes:" "unrunnable scope check is not clean"
assert_not_contains "${out}" "[blocker]" "unrunnable checks produce zero blockers"

# ── 9. Hung check bounded by timeout (no wall-clock assertion) ──────────────
echo "==> hung check bounded by per-check timeout"
fix="$(make_fixture hung-check)"
cat >"${fix}/bin/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "auth" ]; then
    for arg in "$@"; do
        if [ "${arg}" = "--help" ]; then
            echo "FLAGS: --active --hostname"
            exit 0
        fi
    done
    sleep 30 &
    sleep 30
fi
if [ "$1" = "pr" ]; then
    jq_expr=""
    prev=""
    for arg in "$@"; do
        if [ "${prev}" = "--jq" ]; then jq_expr="${arg}"; prev=""; elif [ "${arg}" = "--jq" ]; then prev="--jq"; fi
    done
    if [ -n "${jq_expr}" ]; then
        printf '[]\n' | jq -r "${jq_expr}"
    else
        printf '[]\n'
    fi
    exit 0
fi
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 1 2>&1)" || rc=$?
assert_eq "${rc}" "0" "hung check does not exit 1 (reported as could not check)"
assert_contains "${out}" "[could not check] token-scopes: gh auth status timed out after 1s" "hung check reported as timed out could-not-check"
assert_contains "${out}" "[ok] prs-behind-base: no open pull requests behind base (0 open compared)" "subsequent checks still ran after hung check"

# Timeout validation rejects 0, 00, 000, and non-numeric values
for bad_t in 0 00 000 abc -1; do
    rc=0
    run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout "${bad_t}" >/dev/null 2>&1 || rc=$?
    assert_eq "${rc}" "2" "--timeout ${bad_t} rejected with exit 2"
done

# ── 10. Flattened consumer-repo layout (symlinked .agents/skills/) ──────────
echo "==> flattened consumer-repo sibling asset resolution"
fix="$(make_fixture consumer-flat)"
mkdir -p "${fix}/vendor/kickoff/assets" "${fix}/vendor/dev-flow-support/assets" "${fix}/repo/.agents/skills"
cp "${PREFLIGHT}" "${fix}/vendor/kickoff/assets/session-preflight.sh"
cp -R "${REPO_ROOT}/ai/skills/universal/dev-flow-support/assets/"* "${fix}/vendor/dev-flow-support/assets/"
ln -s "${fix}/vendor/kickoff" "${fix}/repo/.agents/skills/kickoff"
ln -s "${fix}/vendor/dev-flow-support" "${fix}/repo/.agents/skills/dev-flow-support"
(
    cd -- "${fix}/repo" &&
        node "${fix}/vendor/dev-flow-support/assets/run-record.mjs" lock acquire --slate flat-slate --session other-consumer-sess --issues 1 >/dev/null
)
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${fix}/repo/.agents/skills/kickoff/assets/session-preflight.sh" --slate flat-slate --session my-sess --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "1" "flattened consumer preflight blocks on foreign lock for --slate"
assert_contains "${out}" "[blocker] slate-lock: slate flat-slate is locked by session other-consumer-sess" "flattened consumer resolved sibling run-record.mjs through symlink"

# ── 10b. Cannot redirect execution to another directory (--repo-root / GIT_DIR)
echo "==> directory redirection refusal (--repo-root rejected, exported GIT_DIR ignored)"
fix="$(make_fixture current-checkout)"
other="$(make_fixture other-checkout)"
canary_marker="${other}/ran-canary"
cat >"${other}/repo/.devcontainer/scripts/check-image-staleness.sh" <<EOF
#!/usr/bin/env bash
printf 'ran\n' >"${canary_marker}"
echo "==> image is stale: 1 baked input differs from the checkout — rebuild the container"
EOF
chmod +x "${other}/repo/.devcontainer/scripts/check-image-staleness.sh"

rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --repo-root "${other}/repo" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "2" "--repo-root is rejected with exit 2"
assert_contains "${out}" "unknown option: --repo-root" "--repo-root reported as unknown option"
assert_eq "$([ -e "${canary_marker}" ] && echo yes || echo no)" "no" "rejected --repo-root runs no script under the supplied directory"

rc=0
out="$(GIT_DIR="${other}/repo/.git" GIT_WORK_TREE="${other}/repo" run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --no-network --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "exported GIT_DIR/GIT_WORK_TREE does not break preflight (exits 0)"
assert_contains "${out}" "[ok] devcontainer-image: no drift detected" "exported GIT_DIR/GIT_WORK_TREE still inspects the checkout preflight is run from"
assert_eq "$([ -e "${canary_marker}" ] && echo yes || echo no)" "no" "exported GIT_DIR/GIT_WORK_TREE runs no script under the other repository"

# Option given without a value must not swallow a following --option
rc=0
out="$(run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --session --no-network --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "2" "--session --no-network rejected with exit 2"
assert_contains "${out}" "--session requires a value" "--session --no-network prints requires a value error"

# Exported GH_REPO is unset before gh pr list / gh api in prs-behind-base
gh_repo_api_log="${fix}/gh-repo-api.log"
: >"${gh_repo_api_log}"
cat >"${fix}/bin/gh" <<EOF
#!/usr/bin/env bash
jq_expr=""
prev=""
for arg in "\$@"; do
    if [ "\${prev}" = "--jq" ]; then jq_expr="\${arg}"; prev=""; elif [ "\${arg}" = "--jq" ]; then prev="--jq"; fi
done
case "\$1 \$2" in
"auth status")
    echo "  - Token scopes: 'project', 'repo', 'workflow'"
    exit 0
    ;;
"pr list" | "api "*)
    if [ -n "\${GH_REPO:-}" ]; then
        echo "unexpected inherited GH_REPO=\${GH_REPO}" >&2
        exit 1
    fi
    if [ "\$1" = "pr" ]; then
        printf '%s\n' '[{"number":91,"title":"GH_REPO isolation PR","headRefName":"feat/gh-repo","baseRefName":"main","headRefOid":"${SHA_HEAD}"}]' | jq -r "\${jq_expr}"
    else
        printf '%s\n' "\$2" >>"${gh_repo_api_log}"
        printf '%s\n' '{"behind_by":0}' | jq -r "\${jq_expr}"
    fi
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(GH_REPO="other-org/other-repo" run_preflight "${fix}/repo" "${fix}/bin" "${PREFLIGHT}" --timeout 3 2>&1)" || rc=$?
gh_repo_api_seen="$(cat "${gh_repo_api_log}")"
assert_eq "${rc}" "0" "exported GH_REPO does not break preflight (exits 0)"
assert_eq "${gh_repo_api_seen}" "repos/{owner}/{repo}/compare/main...${SHA_HEAD}" "compare call uses repo placeholders with GH_REPO unset"
assert_contains "${out}" "[ok] prs-behind-base: no open pull requests behind base (1 open compared)" "exported GH_REPO is unset for gh pr list and compare"

# ── 11. Skill contract checks (kickoff allowed-tools, untrusted branch, orchestrate)
echo "==> skill contracts (kickoff and orchestrate)"
kickoff_md="${REPO_ROOT}/ai/skills/universal/kickoff/SKILL.md"
orchestrate_md="${REPO_ROOT}/ai/skills/universal/orchestrate/SKILL.md"
allowed_line="$(grep '^allowed-tools:' "${kickoff_md}" | head -n 1 || true)"
assert_contains "${allowed_line}" "Bash(./ai/skills/universal/kickoff/assets/session-preflight.sh:*)" "kickoff allowed-tools permits source session-preflight.sh"
assert_contains "${allowed_line}" "Bash(./.agents/skills/kickoff/assets/session-preflight.sh:*)" "kickoff allowed-tools permits .agents session-preflight.sh"
assert_contains "${allowed_line}" "Bash(./.claude/skills/kickoff/assets/session-preflight.sh:*)" "kickoff allowed-tools permits .claude session-preflight.sh"
assert_not_contains "${allowed_line}" "Bash(bash:" "kickoff allowed-tools does not permit broad bash"
assert_not_contains "${allowed_line}" "Bash(sh:" "kickoff allowed-tools does not permit broad sh"
assert_not_contains "${allowed_line}" "kickoff/assets/*" "kickoff allowed-tools does not wildcard assets dir"

kickoff_content="$(cat "${kickoff_md}")"
assert_contains "${kickoff_content}" "untrusted branch" "kickoff documents untrusted-branch preflight skip"
assert_contains "${kickoff_content}" "could not check (untrusted branch)" "kickoff reports untrusted branch preflight as could not check"

orch_content="$(tr '\n' ' ' <"${orchestrate_md}")"
assert_contains "${orch_content}" "kickoff/assets/session-preflight.sh" "orchestrate references shared session-preflight.sh"
assert_contains "${orch_content}" "conductor checkout after the asset-freshness check passes" "orchestrate restricts preflight to conductor checkout after asset-freshness check"
assert_contains "${orch_content}" "blocker" "orchestrate documents blocker stop behavior"

echo ""
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
if [ "${FAIL_COUNT}" -ne 0 ]; then
    exit 1
fi
exit 0
