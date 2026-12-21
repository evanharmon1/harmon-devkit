#!/usr/bin/env bash
# test-session-preflight.sh — offline unit tests for the shared session preflight
# (ai/skills/universal/kickoff/assets/session-preflight.sh).
#
# Uses isolated temporary repositories and stubbed binaries (zero network, zero
# mutation of the live repository). Covers all six checks, blocker vs warning
# severities, could-not-check handling, per-check timeout bounds, read-only
# preservation, flattened consumer-repo resolution, and skill contracts.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
unset GH_TOKEN GITHUB_TOKEN GH_HOST GH_REPO GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN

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
    if grep -F "${needle}" <<<"${haystack}" >/dev/null; then
        pass "${label}"
    else
        fail "${label} (missing '${needle}' in output: ${haystack})"
    fi
    return 0
}

assert_not_contains() {
    local haystack="$1" needle="$2" label="$3"
    if grep -F "${needle}" <<<"${haystack}" >/dev/null; then
        fail "${label} (unexpected '${needle}' in output: ${haystack})"
    else
        pass "${label}"
    fi
    return 0
}

TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-session-preflight.XXXXXX")"
trap 'rm -rf "${TEST_TMP}"' EXIT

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

    # Default fresh image staleness script
    cat >"${repo}/.devcontainer/scripts/check-image-staleness.sh" <<'EOF'
#!/usr/bin/env bash
echo "==> image staleness: no drift detected"
EOF
    chmod +x "${repo}/.devcontainer/scripts/check-image-staleness.sh"

    # Marker that this repo expects project scope (matches status.sh convention)
    printf '#!/usr/bin/env bash\n' >"${repo}/scripts/setup-github-project.sh"
    chmod +x "${repo}/scripts/setup-github-project.sh"

    # Default clean stub binaries
    cat >"${bin}/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
"auth status")
    cat <<'OUT'
github.com
  ✓ Logged in to github.com account tester (keyring)
  - Active account: true
  - Token scopes: 'gist', 'project', 'read:org', 'repo', 'workflow'
OUT
    exit 0
    ;;
"auth token")
    echo "gho_stub_token"
    exit 0
    ;;
"pr list")
    echo '[{"number":10,"title":"Clean PR","headRefName":"feat/clean","baseRefName":"main","mergeStateStatus":"CLEAN"}]'
    exit 0
    ;;
esac
echo "unexpected gh args: $*" >&2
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

# Run preflight with stubbed PATH (keeping standard system dirs behind stub bin,
# excluding real herdr so host herdr state cannot interfere with unit tests).
run_preflight() {
    local bin="$1" script_path="$2"
    shift 2
    local clean_path="${bin}"
    # Build a minimal tool directory linking required system utilities without real herdr/claude/codex/gh
    local sys_bin="${bin}/../sysbin"
    if [ ! -d "${sys_bin}" ]; then
        mkdir -p "${sys_bin}"
        local tool resolved
        for tool in bash sh env cat grep sed awk tr cut head tail wc basename dirname mkdir rm mktemp sleep kill git node jq timeout gtimeout; do
            if resolved="$(command -v "${tool}" 2>/dev/null)"; then
                ln -sf "${resolved}" "${sys_bin}/${tool}"
            fi
        done
    fi
    clean_path="${bin}:${sys_bin}"
    PATH="${clean_path}" "${script_path}" "$@"
}

snapshot_tree() {
    local root="$1"
    (
        cd -- "${root}" &&
            find . -not -path './.git/FETCH_HEAD' | LC_ALL=C sort | while IFS= read -r p; do
                if [ -f "${p}" ]; then
                    printf 'F %s %s\n' "${p}" "$(wc -c <"${p}" | tr -d ' ')"
                elif [ -d "${p}" ]; then
                    printf 'D %s\n' "${p}"
                fi
            done
    )
}

echo "=== session-preflight.sh unit tests ==="

# ── 1. Clean run + read-only invariant ──────────────────────────────────────
echo "==> clean run and read-only invariant"
fix="$(make_fixture clean)"
before_snap="$(snapshot_tree "${fix}/repo")"
out=""
rc=0
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --harness claude-code --harness codex-cli --timeout 3 2>&1)" || rc=$?
after_snap="$(snapshot_tree "${fix}/repo")"
assert_eq "${rc}" "0" "clean run exits 0"
assert_eq "${after_snap}" "${before_snap}" "preflight writes nothing to repo or .git"
assert_contains "${out}" "[ok] devcontainer-image:" "clean devcontainer image reported ok"
assert_contains "${out}" "[ok] token-scopes:" "clean token scopes reported ok"
assert_contains "${out}" "[ok] slate-lock:" "clean slate locks reported ok"
assert_contains "${out}" "[ok] prs-behind-base:" "clean PRs reported ok"
assert_contains "${out}" "[ok] leftover-watcher:" "clean watcher reported ok"
assert_contains "${out}" "[ok] harness-login (claude-code):" "claude-code login reported ok"
assert_contains "${out}" "[ok] harness-login (codex-cli):" "codex-cli login reported ok"
assert_contains "${out}" "Summary: blockers=0 warnings=0 could_not_check=0" "clean summary counts zero findings"

# ── 2. Stale devcontainer image (warning, exit 0) ───────────────────────────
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
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "stale image does not block (exits 0)"
assert_contains "${out}" "[warning] devcontainer-image:" "stale image reported as warning"
assert_contains "${out}" "claude-statusline.sh" "stale image lists drifted input"
assert_not_contains "${out}" "[blocker] devcontainer-image:" "stale image is never a blocker"

# ── 3. Missing token scopes (warning, exit 0) ───────────────────────────────
echo "==> missing token scopes"
fix="$(make_fixture missing-scopes)"
cat >"${fix}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
"auth status")
    cat <<'OUT'
github.com
  ✓ Logged in to github.com account tester (keyring)
  - Active account: true
  - Token scopes: 'repo', 'workflow'
OUT
    exit 0
    ;;
"pr list")
    echo '[]'
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "missing optional token scope does not block (exits 0)"
assert_contains "${out}" "[warning] token-scopes:" "missing project scope reported as warning"
assert_contains "${out}" "project" "warning names missing project scope"
assert_not_contains "${out}" "[blocker] token-scopes:" "missing token scope is never a blocker"

# ── 4. Slate lock: live foreign session (blocker) vs dead session (warning) ─
echo "==> slate lock (live foreign session vs dead session vs own session)"
fix="$(make_fixture slate-locks)"
(
    cd -- "${fix}/repo" &&
        node "${RUN_RECORD_MJS}" lock acquire --slate test-slate --session other-live-sess --issues 2512 >/dev/null
)

# 4a. Foreign live session (running process matches session name) -> blocker, exit 1
cat >"${fix}/bin/ps" <<'EOF'
#!/usr/bin/env bash
echo "  4242 claude --session other-live-sess"
EOF
chmod +x "${fix}/bin/ps"
rc=0
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --slate test-slate --session my-sess --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "1" "live foreign slate lock exits 1 (blocker)"
assert_contains "${out}" "[blocker] slate-lock:" "live foreign slate lock reported as blocker"
assert_contains "${out}" "other-live-sess" "blocker names locking session"

# 4b. Own session -> ok, exit 0
rc=0
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --slate test-slate --session other-live-sess --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "own slate lock exits 0"
assert_contains "${out}" "[ok] slate-lock: slate test-slate is held by this session (other-live-sess)" "own slate lock reported ok"

# 4c. Dead session (no matching process) -> warning with recovery command, exit 0
cat >"${fix}/bin/ps" <<'EOF'
#!/usr/bin/env bash
echo "  100 /bin/bash"
EOF
chmod +x "${fix}/bin/ps"
rc=0
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --slate test-slate --session my-sess --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "dead session slate lock does not block (exits 0)"
assert_contains "${out}" "[warning] slate-lock:" "dead session slate lock reported as warning"
assert_contains "${out}" "lock release --slate test-slate" "dead session lock includes recovery command"
assert_not_contains "${out}" "[blocker] slate-lock:" "dead session lock is never a blocker"

# 4d. Live foreign session detected via herdr agent matching plan.lanes[].lane -> blocker, exit 1
mkdir -p "${fix}/repo/.git/dev-flow-v2/slates/test-slate"
cat >"${fix}/repo/.git/dev-flow-v2/slates/test-slate/plan.json" <<'EOF'
{"revisions":[{"plan":{"lanes":[{"lane":"lane-999"}]}}]}
EOF
cat >"${fix}/bin/herdr" <<'EOF'
#!/usr/bin/env bash
echo '{"result":{"agents":[{"name":"lane-999","agent_status":"working","cwd":"/tmp/wt/.worktrees/lane-999"}]}}'
EOF
chmod +x "${fix}/bin/herdr"
rc=0
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --slate test-slate --session my-sess --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "1" "herdr active lane classifies foreign slate lock as live blocker (exits 1)"
assert_contains "${out}" "[blocker] slate-lock:" "herdr active lane reported as blocker"
assert_contains "${out}" "herdr lane lane-999" "herdr blocker cites active lane"
rm -f "${fix}/bin/herdr"

# ── 5. Open PRs behind base (warning, exit 0) ───────────────────────────────
echo "==> open PRs behind base"
fix="$(make_fixture behind-prs)"
cat >"${fix}/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
"auth status")
    cat <<'OUT'
github.com
  - Token scopes: 'project', 'repo', 'workflow'
OUT
    exit 0
    ;;
"pr list")
    echo '[{"number":42,"title":"Stale feature","headRefName":"feat/old","baseRefName":"main","mergeStateStatus":"BEHIND"},{"number":43,"title":"Fresh PR","headRefName":"feat/new","baseRefName":"main","mergeStateStatus":"CLEAN"}]'
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "${fix}/bin/gh"
rc=0
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "behind-base PR does not block (exits 0)"
assert_contains "${out}" "[warning] prs-behind-base: #42 (feat/old behind main): Stale feature" "behind-base PR reported as warning"
assert_not_contains "${out}" "#43" "clean PR not flagged as behind"

# ── 6. Leftover watcher process (warning, exit 0) ───────────────────────────
echo "==> leftover watcher process"
fix="$(make_fixture watcher)"
cat >"${fix}/bin/ps" <<'EOF'
#!/usr/bin/env bash
echo "  100 /bin/bash"
echo "  9991 bash /repo/ai/skills/universal/orchestrate/assets/lane-watch.sh --state-file state"
EOF
chmod +x "${fix}/bin/ps"
rc=0
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "leftover watcher does not block (exits 0)"
assert_contains "${out}" "[warning] leftover-watcher:" "leftover watcher reported as warning"
assert_contains "${out}" "pid 9991" "leftover watcher names PID"

# ── 7. Failed login for named harnesses (blocker, exit 1) ───────────────────
echo "==> failed login for named harnesses"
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
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --harness claude-code --harness codex-cli --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "1" "failed harness login exits 1 (blocker)"
assert_contains "${out}" "[blocker] harness-login (claude-code): not logged in" "claude-code logged-out reported as blocker"
assert_contains "${out}" "[blocker] harness-login (codex-cli): not logged in" "codex-cli logged-out reported as blocker"

# ── 8. Check that cannot run -> could not check (neither ok nor blocker) ────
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
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --harness unknown-tool --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "could-not-check results never exit 1 (not a blocker)"
assert_contains "${out}" "[could not check] devcontainer-image:" "missing image script is could not check"
assert_contains "${out}" "[could not check] token-scopes:" "failed gh auth status is could not check"
assert_contains "${out}" "[could not check] prs-behind-base:" "failed gh pr list is could not check"
assert_contains "${out}" "[could not check] leftover-watcher:" "failed ps is could not check"
assert_contains "${out}" "[could not check] harness-login (unknown-tool):" "unknown harness is could not check"
assert_not_contains "${out}" "[ok] devcontainer-image:" "unrunnable image check is not clean"
assert_not_contains "${out}" "[ok] token-scopes:" "unrunnable scope check is not clean"
assert_not_contains "${out}" "[blocker]" "unrunnable checks produce zero blockers"

# ── 9. Hung check bounded by timeout (does not hang preflight) ──────────────
echo "==> hung check bounded by per-check timeout"
fix="$(make_fixture hung-check)"
cat >"${fix}/bin/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "auth" ]; then
    # Hang (including a child process holding stdout open) to verify file-captured timeout
    sleep 30 &
    sleep 30
fi
if [ "$1" = "pr" ]; then
    echo '[]'
    exit 0
fi
exit 1
EOF
chmod +x "${fix}/bin/gh"
start_ts=$SECONDS
rc=0
out="$(run_preflight "${fix}/bin" "${PREFLIGHT}" --repo-root "${fix}/repo" --timeout 1 2>&1)" || rc=$?
elapsed=$((SECONDS - start_ts))
assert_eq "${rc}" "0" "hung check does not exit 1 (reported as could not check)"
assert_contains "${out}" "[could not check] token-scopes: gh auth status timed out after 1s" "hung check reported as timed out could-not-check"
assert_contains "${out}" "[ok] prs-behind-base:" "subsequent checks still ran after hung check"
if [ "${elapsed}" -le 6 ]; then
    pass "hung check completed promptly (${elapsed}s <= 6s)"
else
    fail "hung check took too long (${elapsed}s > 6s)"
fi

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
        node "${fix}/vendor/dev-flow-support/assets/run-record.mjs" lock acquire --slate flat-slate --session dead-consumer-sess --issues 1 >/dev/null
)
rc=0
out="$(run_preflight "${fix}/bin" "${fix}/repo/.agents/skills/kickoff/assets/session-preflight.sh" --repo-root "${fix}/repo" --slate flat-slate --session my-sess --timeout 3 2>&1)" || rc=$?
assert_eq "${rc}" "0" "flattened consumer preflight exits 0 on dead lock"
assert_contains "${out}" "[warning] slate-lock: slate flat-slate lock left by dead session dead-consumer-sess" "flattened consumer resolved sibling run-record.mjs through symlink"

# ── 11. Skill contract checks (kickoff allowed-tools & orchestrate hook) ────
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

orch_content="$(cat "${orchestrate_md}")"
assert_contains "${orch_content}" "kickoff/assets/session-preflight.sh" "orchestrate references shared session-preflight.sh"
assert_contains "${orch_content}" "blocker" "orchestrate documents blocker stop behavior"

echo ""
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
if [ "${FAIL_COUNT}" -ne 0 ]; then
    exit 1
fi
exit 0
