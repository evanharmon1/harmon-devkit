#!/usr/bin/env bash
# test-setup-remote.sh — test `task setup:remote` end to end in a fixture repo:
# idempotency, the lefthook shim, frozen dependency installs, and sibling clones
# into the checkout's parent directory (stubbed lefthook/pnpm/uv/terraform/gh and a local
# bare repository as the sibling — no network).
#
# Run via `task test:setup-remote`.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO_ROOT="$PWD"

unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_HOST
unset GIT_SSH_COMMAND # a host may set one; the default (unset) case is what is under test
unset NODE_OPTIONS GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
unset CLAUDE_CODE_REMOTE
unset HARMON_PREFIX HARMON_BIN CLAUDE_ENV_FILE
# Hermetic git: a platform may inject config (SSH->HTTPS rewrites, hooks paths).
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# Command-scope config is inherited by every Git child, including clones and fetches.
# Keep the full tree digest stable without touching user or repository settings.
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=gc.auto GIT_CONFIG_VALUE_1=0

# scripts/setup-remote.sh resolves the checkout with pwd -P (physical); a
# symlinked TMPDIR such as macOS's /var would otherwise make the printed and
# asserted paths differ (#1457).
# Two steps, each stopped by its own || exit 1 (not left to set -e): one
# command, cd "$(mktemp -d)", would swallow a failed mktemp and `cd ""` would
# resolve the checkout itself as the directory the trap removes.
TMP="$(mktemp -d "${TMPDIR:-/tmp}/setup-remote.XXXXXX")" || exit 1
TMP="$(cd "${TMP}" && pwd -P)" || exit 1
# A scenario may chmod a directory read-only; restore write access before removing it.
trap 'chmod -R u+w "${TMP}" 2>/dev/null; rm -rf "${TMP}"' EXIT
# Never let remote PATH preparation expose the host's real /usr/local tools
# to fixtures that deliberately hide them.
export HARMON_PREFIX="${TMP}/unmanaged-prefix"

fail() { # shell-robustness: ok — this reporter always exits 1
    echo "TEST FAIL: $*" >&2
    exit 1
}

# --- A local bare repository standing in for a sibling on GitHub ---
BARE_BASE="${TMP}/bare-upstream"
mkdir -p "${BARE_BASE}/test-owner"
for name in sibling-a sibling-b; do
    git init -q --bare -b main "${BARE_BASE}/test-owner/${name}.git"
    git clone -q "${BARE_BASE}/test-owner/${name}.git" "${TMP}/seed-${name}" 2>/dev/null
    git -C "${TMP}/seed-${name}" -c user.name=Test -c user.email=test@example.com \
        commit -q --allow-empty -m "initial commit"
    git -C "${TMP}/seed-${name}" push -q origin HEAD:main 2>/dev/null
done

# --- A PATH holding only the tools the task needs, so a real lefthook/pnpm/uv on
# the host cannot leak into (or be missing from) a scenario. ---
MIN_BIN="${TMP}/minbin"
mkdir -p "${MIN_BIN}"
for tool in ps python3 bash env git task dirname basename mktemp mv rm mkdir find cat sed grep sort cksum \
    xargs kill sleep uname head tr wc cp chmod ln touch id printf ls date; do
    src="$(command -v "$tool" 2>/dev/null || true)"
    [ -n "$src" ] && [ -x "$src" ] && ln -sf "$src" "${MIN_BIN}/${tool}"
done
REAL_LEFTHOOK="$(command -v lefthook 2>/dev/null || true)"

STUB_BIN="${TMP}/stubs"
LOG_DIR="${TMP}/logs"
mkdir -p "${STUB_BIN}" "${LOG_DIR}"

# lefthook: installs a pre-push shim only when it is missing or different.
cat >"${STUB_BIN}/lefthook" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG_DIR}/lefthook.log"
[ "${STUB_LEFTHOOK:-}" = "fail" ] && { echo "lefthook: simulated failure" >&2; exit 1; }
[ "${1:-}" = "install" ] || exit 2
[ "${STUB_CHECKOUT_HISTORY:-}" != slow ] || echo lefthook >>"${STUB_LOG_DIR}/history-events.log"
[ "${STUB_MUTATE_SETUP:-}" != 1 ] || printf "mutation\n" > .git/setup-mutation
[ "${STUB_MUTATE_SETUP:-}" != content ] || printf "mutation\n" >> lefthook.yml
hook=.git/hooks/pre-push
body='#!/bin/sh
# lefthook shim (stub)
exec lefthook run pre-push "$@"'
mkdir -p .git/hooks
if [ ! -f "$hook" ] || [ "$(cat "$hook")" != "$body" ]; then
    printf '%s\n' "$body" >"$hook"
    chmod +x "$hook"
fi
EOF
for tool in pnpm uv terraform; do
    cat >"${STUB_BIN}/${tool}" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"\${STUB_LOG_DIR}/${tool}.log"
echo "\${CI-unset}" >>"\${STUB_LOG_DIR}/${tool}.ci"
[ "\${STUB_STRAY_STATUS:-}" != 1 ] || echo '==> setup:remote completed with warnings: stray tool output'
if [ -n "\${EXPECTED_SIBLING:-}" ]; then
    [ -d "\${EXPECTED_SIBLING}/.git" ] || exit 98
    [ "\$(git -C "\$EXPECTED_SIBLING" rev-parse origin/main)" = "\$EXPECTED_SIBLING_HEAD" ] || exit 97
fi
exit 0
EOF
done
# gh: authenticated; clones owner/repo from the local bare repository or fails.
cat >"${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"\${STUB_LOG_DIR}/gh.log"
if [ "\$1" = "auth" ] && [ "\$2" = "status" ]; then exit 0; fi
if [ "\$1" = "repo" ] && [ "\$2" = "clone" ]; then
    upstream="${BARE_BASE}/\$3.git"
    [ -d "\$upstream" ] || { echo "gh: repository \$3 not found" >&2; exit 1; }
    exec git clone --quiet "\$upstream" "\$4"
fi
echo "unexpected gh call: \$*" >&2
exit 1
EOF
# git: refuse any network URL so a regression cannot reach out.
REAL_GIT="$(command -v git)"
cat >"${STUB_BIN}/git" <<EOF
#!/usr/bin/env bash
[ -z "\${STUB_LOG_DIR:-}" ] || echo "\${GIT_SSH_COMMAND-unset}" >>"\${STUB_LOG_DIR}/git-ssh.log"
# Record effective configuration from the actual Git child, before executing it.
if [ -n "\${STUB_LOG_DIR:-}" ]; then
    config_dir=()
    [ "\${1:-}" != -C ] || config_dir=(-C "\$2")
    maintenance="\$("${REAL_GIT}" "\${config_dir[@]}" config --bool maintenance.auto 2>/dev/null || true)"
    gc="\$("${REAL_GIT}" "\${config_dir[@]}" config --int gc.auto 2>/dev/null || true)"
    printf '%s|%s|%s\n' "\$*" "\$maintenance" "\$gc" >>"\${STUB_LOG_DIR}/git-maintenance.log"
fi
if [ -n "\${STUB_CHECKOUT_HISTORY:-}" ]; then
    if [ "\$*" = 'rev-parse --is-shallow-repository' ]; then
        echo probe >>"\${STUB_LOG_DIR}/history.log"
        [ "\${STUB_CHECKOUT_HISTORY}" != probe-fail ] || exit 1
        if [ "\${STUB_CHECKOUT_HISTORY}" = full ] || [ -f "\${STUB_LOG_DIR}/unshallow.done" ]; then
            echo false
        else
            echo true
        fi
        exit 0
    elif [ "\${1:-}" = fetch ]; then
        echo "\$*" >>"\${STUB_LOG_DIR}/unshallow.log"
        [ "\$*" = 'fetch --unshallow origin' ] || exit 99
        case "\${STUB_CHECKOUT_HISTORY}" in
        fail) exit 1 ;;
        slow) sleep 60 ;;
        incomplete) exit 0 ;;
        esac
        touch "\${STUB_LOG_DIR}/unshallow.done"
        exit 0
    fi
fi
for arg in "\$@"; do
    if [ "\$arg" = fetch ] && [ "\${STUB_FETCH_FAIL_DIR:-}" = "\${2:-}" ]; then
        echo "simulated fetch failure" >&2
        exit 1
    fi
    case "\$arg" in
    http://* | https://* | ssh://* | git@*)
        echo "ERROR: network URL attempted in offline test: \$arg" >&2
        exit 99
        ;;
    esac
done
# Transport-only fixture rewrite: identity queries still see the network URL,
# while fetch itself stays offline. Real insteadOf identity tests are separate.
if [ "\${3:-}" = fetch ] && [ -n "\${STUB_NETWORK_FETCH_BASE:-}" ]; then
    exec "${REAL_GIT}" \
        -c "url.file://\${STUB_NETWORK_FETCH_BASE}/test-owner/sibling-a.git.insteadOf=https://example.test/test-owner/SIBLING-a" \
        -c "url.file://\${STUB_NETWORK_FETCH_BASE}/test-owner/.insteadOf=https://example.test/TEST-owner/" \
        -c "url.file://\${STUB_NETWORK_FETCH_BASE}/.insteadOf=http://example.test/" \
        -c "url.file://\${STUB_NETWORK_FETCH_BASE}/.insteadOf=git://example.test/" \
        -c "url.file://\${STUB_NETWORK_FETCH_BASE}/.insteadOf=https://example.test/" \
        -c "url.file://\${STUB_NETWORK_FETCH_BASE}/.insteadOf=git@example.test:" \
        -c "url.file://\${STUB_NETWORK_FETCH_BASE}/.insteadOf=ssh://git@example.test/" \
        -c "url.file://\${STUB_NETWORK_FETCH_BASE}/.insteadOf=git@[2001:db8::1]:" \
        -c "url.file://\${STUB_NETWORK_FETCH_BASE}/.insteadOf=[2001:db8::1]:" "\$@"
fi
exec "${REAL_GIT}" "\$@"
EOF
chmod +x "${STUB_BIN}"/*

# A repository generated without a devcontainer ships setup:remote (and this test)
# but not the bootstrap script: the sibling-clone scenarios then cannot run, and the
# task is expected to say it skipped the related repos.
HAVE_BOOTSTRAP=0
if [ -f "${REPO_ROOT}/.devcontainer/scripts/bootstrap-related-repos.sh" ]; then
    HAVE_BOOTSTRAP=1
else
    echo "skip: .devcontainer/scripts/bootstrap-related-repos.sh is absent; the sibling-clone scenarios are skipped"
fi

# make_fixture <name> <related-repos.txt content|-> — a git repository standing in
# for a rendered template repo, one directory below a writable parent. The real
# scripts are copied in; the Taskfile is the repository's own (run via -t/-d).
make_fixture() {
    local name="$1" related="$2"
    FIX_PARENT="${TMP}/${name}"
    FIX="${FIX_PARENT}/checkout"
    mkdir -p "${FIX}/scripts" "${FIX}/.devcontainer/scripts"
    # These scenarios test preparation's compact summary. Persistence failure
    # and shadow warnings are tested separately with distinct output streams.
    export CLAUDE_ENV_FILE="${FIX_PARENT}/session-env.sh"
    git init -q "${FIX}"
    cp "${REPO_ROOT}/scripts/setup-remote.sh" "${FIX}/scripts/setup-remote.sh"
    printf '%s\n' '#!/usr/bin/env bash' 'terraform from-helper' >"${FIX}/scripts/terraform-validate.sh"
    cp "${REPO_ROOT}/scripts/session-start-remote.sh" "${FIX}/scripts/session-start-remote.sh"
    cp "${REPO_ROOT}/scripts/reconcile-toolchain.sh" "${FIX}/scripts/reconcile-toolchain.sh"
    if [ "$HAVE_BOOTSTRAP" = 1 ]; then
        cp "${REPO_ROOT}/.devcontainer/scripts/bootstrap-related-repos.sh" "${FIX}/.devcontainer/scripts/"
        cp "${REPO_ROOT}/.devcontainer/scripts/fetch-related-repos.sh" "${FIX}/.devcontainer/scripts/"
        cp "${REPO_ROOT}/.devcontainer/scripts/parse-related-repo.sh" "${FIX}/.devcontainer/scripts/"
    fi
    printf 'pre-push:\n  commands:\n    noop:\n      run: "true"\n' >"${FIX}/lefthook.yml"
    if [ "$related" != "-" ]; then
        printf '%s\n' "$related" >"${FIX}/.devcontainer/related-repos.txt"
    fi
}

# run_setup <path-dirs> [ENV=val ...] — `task setup:remote` in $FIX; sets rc, OUT, ERR.
run_setup() {
    local pathdirs="$1"
    shift
    rc=0
    OUT="${TMP}/out.txt"
    ERR="${TMP}/err.txt"
    (
        cd "${FIX}"
        export PATH="${pathdirs}"
        export STUB_LOG_DIR="${LOG_DIR}"
        export RELATED_REPOS_GIT_BASE_URL="file://${BARE_BASE}/"
        for kv in "$@"; do export "$kv"; done
        task --silent -t "${REPO_ROOT}/Taskfile.yml" -d "${RUN_DIR:-${FIX}}" setup:remote
    ) >"${OUT}" 2>"${ERR}" || rc=$?
}

# all_output — both streams: task's grouped output folds stderr into stdout.
all_output() { cat "${OUT}" "${ERR}"; }

# output_has <pattern> — grep the captured files directly: piping a writer into
# grep -q under pipefail can fail on SIGPIPE although the text is present (#1508).
output_has() { grep -q -- "$1" "${OUT}" "${ERR}"; }

# digest <dir> — every path and every file's content, so "changes nothing" means it.
digest() {
    (cd "$1" && find . | LC_ALL=C sort && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 cksum)
}

assert_unchanged() {
    local before="$1" after="$2"
    [ "$before" = "$after" ] || fail "the second run changed the tree:
$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") || true)"
}

assert_maintenance_disabled() {
    local repo="$1"
    # A descendant shell and repository-local conflicting settings prove that
    # the effective command-scope settings reach cloned repositories as well.
    [ "$(bash -c 'git -C "$1" config --bool maintenance.auto' _ "$repo")" = false ] || fail "maintenance.auto enabled in $repo"
    [ "$(bash -c 'git -C "$1" config --int gc.auto' _ "$repo")" = 0 ] || fail "gc.auto enabled in $repo"
}

# Require every observed operation of this kind to carry both settings.
assert_git_maintenance() {
    local log="$1" operation="$2"
    awk -F '|' -v op="$operation" '
        $1 ~ op { seen = 1; if ($2 != "false" || $3 != "0") bad = 1 }
        END { exit !(seen && !bad) }
    ' "$log"
}

# The uncloneable entry comes first so a later entry proves the run continues.
RELATED='test-owner/missing-repo
test-owner/sibling-a # inline comments are ignored
test-owner/existing-repo
test-owner/sibling-b@main'

STUBS_PATH="${STUB_BIN}:${MIN_BIN}"

# --- Scenario 1+2: first run prepares the checkout, second run changes nothing ---
echo "==> task setup:remote prepares a checkout and its siblings"
make_fixture main "$RELATED"
mkdir -p "${FIX_PARENT}/existing-repo"
echo "custom-content" >"${FIX_PARENT}/existing-repo/marker.txt"
rm -f "${LOG_DIR}"/*.log
run_setup "${STUBS_PATH}"
[ "$rc" -eq 0 ] || fail "first run must succeed (rc=$rc): $(all_output)"
if [ "$HAVE_BOOTSTRAP" = 1 ]; then
    [ -d "${FIX_PARENT}/sibling-a/.git" ] || fail "sibling-a must be cloned into the checkout's parent"
    [ -d "${FIX_PARENT}/sibling-b/.git" ] || fail "sibling-b (listed after the failing entry) must be cloned: the run continues"
    for sibling in "${FIX_PARENT}/sibling-a" "${FIX_PARENT}/sibling-b"; do
        git -C "$sibling" config --local maintenance.auto true
        git -C "$sibling" config --local gc.auto 1
        assert_maintenance_disabled "$sibling"
    done
    [ ! -e "${FIX_PARENT}/missing-repo" ] || fail "an uncloneable repository must leave nothing behind"
    [ "$(cat "${FIX_PARENT}/existing-repo/marker.txt")" = "custom-content" ] || fail "an existing directory must not be modified"
    [ ! -d "${FIX_PARENT}/existing-repo/.git" ] || fail "an existing directory must not be cloned over"
    [ -z "$(find "${FIX_PARENT}" -name '.bootstrap-*' -print -quit)" ] || fail "no temporary bootstrap directory may survive"
    output_has 'WARNING: failed to clone test-owner/missing-repo' || fail "the uncloneable repository must produce a warning: $(all_output)"
    output_has "Skipping existing-repo" || fail "the existing directory must be reported as skipped"
    output_has "cloned into ${FIX_PARENT}" || fail "the task must print where it cloned"
    output_has 'reference context' || fail "the task must say siblings are reference context"
    output_has 'private to you' || fail "the task must state that the target directory must be private to the user"
    assert_git_maintenance "${LOG_DIR}/git-maintenance.log" '^clone ' || fail "clone child did not inherit maintenance settings"
    [ -s "${LOG_DIR}/git-ssh.log" ] || fail "expected git to be invoked with GIT_SSH_COMMAND recorded"
    [ "$(sort -u "${LOG_DIR}/git-ssh.log")" = "ssh -oBatchMode=yes" ] || fail "git must run with GIT_SSH_COMMAND=\"ssh -oBatchMode=yes\" (so an ssh remote cannot prompt), got: $(sort -u "${LOG_DIR}/git-ssh.log")"
    output_has "session's own repository" || fail "the task must say siblings cannot be pushed from Claude Code on the web"
else
    output_has 'is not present in this repository' || fail "without the bootstrap script the task must report the related repos as skipped: $(all_output)"
    [ -z "$(find "${FIX_PARENT}" -mindepth 1 -maxdepth 1 ! -name checkout ! -name existing-repo -print -quit)" ] || fail "nothing may be cloned without the bootstrap script"
fi

echo "==> maintenance observation detects a missing setting"
(
    export STUB_LOG_DIR="${TMP}/maintenance-negative"
    mkdir -p "$STUB_LOG_DIR"
    export GIT_CONFIG_COUNT=1
    # Place a physical temporary parent inside a checkout to exercise the
    # ancestor-config leak even when the caller's TMPDIR is outside a repo.
    git init -q "${TMP}/maintenance-checkout"
    git -C "${TMP}/maintenance-checkout" config --local gc.auto 0
    [ "$(git -C "${TMP}/maintenance-checkout" config --int gc.auto)" = 0 ] || fail "checkout config setup failed"
    mkdir -p "${TMP}/maintenance-checkout/temp-parent"
    temp_parent="$(cd "${TMP}/maintenance-checkout/temp-parent" && pwd -P)"
    isolated="$(mktemp -d "${temp_parent}/negative.XXXXXX")" || fail "negative control temp directory failed"
    cd "$isolated"
    [ "$(env -u GIT_CEILING_DIRECTORIES git config --int gc.auto)" = 0 ] || fail "ancestor config leak was not reproduced"
    export GIT_CEILING_DIRECTORIES="$temp_parent"
    "${STUB_BIN}/git" --version >/dev/null
    if assert_git_maintenance "${STUB_LOG_DIR}/git-maintenance.log" '^--version$'; then
        fail "maintenance assertion accepted missing gc.auto"
    fi
    grep -Eq '^--version\|false\|$' "${STUB_LOG_DIR}/git-maintenance.log" || fail "negative control failed for the wrong reason"
)

echo "==> .git/hooks/pre-push is the lefthook shim"
[ -x "${FIX}/.git/hooks/pre-push" ] || fail "pre-push must be installed and executable"
grep -q 'lefthook' "${FIX}/.git/hooks/pre-push" || fail "pre-push must be the lefthook shim"

echo "==> a second run succeeds and changes nothing"
before="$(digest "${FIX_PARENT}")"
run_setup "${STUBS_PATH}"
[ "$rc" -eq 0 ] || fail "second run must succeed (rc=$rc): $(all_output)"
after="$(digest "${FIX_PARENT}")"
assert_unchanged "$before" "$after"
[ "$(wc -l <"${LOG_DIR}/lefthook.log" | tr -d ' ')" -eq 2 ] || fail "lefthook install must run on each invocation (idempotent, not skipped)"

echo "==> the idempotence assertion rejects a real second-run mutation"
(
    make_fixture mutation -
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "negative-control first run failed: $(all_output)"
    before="$(digest "${FIX_PARENT}")"
    run_setup "${STUBS_PATH}" STUB_MUTATE_SETUP=1
    [ "$rc" -eq 0 ] || fail "negative-control second run failed: $(all_output)"
    after="$(digest "${FIX_PARENT}")"
    if (assert_unchanged "$before" "$after") >"${TMP}/negative-control.out" 2>&1; then
        fail "idempotence assertion accepted a second-run mutation"
    fi
    grep -q 'the second run changed the tree' "${TMP}/negative-control.out" || fail "negative control failed for the wrong reason"
)

echo "==> the idempotence assertion rejects content-only mutation"
(
    make_fixture content-mutation -
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "content negative-control first run failed: $(all_output)"
    before_paths="$(cd "${FIX_PARENT}" && find . | LC_ALL=C sort)"
    before="$(digest "${FIX_PARENT}")"
    run_setup "${STUBS_PATH}" STUB_MUTATE_SETUP=content
    [ "$rc" -eq 0 ] || fail "content negative-control second run failed: $(all_output)"
    [ "$before_paths" = "$(cd "${FIX_PARENT}" && find . | LC_ALL=C sort)" ] || fail "content mutation changed path list"
    after="$(digest "${FIX_PARENT}")"
    if (assert_unchanged "$before" "$after") >"${TMP}/content-negative-control.out" 2>&1; then
        fail "idempotence assertion accepted a content-only mutation"
    fi
    grep -q 'the second run changed the tree' "${TMP}/content-negative-control.out" || fail "content negative control failed for the wrong reason"
)

if [ "$HAVE_BOOTSTRAP" = 1 ]; then
    echo "==> a cached sibling is fetched forward without changing its checkout"
    sibling="${FIX_PARENT}/sibling-a"
    old_head="$(git -C "$sibling" rev-parse HEAD)"
    echo 'local work' >"${sibling}/local-work.txt"
    git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
        commit -q --allow-empty -m 'new upstream commit'
    git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main
    new_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "fetch-forward run must succeed: $(all_output)"
    [ "$(git -C "$sibling" rev-parse origin/main)" = "$new_head" ] || fail "existing sibling must see new upstream commit"
    [ "$(git -C "$sibling" rev-parse HEAD)" = "$old_head" ] || fail "fetch must not move the checkout"
    [ "$(cat "${sibling}/local-work.txt")" = 'local work' ] || fail "fetch must preserve local work"
    assert_git_maintenance "${LOG_DIR}/git-maintenance.log" '(^| )fetch( |$)' || fail "fetch child did not inherit maintenance settings"
    output_has '^  + related-repo fetch -> .* (warn-only)' || fail "fetch must appear in the setup summary: $(all_output)"
    output_has 'Related-repo fetch: 2 fetched' || fail "fetch summary must report both siblings: $(all_output)"

    echo "==> a sibling fetch failure warns and does not fail preparation"
    run_setup "${STUBS_PATH}" "STUB_FETCH_FAIL_DIR=${sibling}"
    [ "$rc" -eq 0 ] || fail "fetch failure must not fail setup: $(all_output)"
    output_has '^  + related-repo fetch -> .* (warn-only)' || fail "failed fetch must remain a warn-only summary step: $(all_output)"
    output_has 'WARNING: fetch failed for sibling-a; continuing.' || fail "fetch failure must warn: $(all_output)"
    output_has 'Related-repo fetch: 1 fetched, 2 not-yet-cloned, 1 failed' || fail "fetch must continue to sibling-b: $(all_output)"

    echo "==> an unrelated same-name sibling is skipped without any ref changes"
    git -C "$sibling" remote set-url origin "${BARE_BASE}/test-owner/sibling-b.git"
    before="$(digest "$sibling")"
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "identity mismatch must not fail setup: $(all_output)"
    output_has 'WARNING: skipping sibling-a: no matching origin' || fail "identity mismatch must warn"
    [ "$before" = "$(digest "$sibling")" ] || fail "an unrelated sibling must remain untouched"
    output_has '1 identity mismatches' || fail "identity skips must be reported"
    git -C "$sibling" remote set-url origin "${BARE_BASE}/test-owner/sibling-a.git"

    echo "==> custom tracking destinations preserve the sole foreign ref before any fetch"
    (
        for target_remote in origin upstream; do
            configured_url="file://${BARE_BASE}/test-owner/sibling-a.git"
            make_fixture "custom-destination-${target_remote}" "${configured_url}@main"
            sibling="${FIX_PARENT}/sibling-a"
            git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
            if [ "$target_remote" = origin ]; then
                git -C "$sibling" remote set-url origin "$configured_url"
            else
                other_url="${TMP}/custom-other/test-owner/sibling-a.git"
                mkdir -p "${other_url%/*}"
                git clone -q --bare "${BARE_BASE}/test-owner/sibling-a.git" "$other_url"
                git -C "$sibling" remote set-url origin "$other_url"
                git -C "$sibling" remote add upstream "$configured_url"
            fi
            git -C "$sibling" remote add backup "${BARE_BASE}/fork-owner/sibling-a.git"
            git -C "$sibling" config remote.backup.fetch "+refs/heads/*:refs/remotes/${target_remote}/*"
            git -C "$sibling" config core.logAllRefUpdates false
            git -C "$sibling" symbolic-ref --delete refs/remotes/origin/HEAD
            foreign="refs/remotes/${target_remote}/main"
            recovery_commit="$(git -C "$sibling" -c user.name=Test -c user.email=test@example.com \
                commit-tree 'HEAD^{tree}' -p HEAD -m 'only retained by custom tracking destination')"
            git -C "$sibling" update-ref "$foreign" "$recovery_commit"
            [ "$(git -C "$sibling" for-each-ref --contains "$recovery_commit" --format='%(refname)')" = "$foreign" ] || fail 'custom fixture must have one recovery ref'
            printf 'preserve custom mapping local work\n' >"${sibling}/local-work.txt"
            before="$(digest "$sibling")"
            run_setup "${STUBS_PATH}"
            [ "$rc" -eq 0 ] || fail "custom mapping refusal remains warn-only: $(all_output)"
            output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail 'custom mapping must refuse before any fetch'
            output_has 'WARNING: skipping sibling-a: noncanonical fetch mapping for backup' || fail 'custom mapping refusal must explain the skipped remote'
            [ "$(git -C "$sibling" rev-parse "$foreign")" = "$recovery_commit" ] || fail 'custom mapping refresh lost the sole foreign ref'
            [ "$before" = "$(digest "$sibling")" ] || fail 'custom mapping refusal must preserve every sibling file and ref'
        done
    )

    echo "==> automatic refresh refuses missing, restricted, or multiple fetch mappings"
    (
        for mapping_kind in missing single-branch negative multiple extra-empty mirror; do
            make_fixture "mapping-${mapping_kind}" 'test-owner/sibling-a'
            sibling="${FIX_PARENT}/sibling-a"
            git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
            case "$mapping_kind" in
            missing) git -C "$sibling" config --unset-all remote.origin.fetch ;;
            single-branch) git -C "$sibling" config remote.origin.fetch '+refs/heads/main:refs/remotes/origin/main' ;;
            negative) git -C "$sibling" config --add remote.origin.fetch '^refs/heads/private/*' ;;
            multiple) git -C "$sibling" config --add remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*' ;;
            extra-empty) git -C "$sibling" config --add remote.origin.fetch '' ;;
            mirror) git -C "$sibling" config remote.origin.fetch '+refs/*:refs/*' ;;
            esac
            printf 'keep mapping fixture\n' >"${sibling}/local-work.txt"
            before="$(digest "$sibling")"
            run_setup "${STUBS_PATH}"
            [ "$rc" -eq 0 ] || fail "${mapping_kind} mapping remains warn-only: $(all_output)"
            output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail "${mapping_kind} mapping must not fetch"
            output_has 'noncanonical fetch mapping for origin' || fail "${mapping_kind} mapping refusal must warn"
            [ "$before" = "$(digest "$sibling")" ] || fail "${mapping_kind} mapping refusal changed sibling state"
        done
        make_fixture missing-origin 'test-owner/sibling-a'
        sibling="${FIX_PARENT}/sibling-a"
        git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
        git -C "$sibling" remote rename origin upstream
        before="$(digest "$sibling")"
        run_setup "${STUBS_PATH}"
        output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail 'missing origin must not select another remote'
        output_has 'no matching origin' || fail 'missing origin must warn'
        [ "$before" = "$(digest "$sibling")" ] || fail 'missing origin refusal changed sibling state'
    )

    echo "==> a mirror fetch refspec cannot update or prune local branches or tags"
    git -C "$sibling" branch protected-local HEAD
    git -C "$sibling" branch upstream-only HEAD
    git -C "$sibling" tag protected-tag HEAD
    git -C "$sibling" config remote.origin.fetch '+refs/*:refs/*'
    git -C "$sibling" config remote.origin.pruneTags true
    protected="$(git -C "$sibling" rev-parse protected-local)"
    git -C "${TMP}/seed-sibling-a" push -q origin HEAD:protected-local
    git -C "${TMP}/seed-sibling-a" tag upstream-only-tag HEAD
    git -C "${TMP}/seed-sibling-a" push -q origin refs/tags/upstream-only-tag
    git -C "$sibling" update-ref refs/remotes/origin/deleted "$old_head"
    before="$(digest "$sibling")"
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "mirror-configured fetch must succeed: $(all_output)"
    [ "$(git -C "$sibling" rev-parse protected-local)" = "$protected" ] || fail "fetch must not update a local branch"
    [ "$(git -C "$sibling" rev-parse upstream-only)" = "$protected" ] || fail "fetch must not prune a local branch"
    [ "$(git -C "$sibling" rev-parse protected-tag)" = "$protected" ] || fail "fetch must not prune a local tag"
    ! git -C "$sibling" show-ref --verify --quiet refs/tags/upstream-only-tag || fail "fetch must not import an upstream tag"
    ! git -C "$sibling" show-ref --verify --quiet refs/remotes/origin/protected-local || fail "skipped mirror must not import tracking refs"
    [ "$(git -C "$sibling" rev-parse refs/remotes/origin/deleted)" = "$old_head" ] || fail "skipped mirror must not prune tracking refs"
    output_has "noncanonical fetch mapping for origin" || fail "mirror refusal must warn"
    [ "$before" = "$(digest "$sibling")" ] || fail "mirror refusal changed the sibling"
    [ "$(git -C "$sibling" rev-parse HEAD)" = "$old_head" ] || fail "mirror fetch must preserve HEAD"
    [ "$(cat "${sibling}/local-work.txt")" = 'local work' ] || fail "mirror fetch must preserve local work"

    echo "==> matching origin is preferred over an earlier-sorting matching remote"
    make_fixture prefer-origin 'test-owner/sibling-a'
    sibling="${FIX_PARENT}/sibling-a"
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
    git -C "$sibling" remote add aaa "${BARE_BASE}/test-owner/sibling-a.git"
    git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
        commit -q --allow-empty -m 'upstream for origin preference'
    git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main
    expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "origin preference run must succeed"
    [ "$(git -C "$sibling" rev-parse origin/main)" = "$expected_head" ] || fail "matching origin must be refreshed before aaa"
    ! git -C "$sibling" show-ref --verify --quiet refs/remotes/aaa/main || fail "only preferred origin must be fetched"

    echo "==> repository shorthand cannot select an unrelated local remote of the same name"
    for shorthand in test-owner/sibling-a test-owner/sibling-a@feature/nested; do
        make_fixture "shorthand-${shorthand##*@}" "$shorthand"
        sibling="${FIX_PARENT}/sibling-a"
        git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
        git -C "$sibling" remote add test-owner/sibling-a "${BARE_BASE}/test-owner/sibling-b.git"
        old_head="$(git -C "$sibling" rev-parse HEAD)"
        git -C "$sibling" update-ref refs/remotes/test-owner/sibling-a/keep "$old_head"
        printf 'keep shorthand local work\n' >"${sibling}/local-work.txt"
        git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
            commit -q --allow-empty -m 'upstream for shorthand collision'
        git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main
        expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
        run_setup "${STUBS_PATH}"
        [ "$rc" -eq 0 ] || fail "shorthand collision run must succeed: $(all_output)"
        [ "$(git -C "$sibling" rev-parse origin/main)" = "$expected_head" ] || fail 'shorthand must refresh the configured repository identity'
        [ "$(git -C "$sibling" rev-parse refs/remotes/test-owner/sibling-a/keep)" = "$old_head" ] || fail 'shorthand must not prune unrelated remote refs'
        ! git -C "$sibling" show-ref --verify --quiet refs/remotes/test-owner/sibling-a/main || fail 'shorthand must not fetch its namesake remote'
        [ "$(git -C "$sibling" rev-parse HEAD)" = "$old_head" ] || fail 'shorthand fetch moved HEAD'
        [ "$(cat "${sibling}/local-work.txt")" = 'keep shorthand local work' ] || fail 'shorthand fetch changed local work'
    done

    echo "==> an explicit rewritten URL cannot fall back to a different origin"
    configured_url='https://rewrite.example.test/test-owner/sibling-a.git'
    make_fixture renamed-mirror "$configured_url"
    sibling="${FIX_PARENT}/sibling-a"
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
    git -C "$sibling" config "url.file://${BARE_BASE}/mirror/renamed.git.insteadOf" "$configured_url"
    old_head="$(git -C "$sibling" rev-parse HEAD)"
    git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
        commit -q --allow-empty -m 'upstream for configured identity fallback'
    git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main
    expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    before="$(digest "$sibling")"
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "renamed-mirror fallback run must succeed: $(all_output)"
    output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail 'rewritten mismatch must skip origin'
    output_has 'no matching origin' || fail 'rewritten mismatch must warn'
    [ "$before" = "$(digest "$sibling")" ] || fail 'rewritten mismatch changed sibling state'
    [ "$(git -C "$sibling" rev-parse origin/main)" = "$old_head" ] || fail 'mismatching origin must remain unchanged'
    [ "$(git -C "$sibling" rev-parse HEAD)" = "$old_head" ] || fail 'fallback fetch moved HEAD'
    git -C "$sibling" remote add aaa "${BARE_BASE}/test-owner/sibling-a.git"

    echo "==> origin remains preferred when both remotes exactly match the URL"
    exact_url="file://${BARE_BASE}/test-owner/sibling-a.git"
    git -C "$sibling" remote set-url origin "$exact_url"
    git -C "$sibling" remote set-url aaa "$exact_url"
    printf '%s\n' "$exact_url" >"${FIX}/.devcontainer/related-repos.txt"
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "exact origin preference run must succeed: $(all_output)"
    ! git -C "$sibling" show-ref --verify --quiet refs/remotes/aaa/main || fail "an equally exact aaa must not displace origin"

    echo "==> ambiguous normalized matches preserve every sibling ref and file"
    for ambiguous_kind in equivalent-local-url different-explicit-url; do
        case "$ambiguous_kind" in
        equivalent-local-url) ambiguous_spec="${exact_url}@feature/nested" ;;
        different-explicit-url) ambiguous_spec='https://example.test/test-owner/sibling-a.git@main' ;;
        esac
        make_fixture "ambiguous-${ambiguous_kind}" "$ambiguous_spec"
        sibling="${FIX_PARENT}/sibling-a"
        other_url="${TMP}/ambiguous-${ambiguous_kind}/test-owner/sibling-a.git"
        mkdir -p "${other_url%/*}"
        git clone -q --bare "${BARE_BASE}/test-owner/sibling-a.git" "$other_url"
        git clone -q "$other_url" "$sibling"
        # The intended path is equivalent to the manifest's file:// URL,
        # but neither remote is a literal exact match. Both normalize alike.
        git -C "$sibling" remote add wanted "${BARE_BASE}/test-owner/sibling-a.git"
        recovery_commit="$(git -C "$sibling" -c user.name=Test -c user.email=test@example.com \
            commit-tree 'HEAD^{tree}' -p HEAD -m 'only retained by a remote-tracking ref')"
        git -C "$sibling" update-ref refs/remotes/origin/keep "$recovery_commit"
        printf 'preserve local work\n' >"${sibling}/local-work.txt"
        before="$(digest "$sibling")"
        run_setup "${STUBS_PATH}"
        [ "$rc" -eq 0 ] || fail "ambiguous matches remain warn-only: $(all_output)"
        output_has 'WARNING: skipping sibling-a: no matching origin' || fail 'ambiguous matches must be refused before fetching'
        output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail 'ambiguous matches must not report a successful fetch'
        [ "$(git -C "$sibling" rev-parse refs/remotes/origin/keep)" = "$recovery_commit" ] || fail 'ambiguous matches pruned the only recovery ref'
        [ "$before" = "$(digest "$sibling")" ] || fail 'ambiguous matches must preserve all sibling files and refs'
    done

    echo "==> an explicit non-origin URL is skipped instead of selecting another remote"
    for spelling in exact rewritten-url rewritten-scp; do
        case "$spelling" in
        exact) configured_url="$exact_url" ;;
        rewritten-url) configured_url='https://rewrite.example.test/test-owner/sibling-a.git' ;;
        rewritten-scp) configured_url='git@rewrite.example.test:sibling-a.git' ;;
        esac
        make_fixture "exact-${spelling}" "${configured_url}@feature/nested"
        sibling="${FIX_PARENT}/sibling-a"
        other_url="${TMP}/other-upstream/${spelling}/test-owner/sibling-a.git"
        mkdir -p "${other_url%/*}"
        git clone -q --bare "${BARE_BASE}/test-owner/sibling-a.git" "$other_url"
        git clone -q "$other_url" "$sibling"
        if [ "$spelling" != exact ]; then
            git -C "$sibling" config "url.${exact_url}.insteadOf" "$configured_url"
        fi
        git -C "$sibling" remote add -f zzz-configured "$configured_url" >/dev/null 2>&1
        old_head="$(git -C "$sibling" rev-parse HEAD)"
        git -C "$sibling" update-ref refs/remotes/origin/feature/nested "$old_head"
        printf 'keep local work\n' >"${sibling}/local-work.txt"
        git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
            commit -q --allow-empty -m "upstream for ${spelling} remote preference"
        git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main HEAD:feature/nested
        expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
        before="$(digest "$sibling")"
        run_setup "${STUBS_PATH}"
        [ "$rc" -eq 0 ] || fail "${spelling} remote preference run must succeed: $(all_output)"
        output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail "non-origin remote must be skipped: $(all_output)"
        output_has 'no matching origin' || fail 'non-origin refusal must warn'
        [ "$before" = "$(digest "$sibling")" ] || fail 'non-origin refusal changed sibling state'
        [ "$(git -C "$sibling" rev-parse zzz-configured/main)" = "$old_head" ] || fail "${spelling} non-origin remote must remain unchanged"
        [ "$(git -C "$sibling" rev-parse origin/main)" = "$old_head" ] || fail "normalized origin must not be refreshed"
        [ "$(git -C "$sibling" rev-parse origin/feature/nested)" = "$old_head" ] || fail "normalized origin tracking refs must not be pruned"
        [ "$(git -C "$sibling" rev-parse HEAD)" = "$old_head" ] || fail "exact remote fetch must preserve HEAD"
        [ "$(cat "${sibling}/local-work.txt")" = 'keep local work' ] || fail "exact remote fetch must preserve local work"
        git -C "${TMP}/seed-sibling-a" push -q origin --delete feature/nested
    done

    echo "==> a manifest path named origin must not prune a sibling remote"
    make_fixture literal-path origin
    sibling="${FIX_PARENT}/origin"
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
    git -C "$sibling" config core.logAllRefUpdates false
    recovery_commit="$(git -C "$sibling" -c user.name=Test -c user.email=test@example.com commit-tree 'HEAD^{tree}' -m 'sole recovery ref')"
    git -C "$sibling" update-ref refs/remotes/origin/only "$recovery_commit"
    for spec in origin ./origin ../origin; do
        printf '%s\n' "$spec" >"${FIX}/.devcontainer/related-repos.txt"
        before="$(digest "$sibling")"
        run_setup "${STUBS_PATH}"
        output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail "relative entry $spec must skip: $(all_output)"
        [ "$before" = "$(digest "$sibling")" ] || fail "relative entry $spec changed recovery state"
    done

    echo "==> sibling refresh refuses inherited repository paths and relative origins"
    make_fixture location 'test-owner/sibling-a@feature/nested'
    sibling="$FIX_PARENT/sibling-a"
    external="$FIX_PARENT/external"
    for checkout in "$sibling" "$external"; do
        git clone -q "$BARE_BASE/test-owner/sibling-a.git" "$checkout"
        recovery_commit="$(git -C "$checkout" -c user.name=Test -c user.email=test@example.com commit-tree 'HEAD^{tree}' -m 'sole recovery ref')"
        git -C "$checkout" update-ref refs/remotes/origin/recovery "$recovery_commit"
    done
    refresh="$FIX/.devcontainer/scripts/fetch-related-repos.sh"
    before="$(digest "$FIX_PARENT")"
    for override in GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
        GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_SHALLOW_FILE GIT_GRAFT_FILE; do
        env "$override=$external/.git" bash "$refresh" "$FIX_PARENT" >"$OUT" 2>"$ERR"
        [ "$before" = "$(digest "$FIX_PARENT")" ] || fail "$override changed a checkout: $(all_output)"
        output_has "repository location ($override)" || fail "missing $override warning"
    done

    # A moved checkout can now resolve an unchanged relative path to a mirror.
    mkdir "$FIX_PARENT/cache"
    ln -s "$BARE_BASE/test-owner" "$FIX_PARENT/cache/test-owner"
    git -C "$sibling" remote set-url origin '../cache/test-owner/sibling-a.git'
    before="$(digest "$FIX_PARENT")"
    bash "$refresh" "$FIX_PARENT" >"$OUT" 2>"$ERR"
    [ "$before" = "$(digest "$FIX_PARENT")" ] || fail "relative origin changed a checkout: $(all_output)"
    output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail 'relative origin must skip'

    echo "==> opaque transports and configured helpers require manual refresh"
    for origin in 'ext::git-upload-pack ../cache/test-owner/sibling-a.git' \
        'custom::test-owner/sibling-a.git' 'custom://host/test-owner/sibling-a.git' \
        'file://other.test/test-owner/sibling-a.git' "$BARE_BASE/test-owner/sibling-a.git"; do
        git -C "$sibling" remote set-url origin "$origin"
        if [[ "$origin" == /* ]]; then
            git -C "$sibling" config remote.origin.vcs custom
        fi
        before="$(digest "$FIX_PARENT")"
        # Block any attempted transport, even if the host has a helper installed.
        PATH="$STUBS_PATH" STUB_LOG_DIR="$LOG_DIR" STUB_FETCH_FAIL_DIR="$sibling" \
            bash "$refresh" "$FIX_PARENT" >"$OUT" 2>"$ERR"
        output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail "helper must skip: $(all_output)"
        [ "$before" = "$(digest "$FIX_PARENT")" ] || fail "helper changed sibling state"
    done

    echo "==> unsafe paths, legacy remotes and redirected origins preserve recovery refs"
    for hazard in colon remotes branches redirect namesake alternate; do
        make_fixture "unsafe-$hazard" 'test-owner/sibling-a@feature/nested'
        sibling="${FIX_PARENT}/sibling-a"
        git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
        case "$hazard" in
        colon)
            ln -s "${BARE_BASE}/test-owner" "$sibling/cache:team"
            git -C "$sibling" remote set-url origin './cache:team/sibling-a.git'
            printf '%s\n' './cache:team/sibling-a.git@feature/nested' >"$FIX/.devcontainer/related-repos.txt"
            ;;
        remotes | branches)
            mkdir -p "$sibling/.git/$hazard"
            printf 'URL: %s\nPull: +refs/heads/*:refs/remotes/origin/*\n' "${BARE_BASE}/fork-owner/sibling-a.git" >"$sibling/.git/$hazard/backup"
            ;;
        alternate)
            git -C "$sibling" remote add backup "${BARE_BASE}/fork-owner/sibling-a.git"
            cp "$sibling/.git/config" "$FIX_PARENT/alternate.config"
            git -C "$sibling" config remote.backup.fetch '+refs/heads/*:refs/remotes/origin/*'
            ;;
        namesake)
            git -C "$sibling" remote set-url origin 'https://example.test/test-owner/sibling-a.git'
            git -C "$sibling" config "url.file://${BARE_BASE}/test-owner/sibling-a.git.insteadOf" 'https://example.test/test-owner/sibling-a.git'
            ;;
        redirect)
            git -C "$sibling" remote set-url origin 'https://example.test/test-owner/sibling-a.git'
            git -C "$sibling" config "url.file://${BARE_BASE}/fork-owner/sibling-a.git.insteadOf" 'https://example.test/test-owner/sibling-a.git'
            ;;
        esac
        recovery_commit="$(git -C "$sibling" -c user.name=Test -c user.email=test@example.com commit-tree 'HEAD^{tree}' -m 'sole recovery ref')"
        git -C "$sibling" update-ref refs/remotes/origin/only "$recovery_commit"
        before="$(digest "$sibling")"
        if [ "$hazard" = alternate ]; then
            run_setup "$STUBS_PATH" "GIT_CONFIG=$FIX_PARENT/alternate.config"
            output_has 'noncanonical fetch mapping for backup' || fail "alternate config masked real mapping: $(all_output)"
        else
            run_setup "$STUBS_PATH"
        fi
        output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail "$hazard must skip automatic fetch: $(all_output)"
        [ "$before" = "$(digest "$sibling")" ] || fail "$hazard changed sibling state"
    done

    echo "==> an origin with multiple URLs requires manual refresh"
    make_fixture multiple-urls test-owner/sibling-a
    sibling="${FIX_PARENT}/sibling-a"
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
    git -C "$sibling" config --add remote.origin.url "${BARE_BASE}/test-owner/sibling-b.git"
    before="$(digest "$sibling")"
    run_setup "${STUBS_PATH}"
    output_has 'no matching origin' || fail 'multiple URLs must be refused'
    [ "$before" = "$(digest "$sibling")" ] || fail 'multiple URLs changed sibling state'

    echo "==> explicit transport spellings require a matching origin URL"
    make_fixture identities 'git@example.test:test-owner/sibling-a.git@main'
    sibling="${FIX_PARENT}/sibling-a"
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
    # The git shim redirects only fetch transport; the identity URL stays real.
    git -C "$sibling" remote set-url origin 'https://example.test/test-owner/sibling-a'
    git -C "$sibling" remote add unrelated "${TMP}/absent-other-remote"
    before="$(digest "$sibling")"
    run_setup "${STUBS_PATH}" "STUB_NETWORK_FETCH_BASE=${BARE_BASE}"
    [ "$rc" -eq 0 ] || fail "normalized identity fetch must succeed: $(all_output)"
    output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail 'different explicit transports must skip'
    [ "$before" = "$(digest "$sibling")" ] || fail 'transport mismatch changed sibling state'
    git -C "$sibling" remote set-url origin 'git@example.test:test-owner/sibling-a.git'
    run_setup "${STUBS_PATH}" "STUB_NETWORK_FETCH_BASE=${BARE_BASE}"
    output_has 'Related-repo fetch: 1 fetched' || fail 'matching SCP origin must refresh'
    git -C "$sibling" remote set-url origin 'ssh://git@example.test/test-owner/sibling-a.git'
    printf '%s\n' 'ssh://git@example.test/test-owner/sibling-a.git' >"${FIX}/.devcontainer/related-repos.txt"
    run_setup "${STUBS_PATH}" "STUB_NETWORK_FETCH_BASE=${BARE_BASE}"
    output_has 'Related-repo fetch: 1 fetched' || fail "ssh:// identity must match HTTPS"

    echo "==> fetch locates the same sibling for slash and dotted branch selectors"
    branch_head="$(git -C "$sibling" rev-parse HEAD)"
    printf 'local changes\n' >"$sibling/branch-local.txt"
    for branch_spec in 'test-owner/sibling-a@feature/nested' 'http://example.test/test-owner/sibling-a.git@feature/nested' 'git://example.test/test-owner/sibling-a.git@release-1.2' 'https://example.test/test-owner/sibling-a.git@release-1.2' 'git@example.test:test-owner/sibling-a.git@feature/nested' 'ssh://git@example.test/test-owner/sibling-a.git@release-1.2'; do
        printf '%s\n' "$branch_spec" >"${FIX}/.devcontainer/related-repos.txt"
        case "$branch_spec" in
        test-owner/*) ;;
        *) git -C "$sibling" remote set-url origin "${branch_spec%@*}" ;;
        esac
        run_setup "${STUBS_PATH}" "STUB_NETWORK_FETCH_BASE=${BARE_BASE}"
        [ "$rc" -eq 0 ] || fail "branch-selector fetch failed: $(all_output)"
        output_has 'Related-repo fetch: 1 fetched' || fail "branch selector did not locate sibling-a: $branch_spec"
        [ "$(git -C "$sibling" rev-parse HEAD)" = "$branch_head" ] || fail 'fetch moved the branch checkout'
        [ "$(cat "$sibling/branch-local.txt")" = 'local changes' ] || fail 'fetch changed local work'
    done

    echo "==> owner/repository identity paths match case-insensitively"
    git -C "$sibling" remote set-url origin 'https://example.test/TEST-owner/sibling-a'
    printf '%s\n' 'test-OWNER/sibling-a' >"${FIX}/.devcontainer/related-repos.txt"
    run_setup "${STUBS_PATH}" "STUB_NETWORK_FETCH_BASE=${BARE_BASE}"
    output_has 'Related-repo fetch: 1 fetched' || fail "owner path casing must not reject the sibling"
    # Keep the directory basename fixed while changing repository casing in origin.
    git -C "$sibling" remote set-url origin 'https://example.test/test-owner/SIBLING-a'
    printf '%s\n' 'test-owner/sibling-a' >"${FIX}/.devcontainer/related-repos.txt"
    run_setup "${STUBS_PATH}" "STUB_NETWORK_FETCH_BASE=${BARE_BASE}"
    output_has 'Related-repo fetch: 1 fetched' || fail "repository path casing must not reject the sibling"

    echo "==> an insteadOf alias alone cannot establish repository identity"
    printf '%s\n' 'test-owner/sibling-a' >"${FIX}/.devcontainer/related-repos.txt"
    git -C "$sibling" remote set-url origin 'sibling-alias:repo'
    git -C "$sibling" config "url.file://${BARE_BASE}/test-owner/sibling-a.git.insteadOf" 'sibling-alias:repo'
    before="$(digest "$sibling")"
    run_setup "$STUBS_PATH"
    output_has 'no matching origin' || fail "rewrite-only match must skip"
    [ "$before" = "$(digest "$sibling")" ] || fail "alias changed sibling state"
    git -C "$sibling" config "url.file://${BARE_BASE}/test-owner/sibling-b.git.insteadOf" 'sibling-alias:repo'
    git -C "$sibling" config --unset "url.file://${BARE_BASE}/test-owner/sibling-a.git.insteadOf"
    before="$(digest "$sibling")"
    run_setup "${STUBS_PATH}"
    output_has 'WARNING: skipping sibling-a: no matching origin' || fail "effective unrelated URL must be refused"
    [ "$before" = "$(digest "$sibling")" ] || fail "a mismatching effective URL must not mutate the sibling"

    echo "==> a bracketed IPv6 scp-style remote matches its owner/repository identity"
    make_fixture ipv6 'test-owner/sibling-a'
    sibling="${FIX_PARENT}/sibling-a"
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
    git -C "$sibling" remote set-url origin 'git@[2001:db8::1]:test-owner/sibling-a.git'
    git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
        commit -q --allow-empty -m 'upstream for IPv6 remote'
    git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main
    expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    run_setup "${STUBS_PATH}" "STUB_NETWORK_FETCH_BASE=${BARE_BASE}"
    [ "$rc" -eq 0 ] || fail "IPv6 remote run must succeed: $(all_output)"
    output_has 'Related-repo fetch: 1 fetched' || fail "a bracketed IPv6 scp remote must match: $(all_output)"
    [ "$(git -C "$sibling" rev-parse origin/main)" = "$expected_head" ] || fail "the IPv6 remote must be fetched"
    git -C "$sibling" remote set-url origin 'https://example.test/test-owner/sibling-a'
    git -C "$sibling" remote set-url origin 'git@[2001:db8::1]:test-owner/sibling-a.git'
    printf '%s\n' 'git@[2001:db8::1]:test-owner/sibling-a.git' >"${FIX}/.devcontainer/related-repos.txt"
    run_setup "${STUBS_PATH}" "STUB_NETWORK_FETCH_BASE=${BARE_BASE}"
    output_has 'Related-repo fetch: 1 fetched' || fail "a bracketed IPv6 scp entry must match: $(all_output)"

    echo "==> a userless bracketed IPv6 scp-style remote matches its owner/repository identity"
    make_fixture ipv6-userless 'test-owner/sibling-a'
    sibling="${FIX_PARENT}/sibling-a"
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
    git -C "$sibling" remote set-url origin '[2001:db8::1]:test-owner/sibling-a.git'
    git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
        commit -q --allow-empty -m 'upstream for userless IPv6 remote'
    git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main
    expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    run_setup "${STUBS_PATH}" "STUB_NETWORK_FETCH_BASE=${BARE_BASE}"
    [ "$rc" -eq 0 ] || fail "userless IPv6 remote run must succeed: $(all_output)"
    output_has 'Related-repo fetch: 1 fetched' || fail "a userless bracketed IPv6 scp remote must match: $(all_output)"
    [ "$(git -C "$sibling" rev-parse origin/main)" = "$expected_head" ] || fail "the userless IPv6 remote must be fetched"

    echo "==> a remote named with a leading dash is not parsed as an option"
    expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    make_fixture dash-remote 'test-owner/sibling-a'
    sibling="${FIX_PARENT}/sibling-a"
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
    git -C "$sibling" remote set-url origin "${BARE_BASE}/fork-owner/sibling-a.git"
    git -C "$sibling" remote add -- -x "${BARE_BASE}/test-owner/sibling-a.git"
    before="$(digest "$sibling")"
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "dash-named remote run must succeed: $(all_output)"
    output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail 'non-origin dash remote must be skipped'
    output_has 'no matching origin' || fail 'non-origin dash remote must warn'
    [ "$before" = "$(digest "$sibling")" ] || fail 'dash remote refusal changed sibling state'
    ! git -C "$sibling" show-ref --verify --quiet refs/remotes/-x/main || fail "non-origin dash remote must not be fetched"

    echo "==> overlapping remote namespaces refuse fetch before updating any ref"
    expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    git -C "${BARE_BASE}/test-owner/sibling-a.git" update-ref refs/heads/fork/main "$expected_head"
    for nesting in child parent; do
        make_fixture "nested-${nesting}" 'test-owner/sibling-a'
        sibling="${FIX_PARENT}/sibling-a"
        git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
        old_head="$(git -C "$sibling" rev-parse HEAD)"
        git -C "$sibling" remote set-url origin "${BARE_BASE}/fork-owner/sibling-a.git"
        if [ "$nesting" = child ]; then
            # origin matches; origin/fork owns refs/remotes/origin/fork/*.
            matching=origin
            git -C "$sibling" config remote.origin.url "${BARE_BASE}/test-owner/sibling-a.git"
            git -C "$sibling" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
            git -C "$sibling" config remote.origin/fork.url "${BARE_BASE}/fork-owner/sibling-a.git"
            git -C "$sibling" config remote.origin/fork.fetch '+refs/heads/*:refs/remotes/origin/fork/*'
            foreign=refs/remotes/origin/fork/main
        else
            # origin/fork matches; origin's branch fork/main uses the same destination.
            matching=origin
            git -C "$sibling" config remote.origin.url "${BARE_BASE}/fork-owner/sibling-a.git"
            git -C "$sibling" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
            git -C "$sibling" config remote.origin/fork.url "${BARE_BASE}/test-owner/sibling-a.git"
            git -C "$sibling" config remote.origin/fork.fetch '+refs/heads/*:refs/remotes/origin/fork/*'
            foreign=refs/remotes/origin/fork/main
        fi
        git -C "$sibling" config core.logAllRefUpdates false
        recovery_commit="$(git -C "$sibling" -c user.name=Test -c user.email=test@example.com \
            commit-tree 'HEAD^{tree}' -p HEAD -m 'only retained by the other remote')"
        git -C "$sibling" update-ref "$foreign" "$recovery_commit"
        [ "$(git -C "$sibling" for-each-ref --contains "$recovery_commit" --format='%(refname)')" = "$foreign" ] || fail 'fixture recovery commit must have only the foreign ref'
        printf 'preserve local work\n' >"${sibling}/local-work.txt"
        before="$(digest "$sibling")"
        run_setup "${STUBS_PATH}"
        [ "$rc" -eq 0 ] || fail "nested-remote (${nesting}) run must succeed: $(all_output)"
        output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail "nested-remote (${nesting}) must refuse fetching: $(all_output)"
        output_has "WARNING: skipping sibling-a: remotes ${matching} and .* share remote-tracking refs" || fail "nested-remote (${nesting}) refusal must warn: $(all_output)"
        [ "$(git -C "$sibling" rev-parse "$foreign")" = "$recovery_commit" ] || fail "nested-remote (${nesting}) fetch must preserve the only recovery ref"
        [ "$before" = "$(digest "$sibling")" ] || fail "nested-remote (${nesting}) refusal must preserve every sibling file and ref"
    done
    git -C "${BARE_BASE}/test-owner/sibling-a.git" update-ref -d refs/heads/fork/main

    echo "==> checkout SSH host/port does not govern shorthand sibling identity"
    make_fixture ssh-checkout 'test-owner/sibling-a'
    git -C "$FIX" remote add origin 'ssh://git@ssh.github.com:443/checkout-owner/checkout.git'
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "${FIX_PARENT}/sibling-a"
    PATH="${STUBS_PATH}" STUB_LOG_DIR="${LOG_DIR}" \
        bash "${FIX}/.devcontainer/scripts/fetch-related-repos.sh" "$FIX_PARENT" >"$OUT" 2>"$ERR"
    output_has 'Related-repo fetch: 1 fetched' || fail "checkout host/port must not affect owner/repo identity"

    echo "==> a fork with a non-origin mirror mapping is skipped"
    make_fixture fork 'test-owner/sibling-a'
    sibling="${FIX_PARENT}/sibling-a"
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
    fork_head="$(git -C "$sibling" rev-parse origin/main)"
    git -C "$sibling" remote set-url origin "${BARE_BASE}/fork-owner/sibling-a.git"
    git -C "$sibling" remote add upstream "${BARE_BASE}/test-owner/sibling-a.git"
    git -C "$sibling" config remote.upstream.fetch '+refs/*:refs/*'
    git -C "$sibling" branch protected-local HEAD
    git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
        commit -q --allow-empty -m 'new upstream for fork'
    git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main
    upstream_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    before="$(digest "$sibling")"
    run_setup "${STUBS_PATH}"
    output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail 'non-origin mirror must skip'
    output_has 'noncanonical fetch mapping for upstream' || fail 'non-origin mirror must warn'
    [ "$before" = "$(digest "$sibling")" ] || fail 'non-origin mirror refusal changed sibling state'
    ! git -C "$sibling" show-ref --verify --quiet refs/remotes/upstream/main || fail "non-origin mirror must not import refs"
    [ "$(git -C "$sibling" rev-parse origin/main)" = "$fork_head" ] || fail "unmatched origin refs must stay unchanged"
    [ "$(git -C "$sibling" rev-parse protected-local)" = "$fork_head" ] || fail "upstream mirror refspec must not prune local branches"

    echo "==> an untraversable sibling warns and the next sibling is fetched"
    make_fixture inaccessible $'test-owner/sibling-a\ntest-owner/sibling-b'
    mkdir "${FIX_PARENT}/sibling-a"
    git clone -q "${BARE_BASE}/test-owner/sibling-b.git" "${FIX_PARENT}/sibling-b"
    chmod 000 "${FIX_PARENT}/sibling-a"
    if (cd "${FIX_PARENT}/sibling-a") 2>/dev/null; then
        echo "skip: sibling remains traversable despite chmod 000 (root)"
    else
        run_setup "${STUBS_PATH}"
        [ "$rc" -eq 0 ] || fail "one inaccessible sibling must not abort setup"
        output_has 'WARNING: cannot enter sibling-a; continuing.' || fail "inaccessible sibling must warn"
        output_has '1 fetched, 0 not-yet-cloned, 1 failed' || fail "next sibling must still be fetched"
    fi
    chmod 755 "${FIX_PARENT}/sibling-a"

    echo "==> an existing unreadable Git entry warns and the loop continues"
    printf 'gitdir: %s/missing-git-dir\n' "$TMP" >"${FIX_PARENT}/sibling-a/.git"
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "an unreadable Git entry must warn without failing setup"
    output_has 'WARNING: cannot open repository sibling-a; continuing.' || fail "unopenable .git must warn"
    output_has '1 fetched, 0 not-yet-cloned, 1 failed' || fail "unopenable .git must not count as not-yet-cloned or stop later fetches"

    echo "==> a plain directory inside an enclosing repository is not a sibling clone"
    make_fixture enclosing 'test-owner/sibling-a'
    git init -q "${FIX_PARENT}"
    git -C "${FIX_PARENT}" remote add origin "${BARE_BASE}/test-owner/sibling-a.git"
    mkdir "${FIX_PARENT}/sibling-a"
    before="$(digest "${FIX_PARENT}/.git")"
    run_setup "${STUBS_PATH}"
    output_has '0 fetched, 1 not-yet-cloned' || fail "plain nested directory must be not-yet-cloned"
    [ "$before" = "$(digest "${FIX_PARENT}/.git")" ] || fail "fetch must not mutate the enclosing repository"

    echo "==> a bare sibling requires an ordinary origin fetch mapping"
    make_fixture bare 'test-owner/sibling-a'
    git clone -q --bare "${BARE_BASE}/test-owner/sibling-a.git" "${FIX_PARENT}/sibling-a"
    before="$(digest "${FIX_PARENT}/sibling-a")"
    run_setup "${STUBS_PATH}"
    output_has '0 fetched, 0 not-yet-cloned, 0 failed, 1 identity mismatches' || fail 'bare clone without fetch mapping must skip'
    output_has 'noncanonical fetch mapping for origin' || fail 'bare clone skip must explain missing mapping'
    [ "$before" = "$(digest "${FIX_PARENT}/sibling-a")" ] || fail 'bare clone skip must preserve state'
    git -C "${FIX_PARENT}/sibling-a" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
    run_setup "${STUBS_PATH}"
    output_has 'Related-repo fetch: 1 fetched' || fail "bare sibling with ordinary origin mapping must be recognized"

    echo "==> a damaged bare sibling is reported as a failure, not as not-yet-cloned"
    for damage in HEAD config; do
        make_fixture "bare-bad-${damage}" 'test-owner/sibling-a'
        git clone -q --bare "${BARE_BASE}/test-owner/sibling-a.git" "${FIX_PARENT}/sibling-a"
        if [ "$damage" = HEAD ]; then
            printf 'not a ref\n' >"${FIX_PARENT}/sibling-a/HEAD"
        else
            printf '[core\n' >>"${FIX_PARENT}/sibling-a/config"
        fi
        run_setup "${STUBS_PATH}"
        [ "$rc" -eq 0 ] || fail "a damaged bare sibling (${damage}) must not fail setup: $(all_output)"
        output_has 'WARNING: cannot open repository sibling-a; continuing.' || fail "a damaged bare sibling (${damage}) must warn: $(all_output)"
        output_has '0 fetched, 0 not-yet-cloned, 1 failed' || fail "a damaged bare sibling (${damage}) must count as failed: $(all_output)"
    done

    echo "==> objects and refs directories alone do not identify a damaged bare sibling"
    make_fixture bare-lookalike 'test-owner/sibling-a'
    sibling="${FIX_PARENT}/sibling-a"
    mkdir -p "${sibling}/objects" "${sibling}/refs"
    before="$(digest "$sibling")"
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "a bare lookalike must not fail setup: $(all_output)"
    output_has '0 fetched, 1 not-yet-cloned, 0 failed' || fail "objects and refs alone must count as not-yet-cloned: $(all_output)"
    ! output_has 'WARNING: cannot open repository sibling-a' || fail "a bare lookalike must not warn about a damaged repository: $(all_output)"
    [ "$before" = "$(digest "$sibling")" ] || fail "a bare lookalike must remain untouched"

    echo "==> linked-worktree and separate-git-dir siblings are fetched"
    for layout in worktree separate; do
        make_fixture "layout-${layout}" 'test-owner/sibling-a'
        sibling="${FIX_PARENT}/sibling-a"
        if [ "$layout" = worktree ]; then
            git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "${TMP}/worktree-source"
            git -C "${TMP}/worktree-source" worktree add -q --detach "$sibling" HEAD
        else
            git clone -q --separate-git-dir="${TMP}/separate-git-dir" "${BARE_BASE}/test-owner/sibling-a.git" "$sibling"
        fi
        [ -f "${sibling}/.git" ] || fail "fixture must have a .git file"
        old_head="$(git -C "$sibling" rev-parse HEAD)"
        git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
            commit -q --allow-empty -m "upstream for ${layout}"
        git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main
        new_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
        # Fetch is also independent of the bootstrap script being available.
        rm "${FIX}/.devcontainer/scripts/bootstrap-related-repos.sh"
        run_setup "${STUBS_PATH}"
        [ "$rc" -eq 0 ] || fail "${layout} fetch must succeed: $(all_output)"
        [ "$(git -C "$sibling" rev-parse origin/main)" = "$new_head" ] || fail "${layout} remote refs must update"
        [ "$(git -C "$sibling" rev-parse HEAD)" = "$old_head" ] || fail "${layout} HEAD must not move"
    done
fi

if [ "$HAVE_BOOTSTRAP" = 1 ]; then
    echo "==> a crashed fetch helper fails setup but later dependency steps still run"
    make_fixture fetch-crash ''
    printf '#!/usr/bin/env bash\nexit 7\n' >"${FIX}/.devcontainer/scripts/fetch-related-repos.sh"
    touch "${FIX}/pnpm-lock.yaml" "${FIX}/uv.lock"
    rm -f "${LOG_DIR}/pnpm.log" "${LOG_DIR}/uv.log"
    run_setup "${STUBS_PATH}"
    [ "$rc" -ne 0 ] || fail "a crashed fetch helper must fail setup"
    output_has 'Failed:' && output_has 'related-repo fetch ->' || fail "fetch helper crash must be named as failure"
    [ -s "${LOG_DIR}/pnpm.log" ] && [ -s "${LOG_DIR}/uv.log" ] || fail "dependency installs must continue after helper crash"
    ! output_has 'setup:remote completed' || fail "a helper crash must not report completion"
fi

if [ "$HAVE_BOOTSTRAP" = 1 ]; then
    echo "==> sibling cloning and fetching finish before dependency installs"
    make_fixture ordering "test-owner/sibling-a"
    touch "${FIX}/pnpm-lock.yaml" "${FIX}/uv.lock"
    expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    run_setup "${STUBS_PATH}" "EXPECTED_SIBLING=${FIX_PARENT}/sibling-a" "EXPECTED_SIBLING_HEAD=${expected_head}"
    [ "$rc" -eq 0 ] || fail "sibling clone must precede both installers: $(all_output)"
    git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
        commit -q --allow-empty -m 'upstream for dependency ordering'
    git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main
    expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    run_setup "${STUBS_PATH}" "EXPECTED_SIBLING=${FIX_PARENT}/sibling-a" "EXPECTED_SIBLING_HEAD=${expected_head}"
    [ "$rc" -eq 0 ] || fail "sibling fetch must precede both installers: $(all_output)"
fi

# --- This checkout's shallow history, remote sessions only ---
echo "==> remote shallow history gets one bounded fetch after reconciliation"
HISTORY_BIN="${TMP}/history-bin"
mkdir -p "$HISTORY_BIN"
cat >"${HISTORY_BIN}/timeout" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG_DIR}/history-timeout.log"
[ "$1" = '--kill-after=2s' ] && [ "$2" = 20s ] || exit 99
shift 2
[ "$*" = 'git fetch --unshallow origin' ] || exit 99
[ -f "${STUB_LOG_DIR}/reconcile.done" ] || exit 98
if [ "${STUB_CHECKOUT_HISTORY:-}" = timeout ] || [ "${STUB_CHECKOUT_HISTORY:-}" = timeout-killed ]; then
    echo "${*:2}" >>"${STUB_LOG_DIR}/unshallow.log"
    [ "$STUB_CHECKOUT_HISTORY" != timeout-killed ] || exit 137
    exit 124
fi
exec "$@"
EOF
chmod +x "${HISTORY_BIN}/timeout"
for scenario in success fail timeout timeout-killed incomplete full local-unset local-false missing-timeout probe-fail; do
    make_fixture "history-${scenario}" -
    # Isolate history while proving reconciliation keeps its first position.
    cat >"${FIX}/scripts/reconcile-toolchain.sh" <<'EOF'
#!/usr/bin/env bash
touch "${STUB_LOG_DIR}/reconcile.done"
EOF
    rm -f "${LOG_DIR}/history.log" "${LOG_DIR}/unshallow.log" \
        "${LOG_DIR}/unshallow.done" "${LOG_DIR}/history-timeout.log" \
        "${LOG_DIR}/reconcile.done" "${LOG_DIR}/lefthook.log"
    history_path="${HISTORY_BIN}:${STUBS_PATH}"
    remote=true
    history_mode="$scenario"
    case "$scenario" in
    local-unset) remote= ;;
    local-false) remote=false ;;
    missing-timeout) history_path="${STUBS_PATH}" ;;
    esac
    run_setup "$history_path" "CLAUDE_CODE_REMOTE=${remote}" "STUB_CHECKOUT_HISTORY=${history_mode}"
    [ "$rc" -eq 0 ] || fail "${scenario}: history preparation must exit 0: $(all_output)"
    [ -s "${LOG_DIR}/lefthook.log" ] || fail "${scenario}: later preparation must still run"
    case "$scenario" in
    local-*)
        [ ! -e "${LOG_DIR}/history.log" ] && [ ! -e "${LOG_DIR}/unshallow.log" ] || fail "local preparation must not probe or fetch history"
        [ ! -e "${LOG_DIR}/reconcile.done" ] || fail "local preparation must not reconcile"
        ;;
    full | missing-timeout | probe-fail)
        [ ! -e "${LOG_DIR}/unshallow.log" ] && [ ! -e "${LOG_DIR}/history-timeout.log" ] || fail "${scenario}: no fetch may start"
        ;;
    *)
        [ "$(cat "${LOG_DIR}/unshallow.log")" = 'fetch --unshallow origin' ] || fail "${scenario}: exactly one origin unshallow fetch required"
        [ "$(cat "${LOG_DIR}/history-timeout.log")" = '--kill-after=2s 20s git fetch --unshallow origin' ] || fail "${scenario}: fetch must be bounded"
        ;;
    esac
    case "$scenario" in
    success)
        output_has 'checkout history: unshallowed from origin' || fail "success summary must name unshallow"
        ! output_has 'completed with warnings' || fail "successful unshallow must not degrade preparation"
        ;;
    probe-fail)
        [ "$(cat "${LOG_DIR}/history.log")" = probe ] || fail "probe-fail: history must be checked once"
        output_has 'completed with warnings: checkout history could not be checked' || fail "probe-fail: summary must warn that checkout history could not be checked"
        output_has 'check Git repository access in this checkout' || fail "probe-fail: warning must name the repository-access remedy"
        ;;
    fail | timeout | timeout-killed | incomplete | missing-timeout)
        output_has 'completed with warnings: checkout history is shallow' || fail "${scenario}: summary must warn about shallow history"
        output_has 'ancestry-dependent verify/integrate gates may go indeterminate' || fail "${scenario}: warning must name affected gates"
        ! output_has 'unshallowed from origin' || fail "${scenario}: cannot report successful unshallow"
        ! output_has 'run task setup:remote again' || fail "${scenario}: a bounded retry must not be promised as the remedy"
        ;;
    *) ! output_has 'checkout history' || fail "${scenario}: history no-op must not warn" ;;
    esac
    case "$scenario" in
    timeout | timeout-killed)
        output_has 'run git fetch --unshallow origin by hand in this checkout without a timeout' || fail "${scenario}: remedy must allow an unbounded manual fetch"
        ;;
    fail)
        output_has 'unshallow fetch failed (exit 1)' || fail "non-timeout failure must name its actual outcome"
        output_has 'check the origin URL, authentication and network access' || fail "non-timeout failure must give relevant checks"
        ! output_has 'timed out' && ! output_has 'without a timeout' || fail "non-timeout failure must not claim timeout"
        ;;
    incomplete)
        output_has 'check whether origin provides complete history' || fail "incomplete fetch must name the upstream history check"
        ;;
    missing-timeout)
        output_has 'install timeout or run git fetch --unshallow origin by hand in this checkout' || fail "missing timeout must name a usable remedy"
        ;;
    esac
done

# Exercise the real timeout and Git transport offline as well as the stubs.
HISTORY_TIMEOUT="$(command -v timeout 2>/dev/null || true)"
if [ -n "$HISTORY_TIMEOUT" ]; then
    cat >"${HISTORY_BIN}/timeout" <<EOF
#!/usr/bin/env bash
[ "\$1" = '--kill-after=2s' ] && [ "\$2" = 20s ] || exit 99
shift 2
# Expire the real deadline (SIGALRM is timeout's own deadline signal) only once the stub
# fetch has logged its start, so a busy host cannot run the clock out first (#2035).
"${HISTORY_TIMEOUT}" --kill-after=1s 20s "\$@" &
deadline=\$!
for ((poll = 0; poll < 600; poll++)); do
    [ ! -e "\${STUB_LOG_DIR}/unshallow.log" ] && kill -0 "\$deadline" 2>/dev/null || break
    sleep 0.1
done
kill -ALRM "\$deadline" 2>/dev/null || true
rc=0
wait "\$deadline" || rc=\$?
echo timeout-complete >>"\${STUB_LOG_DIR}/history-events.log"
exit "\$rc"
EOF
    echo "==> a real deadline interrupts a slow unshallow and preparation continues"
    make_fixture history-real-timeout -
    printf '#!/usr/bin/env bash\nexit 0\n' >"${FIX}/scripts/reconcile-toolchain.sh"
    rm -f "${LOG_DIR}/unshallow.log" "${LOG_DIR}/unshallow.done" "${LOG_DIR}/lefthook.log" "${LOG_DIR}/history-events.log"
    run_setup "${HISTORY_BIN}:${STUBS_PATH}" CLAUDE_CODE_REMOTE=true STUB_CHECKOUT_HISTORY=slow
    [ "$rc" -eq 0 ] || fail "real history timeout must exit 0: $(all_output)"
    [ "$(cat "${LOG_DIR}/unshallow.log")" = 'fetch --unshallow origin' ] || fail "real timeout must start exactly one fetch"
    [ ! -e "${LOG_DIR}/unshallow.done" ] || fail "real deadline must interrupt the slow fetch"
    [ "$(cat "${LOG_DIR}/history-events.log")" = "$(printf 'timeout-complete\nlefthook')" ] || fail "lefthook must run after the real deadline"
    output_has 'unshallow fetch timed out or was killed' || fail "real deadline must report a timed-out fetch"
    output_has 'completed with warnings: checkout history is shallow' || fail "real timeout must warn in summary"
    output_has 'run git fetch --unshallow origin by hand in this checkout without a timeout' || fail "real timeout must name the unbounded manual remedy"

    echo "==> a real shallow clone gains history without moving HEAD"
    make_fixture history-real-git -
    git -C "$FIX" fetch -q --depth=1 "file://${BARE_BASE}/test-owner/sibling-a.git" main
    git -C "$FIX" checkout -q --detach FETCH_HEAD
    git -C "$FIX" remote add origin "file://${BARE_BASE}/test-owner/sibling-a.git"
    before_head="$(git -C "$FIX" rev-parse HEAD)"
    [ "$(git -C "$FIX" rev-parse --is-shallow-repository)" = true ] || fail "real fixture must start shallow"
    printf '#!/usr/bin/env bash\nexit 0\n' >"${FIX}/scripts/reconcile-toolchain.sh"
    # A real local fetch should use the production budget, not the short test deadline.
    ln -sf "$HISTORY_TIMEOUT" "${HISTORY_BIN}/timeout"
    run_setup "${HISTORY_BIN}:${STUBS_PATH}" CLAUDE_CODE_REMOTE=true
    [ "$rc" -eq 0 ] || fail "real unshallow must succeed: $(all_output)"
    [ "$(git -C "$FIX" rev-parse --is-shallow-repository)" = false ] || fail "real checkout must become full"
    [ "$(git -C "$FIX" rev-parse HEAD)" = "$before_head" ] || fail "unshallow must not move HEAD"
    output_has 'checkout history: unshallowed from origin' || fail "real unshallow summary must report success"
else
    echo "skip: timeout is unavailable; real history deadline/transport checks cannot run"
fi

# --- Frozen dependency installs, only for lockfiles that exist ---
echo "==> dependencies install frozen from the lockfiles that exist"
make_fixture deps -
mkdir -p "${FIX}/terraform"
touch "${FIX}/terraform/.terraform.lock.hcl"
touch "${FIX}/pnpm-lock.yaml" "${FIX}/uv.lock"
rm -f "${LOG_DIR}"/*.log "${LOG_DIR}"/*.ci
run_setup "${STUBS_PATH}" CI=false # an inherited CI=false must not let pnpm prompt
[ "$rc" -eq 0 ] || fail "deps run must succeed (rc=$rc): $(all_output)"
grep -qx 'install --frozen-lockfile' "${LOG_DIR}/pnpm.log" || fail "pnpm must install --frozen-lockfile"
[ "$(cat "${LOG_DIR}/terraform.log")" = "from-helper" ] || fail "expected the Terraform validation helper"
grep -qx 'sync --frozen' "${LOG_DIR}/uv.log" || fail "uv must sync --frozen"
[ "$(cat "${LOG_DIR}/pnpm.ci")" = "true" ] || fail "pnpm must receive CI=true whatever was inherited, got: $(cat "${LOG_DIR}/pnpm.ci")"
[ "$(cat "${LOG_DIR}/uv.ci")" = "true" ] || fail "uv must receive CI=true whatever was inherited, got: $(cat "${LOG_DIR}/uv.ci")"
output_has 'no .devcontainer/related-repos.txt' || fail "a missing related-repos.txt must be reported as skipped"

echo 'exit 1' >>"${FIX}/scripts/terraform-validate.sh"
run_setup "${STUBS_PATH}"
[ "$rc" -ne 0 ] && output_has '  ! terraform validate' || fail "failed Terraform validation must appear in the summary"

rm "${FIX}/scripts/terraform-validate.sh" "${LOG_DIR}/terraform.log"
run_setup "${STUBS_PATH}"
[ "$rc" -eq 0 ] && [ ! -e "${LOG_DIR}/terraform.log" ] || fail "missing Terraform helper must skip validation"

echo "==> no lockfile means no dependency install"
make_fixture nodeps -
mkdir -p "${FIX}/terraform"
rm -f "${LOG_DIR}"/*.log
run_setup "${STUBS_PATH}"
[ "$rc" -eq 0 ] || fail "no-lockfile run must succeed (rc=$rc): $(all_output)"
[ ! -e "${LOG_DIR}/terraform.log" ] || fail "terraform must not run without a lockfile"
[ ! -e "${LOG_DIR}/pnpm.log" ] && [ ! -e "${LOG_DIR}/uv.log" ] || fail "pnpm/uv must not run without a lockfile"
[ -z "$(find "${FIX_PARENT}" -mindepth 1 -maxdepth 1 ! -name checkout -print -quit)" ] || fail "without related-repos.txt nothing may be created beside the checkout"

if [ "$HAVE_BOOTSTRAP" = 1 ]; then
    # --- A checkout entered through a symlink still gets its siblings beside the real one ---
    echo "==> a symlinked checkout clones siblings beside the real checkout"
    make_fixture symlinked "test-owner/sibling-a"
    mkdir -p "${TMP}/linkdir"
    ln -s "${FIX}" "${TMP}/linkdir/checkout-link"
    RUN_DIR="${TMP}/linkdir/checkout-link" run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "symlinked run must succeed (rc=$rc): $(all_output)"
    [ -d "${FIX_PARENT}/sibling-a/.git" ] || fail "siblings must land beside the real checkout ($(ls -A "${FIX_PARENT}"))"
    [ -z "$(find "${TMP}/linkdir" -mindepth 1 -maxdepth 1 ! -name checkout-link -print -quit)" ] || fail "nothing may be cloned beside the symlink"

    # --- A caller's own GIT_SSH_COMMAND is left alone ---
    echo "==> an existing GIT_SSH_COMMAND is preserved"
    make_fixture sshcmd "test-owner/sibling-a"
    rm -f "${LOG_DIR}/git-ssh.log"
    run_setup "${STUBS_PATH}" "GIT_SSH_COMMAND=ssh -i /custom/key"
    [ "$rc" -eq 0 ] || fail "custom GIT_SSH_COMMAND run must succeed (rc=$rc): $(all_output)"
    [ "$(sort -u "${LOG_DIR}/git-ssh.log")" = "ssh -i /custom/key" ] || fail "a caller's GIT_SSH_COMMAND must not be overwritten, got: $(sort -u "${LOG_DIR}/git-ssh.log")"

    # --- A non-writable parent is skipped, not reported as a clone ---
    echo "==> a non-writable parent is reported as skipped and nothing is cloned"
    make_fixture readonly $'test-owner/sibling-a\ntest-owner/sibling-b'
    git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "${FIX_PARENT}/sibling-a"
    readonly_head="$(git -C "${FIX_PARENT}/sibling-a" rev-parse HEAD)"
    git -C "${TMP}/seed-sibling-a" -c user.name=Test -c user.email=test@example.com \
        commit -q --allow-empty -m 'upstream for read-only parent'
    git -C "${TMP}/seed-sibling-a" push -q origin HEAD:main
    expected_head="$(git -C "${TMP}/seed-sibling-a" rev-parse HEAD)"
    chmod 555 "${FIX_PARENT}"
    if [ -w "${FIX_PARENT}" ]; then
        chmod 755 "${FIX_PARENT}"
        echo "skip: the parent is writable despite chmod 555 (running as root); non-writable-parent scenario skipped"
    else
        rm -f "${LOG_DIR}"/*.log
        run_setup "${STUBS_PATH}"
        chmod 755 "${FIX_PARENT}"
        [ "$rc" -eq 0 ] || fail "a non-writable parent is a skip, not a failure (rc=$rc): $(all_output)"
        output_has '^  - related repos: .*is not writable' || fail "the related repos must be listed under Skipped: $(all_output)"
        ! output_has '^  + related repos' || fail "a non-writable parent must not be reported as Ran: $(all_output)"
        [ ! -e "${LOG_DIR}/gh.log" ] || fail "the bootstrap must not run against a non-writable parent"
        [ ! -e "${FIX_PARENT}/sibling-b" ] || fail "nothing may be cloned into a non-writable parent"
        [ "$(git -C "${FIX_PARENT}/sibling-a" rev-parse origin/main)" = "$expected_head" ] || fail "a read-only parent must still allow fetching an existing sibling"
        [ "$(git -C "${FIX_PARENT}/sibling-a" rev-parse HEAD)" = "$readonly_head" ] || fail "read-only-parent fetch must not move HEAD"
    fi
fi

# --- A tool that is missing is skipped, not a failure ---
echo "==> a missing lefthook is reported and the run continues"
make_fixture nolefthook -
mkdir -p "${FIX}/terraform"
touch "${FIX}/terraform/.terraform.lock.hcl"
run_setup "${MIN_BIN}" # no lefthook on PATH
[ "$rc" -eq 0 ] || fail "a missing lefthook is a skip, not a failure (rc=$rc): $(all_output)"
output_has 'terraform is not on PATH' || fail "missing Terraform must be reported"
output_has 'lefthook is not on PATH' || fail "a missing lefthook must be reported as skipped: $(all_output)"
[ ! -e "${FIX}/.git/hooks/pre-push" ] || fail "no pre-push shim can exist without lefthook"

# --- Every config name lefthook itself searches for counts ---
echo "==> lefthook config detection covers every name lefthook searches"
for cfg in lefthook.yml lefthook.yaml lefthook.toml lefthook.json .lefthook.yml .lefthook.yaml .lefthook.toml .lefthook.json; do
    make_fixture "cfg-${cfg}" -
    rm -f "${FIX}/lefthook.yml" "${FIX}/lefthook.yaml"
    : >"${FIX}/${cfg}"
    rm -f "${LOG_DIR}/lefthook.log"
    run_setup "${STUBS_PATH}"
    [ "$rc" -eq 0 ] || fail "${cfg}: run must succeed (rc=$rc): $(all_output)"
    [ -s "${LOG_DIR}/lefthook.log" ] || fail "${cfg} must count as a lefthook config (lefthook install was not run)"
done
make_fixture cfg-none -
rm -f "${FIX}/lefthook.yml" "${LOG_DIR}/lefthook.log"
run_setup "${STUBS_PATH}"
[ ! -e "${LOG_DIR}/lefthook.log" ] || fail "without any lefthook config, lefthook install must not run"
output_has 'no lefthook config' || fail "a missing lefthook config must be reported as skipped"

# --- A step that could run and failed is a non-zero exit, and later steps still run ---
echo "==> a failing lefthook fails the task but the related repos are still cloned"
make_fixture failing "test-owner/sibling-a"
run_setup "${STUBS_PATH}" STUB_LEFTHOOK=fail
[ "$rc" -ne 0 ] || fail "a failed lefthook install must produce a non-zero exit"
output_has 'lefthook install failed' || fail "the failure must be named: $(all_output)"
if [ "$HAVE_BOOTSTRAP" = 1 ]; then
    [ -d "${FIX_PARENT}/sibling-a/.git" ] || fail "later steps must still run after a failed step"
fi

# --- Real lefthook, when the host has it: the shim is the genuine article ---
if [ -n "${REAL_LEFTHOOK}" ]; then
    echo "==> the real lefthook installs its pre-push shim"
    make_fixture reallefthook -
    mkdir -p "${TMP}/real-bin"
    ln -sf "${REAL_LEFTHOOK}" "${TMP}/real-bin/lefthook"
    # npm's lefthook is a Node entry point (#!/usr/bin/env node), unlike the
    # Homebrew or Go binary, so the minimal PATH must still reach node. Without
    # it this case fails wherever lefthook comes from npm, as in the
    # sync-harmon-devkit job.
    node_bin="$(command -v node 2>/dev/null || true)"
    [ -n "${node_bin}" ] && ln -sf "${node_bin}" "${TMP}/real-bin/node"
    run_setup "${MIN_BIN}:${TMP}/real-bin"
    [ "$rc" -eq 0 ] || fail "real lefthook run must succeed (rc=$rc): $(all_output)"
    grep -qi 'lefthook' "${FIX}/.git/hooks/pre-push" || fail "real lefthook must install its pre-push shim"
    before="$(digest "${FIX}/.git/hooks")"
    run_setup "${MIN_BIN}:${TMP}/real-bin"
    [ "$rc" -eq 0 ] || fail "second real lefthook run must succeed (rc=$rc)"
    [ "$before" = "$(digest "${FIX}/.git/hooks")" ] || fail "the second real lefthook run changed the hooks"
else
    echo "==> (lefthook is not installed on this host; the real-shim check is skipped)"
fi

# Settings must leave room for the waiter's deadline and the hook summary.
python3 - "${REPO_ROOT}" <<'PYSETTINGS'
import json
import pathlib
import re
import subprocess
import sys

root = pathlib.Path(sys.argv[1])
script = (root / "scripts/session-start-remote.sh").read_text()
deadline = int(re.search(r"timeout (\d+)s bash", script).group(1))
for name in (".claude/settings.json", "template/.claude/settings.json.jinja"):
    path = root / name
    if not path.exists():  # Generated repos have only the root settings.
        continue
    entries = json.loads(re.search(r'"SessionStart": (\[.*?\]),\s*"PreToolUse"', path.read_text(), re.S).group(1))
    assert len(entries) == 1 and entries[0]["matcher"] == "startup|resume", name
    hook = entries[0]["hooks"][0]
    assert 'scripts/session-start-remote.sh' in hook["command"], name
    assert hook["timeout"] > deadline, name
    # A missing wrapper must still report its fallback summary to the agent.
    result = subprocess.run(hook["command"], shell=True, env={"CLAUDE_PROJECT_DIR": "/nonexistent-session-checkout"}, capture_output=True, text=True)
    assert result.returncode == 0 and "SessionStart remote preparation:" in result.stdout, name
PYSETTINGS

# --- The SessionStart wrapper is remote-only and always succeeds ---
echo "==> SessionStart is a no-op locally and prepares remote sessions"
make_fixture hook -
mkdir -p "${TMP}/hook-bin"
cat >"${TMP}/hook-bin/timeout" <<'EOF'
#!/usr/bin/env bash
[ "$1" = '90s' ] || exit 99
shift
exec "$@"
EOF
cat >"${TMP}/hook-bin/task" <<'EOF'
#!/usr/bin/env bash
[ "$1" = --dir ] && [ "$3" = setup:remote ] || exit 99
exec bash "$2/scripts/setup-remote.sh"
EOF
chmod +x "${TMP}/hook-bin/task" "${TMP}/hook-bin/timeout"
echo "==> SessionStart distinguishes complete preparation from skipped and warning steps"
for scenario in complete complete-no-lockfiles complete-stray-marker skipped clone-warning fetch-warning; do
    make_fixture "hook-${scenario}" ''
    touch "${FIX}/pnpm-lock.yaml" "${FIX}/uv.lock"
    scenario_path="${TMP}/hook-bin:${STUBS_PATH}"
    fetch_fail_dir=""
    stray_status=""
    case "$scenario" in
    complete-stray-marker) stray_status=1 ;;
    complete-no-lockfiles)
        rm "${FIX}/pnpm-lock.yaml" "${FIX}/uv.lock" "${FIX}/lefthook.yml" "${FIX}/.devcontainer/related-repos.txt"
        ;;
    skipped) scenario_path="${TMP}/hook-bin:${MIN_BIN}" ;;
    clone-warning)
        [ "$HAVE_BOOTSTRAP" = 1 ] || continue
        echo 'test-owner/missing-repo' >"${FIX}/.devcontainer/related-repos.txt"
        ;;
    fetch-warning)
        [ "$HAVE_BOOTSTRAP" = 1 ] || continue
        echo 'test-owner/sibling-a' >"${FIX}/.devcontainer/related-repos.txt"
        git clone -q "${BARE_BASE}/test-owner/sibling-a.git" "${FIX_PARENT}/sibling-a"
        fetch_fail_dir="${FIX_PARENT}/sibling-a"
        ;;
    esac
    rc=0
    CLAUDE_CODE_REMOTE=true STUB_LOG_DIR="${LOG_DIR}" STUB_FETCH_FAIL_DIR="$fetch_fail_dir" STUB_STRAY_STATUS="$stray_status" \
        RELATED_REPOS_GIT_BASE_URL="file://${BARE_BASE}/" PATH="$scenario_path" \
        bash "${FIX}/scripts/session-start-remote.sh" >"${OUT}" 2>"${ERR}" || rc=$?
    [ "$rc" -eq 0 ] || fail "${scenario} SessionStart must exit 0"
    if [ "$scenario" = complete-no-lockfiles ] || { [[ "$scenario" = complete* ]] && [ "$HAVE_BOOTSTRAP" = 1 ]; }; then
        grep -qx '==> SessionStart remote preparation: setup:remote completed.' "$OUT" || fail "complete run needs a complete summary: $(all_output)"
    else
        grep -q '^==> SessionStart remote preparation: setup:remote completed with warnings:' "$OUT" || fail "${scenario} needs a degraded summary: $(all_output)"
    fi
    [ "$(wc -l <"$OUT" | tr -d ' ')" -eq 1 ] || fail "only the compact summary belongs on stdout"
    grep -q 'setup:remote summary' "$ERR" || fail "step details must remain on stderr"
    case "$scenario" in
    complete-stray-marker) grep -q 'completed with warnings: stray tool output' "$ERR" || fail "fixture must emit the stray marker before the final status" ;;
    skipped) grep -q 'skipped steps' "$OUT" && grep -q 'lefthook is not on PATH' "$ERR" || fail "missing tools need a summary and stderr detail" ;;
    clone-warning) grep -q 'with warnings: related repos' "$OUT" || fail "bootstrap warnings must reach the summary" ;;
    fetch-warning) grep -q 'with warnings: related-repo fetch' "$OUT" || fail "fetch warnings must reach the summary" ;;
    esac
done
make_fixture hook -
cat >"${TMP}/hook-bin/task" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${HOOK_TASK_LOG}"
echo "preparation detail"
exit "${HOOK_TASK_RC:-0}"
EOF
cat >"${TMP}/hook-bin/timeout" <<'EOF'
#!/usr/bin/env bash
[ "$1" = '90s' ] || exit 99
shift
exec "$@"
EOF
chmod +x "${TMP}/hook-bin/task" "${TMP}/hook-bin/timeout"
HOOK_TASK_LOG="${TMP}/hook-task.log"
export HOOK_TASK_LOG
for remote in unset false true; do
    rc=0
    (
        export PATH="${TMP}/hook-bin:${MIN_BIN}"
        if [ "$remote" = unset ]; then
            unset CLAUDE_CODE_REMOTE
        else
            export CLAUDE_CODE_REMOTE="$remote"
        fi
        bash "${FIX}/scripts/session-start-remote.sh"
    ) >"${OUT}" 2>"${ERR}" || rc=$?
    [ "$rc" -eq 0 ] || fail "SessionStart $remote must exit 0"
    if [ "$remote" != true ]; then
        [ ! -e "$HOOK_TASK_LOG" ] || fail "local SessionStart must not prepare"
        [ ! -s "$OUT" ] && [ ! -s "$ERR" ] || fail "local SessionStart must be silent"
    else
        grep -qx -- "--dir ${FIX} setup:remote" "$HOOK_TASK_LOG" || fail "remote SessionStart must prepare its checkout"
        grep -q 'SessionStart remote preparation: setup:remote completed.' "${OUT}" || fail "remote SessionStart must print a summary"
        ! grep -q 'preparation detail' "${OUT}" || fail "preparation details must stay off stdout"
        grep -q 'preparation detail' "${ERR}" || fail "preparation details must reach stderr"
    fi
done
rc=0
CLAUDE_CODE_REMOTE=true HOOK_TASK_RC=1 PATH="${TMP}/hook-bin:${MIN_BIN}" \
    bash "${FIX}/scripts/session-start-remote.sh" >"${OUT}" 2>"${ERR}" || rc=$?
[ "$rc" -eq 0 ] || fail "preparation failure must not fail SessionStart"
grep -q 'WARNING: SessionStart remote preparation: setup:remote failed' "${OUT}" || fail "preparation failure must warn"

echo "==> SessionStart reports checkout resolution failures on stdout"
cat >"${TMP}/hook-bin/dirname" <<'EOF'
#!/usr/bin/env bash
echo /nonexistent-session-checkout/scripts
EOF
chmod +x "${TMP}/hook-bin/dirname"
rc=0
CLAUDE_CODE_REMOTE=true PATH="${TMP}/hook-bin:${MIN_BIN}" \
    bash "${FIX}/scripts/session-start-remote.sh" >"${OUT}" 2>"${ERR}" || rc=$?
[ "$rc" -eq 0 ] || fail "checkout resolution failure must not fail SessionStart"
grep -q 'SessionStart remote preparation: could not locate the checkout' "${OUT}" || fail "checkout resolution failure must report its summary on stdout"
rm -f "${TMP}/hook-bin/dirname"

echo "==> SessionStart skips preparation when timeout is missing"
rm -f "${TMP}/hook-bin/timeout" "$HOOK_TASK_LOG"
rc=0
CLAUDE_CODE_REMOTE=true PATH="${TMP}/hook-bin:${MIN_BIN}" \
    bash "${FIX}/scripts/session-start-remote.sh" >"${OUT}" 2>"${ERR}" || rc=$?
[ "$rc" -eq 0 ] || fail "missing timeout must not fail SessionStart"
[ ! -e "$HOOK_TASK_LOG" ] || fail "missing timeout must skip preparation"
grep -q 'SessionStart remote preparation: preparation skipped because timeout is unavailable; run task setup:remote.' "${OUT}" || fail "missing timeout must report a skip and manual setup instruction"

echo "==> SessionStart skips preparation when Python 3 is missing"
cat >"${TMP}/hook-bin/timeout" <<'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
chmod +x "${TMP}/hook-bin/timeout"
mv "${MIN_BIN}/python3" "${TMP}/python3-saved"
CLAUDE_CODE_REMOTE=true PATH="${TMP}/hook-bin:${MIN_BIN}" \
    bash "${FIX}/scripts/session-start-remote.sh" >"${OUT}" 2>"${ERR}" || fail "missing python3 must not fail SessionStart"
[ ! -e "$HOOK_TASK_LOG" ] || fail "missing python3 must skip preparation"
grep -q 'preparation skipped because python3 is unavailable' "${OUT}" || fail "missing python3 must report the manual setup fallback"
mv "${TMP}/python3-saved" "${MIN_BIN}/python3"

echo "==> SessionStart stops waiting without signalling setup, and overlapping hooks share it"
REAL_TIMEOUT="$(command -v timeout 2>/dev/null || true)"
if [ -n "$REAL_TIMEOUT" ]; then
    make_fixture hook-deadline -
    cat >"${TMP}/hook-bin/task" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${HOOK_TASK_LOG}"
echo "$$" >"${HOOK_TASK_PID}"
trap 'echo TERM >>"${HOOK_SIGNALS}"' TERM
trap 'echo INT >>"${HOOK_SIGNALS}"' INT
trap 'echo HUP >>"${HOOK_SIGNALS}"' HUP
echo 'slow preparation started'
# A finite job: the test waits for natural completion, never kills it.
sleep 2
echo 'slow task completed' >>"${HOOK_TASK_LOG}"
EOF
    cat >"${TMP}/hook-bin/timeout" <<EOF
#!/usr/bin/env bash
[ "\$1" = '90s' ] || exit 99
shift
exec "${REAL_TIMEOUT}" 0.1s "\$@"
EOF
    chmod +x "${TMP}/hook-bin/task" "${TMP}/hook-bin/timeout"
    python3 - "${FIX}/scripts/session-start-remote.sh" "${TMP}/hook-bin:${MIN_BIN}" "${TMP}" <<'PYDEADLINE'
import os
import pathlib
import re
import subprocess
import sys
import time

script, path, fixture_tmp = sys.argv[1:]
root = pathlib.Path(fixture_tmp)
log, signals, pid_file = (root / name for name in ("slow-task.log", "signals", "task.pid"))
env = dict(os.environ, CLAUDE_CODE_REMOTE="true", PATH=path,
           HOOK_TASK_LOG=str(log), HOOK_TASK_PID=str(pid_file), HOOK_SIGNALS=str(signals))
started = time.monotonic()
result = subprocess.run(["bash", script], env=env, capture_output=True, text=True)
elapsed = time.monotonic() - started
try:
    assert result.returncode == 0, result
    assert "setup:remote still running" in result.stdout, result
    assert elapsed < 1.5, f"hook waited {elapsed:.2f}s instead of returning at the short deadline"
    assert pid_file.exists(), "deadline did not start preparation"
    pid = int(pid_file.read_text())
    os.kill(pid, 0)  # existence probe, no signal is delivered
    assert not signals.exists(), signals.read_text()
    assert "slow task completed" not in log.read_text(), log.read_text()
    assert all(word in result.stdout for word in ("PID", "log:", "Lefthook", "related repos", "dependencies", "wait")), result
    output_log = pathlib.Path(re.search(r"log: ([^\n]+?)\)", result.stdout).group(1))
    assert output_log.exists(), result
    assert os.getsid(pid) != os.getsid(0), "setup must escape the hook session"
    # A second hook must observe the first run, even after its waiter expired.
    second = subprocess.run(["bash", script], env=env, capture_output=True, text=True)
    assert "setup:remote still running" in second.stdout, second
    assert re.search(r"PID (\d+)", second.stdout).group(1) == re.search(r"PID (\d+)", result.stdout).group(1), (result, second)
    assert log.read_text().count("--dir ") == 1, "overlapping hooks started concurrent setups"
finally:
    # Wait even on assertion failure so fixture cleanup never removes a live
    # worker's files. The stub is deliberately finite and needs no stop signal.
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if log.exists() and "slow task completed" in log.read_text():
            break
        time.sleep(0.02)
assert "slow task completed" in log.read_text(), "setup never completed after the hook returned"
assert not signals.exists(), signals.read_text()
status = output_log.with_name("status")
for _ in range(100):
    if status.exists():
        break
    time.sleep(0.01)
assert status.read_text().strip() == "0", status.read_text()
assert "slow preparation started" in output_log.read_text(), output_log.read_text()
print(f"OK: hook returned in {elapsed:.2f}s; same detached setup survived two deadlines without signals and completed")
PYDEADLINE

    echo "==> an escaped descendant holding setup stdout cannot delay a completed hook"
    make_fixture hook-descendant -
    # hook-deadline's 0.1s timeout stub is still on PATH; this case asserts a
    # completed setup, so restore the hook's real 90s wait rather than race it.
    cat >"${TMP}/hook-bin/timeout" <<EOF
#!/usr/bin/env bash
exec "${REAL_TIMEOUT}" "\$@"
EOF
    cat >"${TMP}/hook-bin/task" <<'EOF'
#!/usr/bin/env bash
exec python3 - <<'PYDAEMON'
import subprocess
import sys
subprocess.Popen([sys.executable, "-c", "import time; time.sleep(2)"],
                 start_new_session=True, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
print("daemon holding stdout started", flush=True)
PYDAEMON
EOF
    chmod +x "${TMP}/hook-bin/task" "${TMP}/hook-bin/timeout"
    python3 - "${FIX}/scripts/session-start-remote.sh" "${TMP}/hook-bin:${MIN_BIN}" <<'PYHOLDER'
import os
import subprocess
import sys
import time
started = time.monotonic()
result = subprocess.run(["bash", sys.argv[1]], env=dict(os.environ, CLAUDE_CODE_REMOTE="true", PATH=sys.argv[2]),
                        capture_output=True, text=True)
elapsed = time.monotonic() - started
assert result.returncode == 0 and "setup:remote completed." in result.stdout, result
assert "daemon holding stdout started" in result.stderr, result
assert elapsed < 1.5, f"wrapper waited {elapsed:.2f}s for a descendant holding stdout"
time.sleep(2)  # let the finite descendant exit before removing the fixture
PYHOLDER

    echo "==> SessionStart reports a dead worker to both its launcher and an overlapping observer"
    make_fixture hook-dead-worker -
    cat >"${TMP}/hook-bin/task" <<'EOF'
#!/usr/bin/env python3
import json
import os
from pathlib import Path
import signal
import shutil
import subprocess
import sys
import time

root = Path(os.environ["HOOK_DEAD_ROOT"])
ready, release, done = (root / name for name in ("dead.ready", "dead.release", "dead.done"))
parent = os.getppid()
ready.write_text(str(parent))
end = time.monotonic() + 5
while not release.exists() and time.monotonic() < end:
    time.sleep(0.01)
assert release.exists(), "test never released the finite setup stub"
# This test alone intentionally ends its own worker. Verify the exact recorded
# worker and re-read its command immediately before TERM; never signal by name.
active = json.loads((root / ".git/session-start-remote/active.json").read_text())
assert active["pid"] == parent, active
command = subprocess.check_output(["ps", "-p", str(parent), "-o", "command="], text=True).rstrip("\n")
state_dir = root / ".git/session-start-remote"
suffix = f" - launch {root} {state_dir}"
expected = {os.path.realpath(sys.executable)}
if sys.platform == "darwin":
    expected.add(os.path.realpath(os.path.join(sys.base_prefix, "Resources/Python.app/Contents/MacOS/Python")))

def worker_command_matches(value):
    if not value.endswith(suffix):
        return False
    executable = value[:-len(suffix)]
    return os.path.realpath(shutil.which(executable) or executable) in expected

assert worker_command_matches(command), command
executable = command[:-len(suffix)]
assert not worker_command_matches(f"{executable} - launch {root}-wrong {state_dir}")
assert not worker_command_matches(f"{executable} - launch {root} {state_dir}-wrong")
assert not worker_command_matches(f"{root / 'wrong-interpreter'}{suffix}")
assert shutil.which("bash") and not worker_command_matches(f"bash{suffix}")
os.kill(parent, signal.SIGTERM)
done.write_text("worker terminated without status\n")
EOF
    cat >"${TMP}/hook-bin/timeout" <<EOF
#!/usr/bin/env bash
[ "\$1" = '90s' ] || exit 99
shift
echo waiter >>"\$HOOK_DEAD_WAITERS"
exec "${REAL_TIMEOUT}" 1s "\$@"
EOF
    chmod +x "${TMP}/hook-bin/task" "${TMP}/hook-bin/timeout"
    run_dead_worker() { # shell-robustness: ok — propagates Python assertion failures, not a reporter
        python3 - "${FIX}/scripts/session-start-remote.sh" "${TMP}/hook-bin:${1}:${MIN_BIN}" <<'PYDEADWORKER'
import json
import os
from pathlib import Path
import subprocess
import sys
import time

script, path = sys.argv[1:]
root = Path(script).parent.parent
ready, release, done, waiters = (root / name for name in ("dead.ready", "dead.release", "dead.done", "dead.waiters"))
env = dict(os.environ, CLAUDE_CODE_REMOTE="true", PATH=path,
           HOOK_DEAD_ROOT=str(root), HOOK_DEAD_WAITERS=str(waiters))
hooks = [subprocess.Popen(["bash", script], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)]
try:
    for _ in range(200):
        if ready.exists():
            break
        time.sleep(0.01)
    assert ready.exists(), "setup never published worker readiness"
    hooks.append(subprocess.Popen(["bash", script], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True))
    for _ in range(200):
        if waiters.exists() and waiters.read_text().count("waiter") == 2:
            break
        time.sleep(0.01)
    assert waiters.read_text().count("waiter") == 2, "both hooks must observe the same worker before it dies"
finally:
    release.touch()
    results = [hook.communicate(timeout=10) for hook in hooks]
for hook, (out, err) in zip(hooks, results):
    assert hook.returncode == 0, (out, err)
    assert "WARNING: SessionStart remote preparation: setup:remote ended without a status" in out, (out, err)
    assert "still running" not in out, out
    assert "log:" in out and "run task setup:remote again" in out, out
assert done.read_text().strip() == "worker terminated without status"
state = root / ".git/session-start-remote"
active = json.loads((state / "active.json").read_text())
assert int(ready.read_text()) == active["pid"], "hooks started different workers"
assert not (Path(active["directory"]) / "status").exists(), "fixture did not exercise a missing status"
assert len(list(state.glob("run-*"))) == 1, "observer launched another setup"
print("OK: launcher and observer both report a terminated worker without a status, never still running")
PYDEADWORKER
    }
    run_dead_worker "${MIN_BIN}"
    echo "==> SessionStart worker identity accepts a virtualenv interpreter"
    python3 -m venv --without-pip "${TMP}/worker-venv"
    make_fixture hook-dead-worker-venv -
    run_dead_worker "${TMP}/worker-venv/bin"

    # Ordered on barriers, never on elapsed time (#2382): the stand-in task
    # waits for the release file, and the stand-in deadline "expires" only when
    # the case creates the deadline file, after it has proved the supervisor
    # dead. The stepped row simulates a wall-clock step: once the task has
    # recorded itself, ps reports a different lstart for every process, as a
    # time sync would. A live task must still be recognized by its boot-relative
    # start, and no hook may report it ended or start a second setup. The legacy
    # row drops that start and the boot ID from task.json, as a hook before
    # #2382 wrote it: such
    # a run, in flight across the upgrade, is still recognized by its lstart.
    # That fallback cannot survive a real clock step, so the legacy row pins
    # lstart for every process instead of reading the host's wall clock.
    cat >"${TMP}/hook-bin/task" <<'EOF2'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${HOOK_TASK_LOG}"
echo "$$" >"${HOOK_TASK_PID}"
# Finite: wait for the test's release, never for a signal. The bound (2400 x
# 0.05 s = 120 s) only stops a broken case from hanging; it is not a margin.
n=0
while [ ! -f "${HOOK_RELEASE}" ] && [ "$n" -lt 2400 ]; do
    sleep 0.05
    n=$((n + 1))
done
echo 'task completed' >>"${HOOK_TASK_LOG}"
EOF2
    cat >"${TMP}/hook-bin/timeout" <<'EOF2'
#!/usr/bin/env bash
# The hook's 90 s budget ends when its waiter does or when the case creates the
# deadline file, whichever is first; the 120 s bound only stops a hang.
[ "$1" = '90s' ] || exit 99
shift
"$@" &
waiter=$!
n=0
while kill -0 "$waiter" 2>/dev/null; do
    if [ -f "${HOOK_DEADLINE}" ] || [ "$n" -ge 2400 ]; then
        kill "$waiter" 2>/dev/null
        wait "$waiter"
        exit 124
    fi
    sleep 0.05
    n=$((n + 1))
done
wait "$waiter"
EOF2
    cat >"${TMP}/hook-bin/ps" <<'EOF2'
#!/usr/bin/env bash
out="$("${HOOK_REAL_PS}" "$@")" || exit
case "${HOOK_PS_CLOCK}:$*" in
legacy:*lstart*) out="$(printf '%s\n' "$out" | sed -E 's/^([^ ]+) .*$/\1 Thu Jan  1 00:00:00 2026/')" ;;
stepped:*lstart*) [ ! -f "${HOOK_CLOCK_STEP}" ] || out="$(printf '%s\n' "$out" | sed -E 's/[0-9]{4}$/1999/')" ;;
esac
printf '%s\n' "$out"
EOF2
    chmod +x "${TMP}/hook-bin/task" "${TMP}/hook-bin/timeout" "${TMP}/hook-bin/ps"
    for clock in steady stepped legacy; do
        echo "==> SessionStart never starts a second setup beside a live task whose supervisor died: ${clock} clock"
        make_fixture "hook-supervisor-death-${clock}" -
        python3 - "${FIX}/scripts/session-start-remote.sh" "${TMP}/hook-bin:${MIN_BIN}" "${clock}" "$(command -v ps)" <<'PYSUPERVISOR'
import fcntl
import json
import os
import pathlib
import re
import signal
import subprocess
import sys
import time

script, path, clock, real_ps = sys.argv[1:]
# Boot identity exists only where /proc does. Without it (macOS) the hook falls
# back to lstart, which a clock step moves: the stepped row has nothing to prove
# there, and the stubbed no-/proc row below pins that documented fallback.
proc = pathlib.Path("/proc/self/stat").exists()
if clock == "stepped" and not proc:
    print("SKIP: stepped clock needs boot-relative identity (/proc); see the no-/proc row")
    sys.exit(0)
embedded = pathlib.Path(script).read_text().split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
defs = {"__name__": "hook"}
exec(embedded.split("\nrole = sys.argv[1]\n", 1)[0], defs)  # definitions only
root = pathlib.Path(script).parent.parent
state = root / ".git/session-start-remote"
log, pid_file, release, deadline, step = (root / name for name in (
    "sup.log", "sup.pid", "sup.release", "sup.deadline", "sup.clock-step"))
env = dict(os.environ, CLAUDE_CODE_REMOTE="true", PATH=path, HOOK_TASK_LOG=str(log),
           HOOK_TASK_PID=str(pid_file), HOOK_RELEASE=str(release), HOOK_DEADLINE=str(deadline),
           HOOK_CLOCK_STEP=str(step), HOOK_PS_CLOCK=clock, HOOK_REAL_PS=real_ps)


def wait_for(predicate, what):
    # A barrier wait. The 120 s ceiling only turns a broken case into a failure.
    for _ in range(12000):
        if predicate():
            return
        time.sleep(0.01)
    raise AssertionError(f"barrier never reached: {what}")


def hook():
    return subprocess.run(["bash", script], env=env, capture_output=True, text=True, timeout=120)


def running(out, pid):
    assert "setup:remote still running" in out and "ended without a status" not in out, out
    assert int(re.search(r"worker PID (\d+)", out).group(1)) == pid, (out, pid)


def setups():
    return log.read_text().count("--dir ")


def run_lock_free():
    with (state / "run.lock").open("a") as probe:
        try:
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            return False


first = subprocess.Popen(["bash", script], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
try:
    wait_for(lambda: pid_file.exists() and pid_file.read_text().strip(), "task started")
    task_pid = int(pid_file.read_text())
    wait_for(lambda: (state / "active.json").exists(), "launch published the active run")
    active = json.loads((state / "active.json").read_text())
    run = pathlib.Path(active["directory"])
    supervisor = active["pid"]
    assert supervisor != task_pid, active
    command = subprocess.check_output([real_ps, "-p", str(supervisor), "-o", "command="], text=True).rstrip("\n")
    assert command.endswith(f" - launch {root} {state}"), command
    # task.json is already written: the task has exec'd.
    record = json.loads((run / "task.json").read_text())
    assert isinstance(record["boot"], int) == proc, (record, proc)
    # Availability is decided as the hook decides it: its own boot_id() reads.
    assert record["boot_id"] == defs["boot_id"](), record
    if clock == "stepped":
        step.touch()
    elif clock == "legacy":
        del record["boot"], record["boot_id"]
        (run / "task.json").write_text(json.dumps(record))
    # This test alone ends the supervisor, and only the supervisor: task keeps running.
    os.kill(supervisor, signal.SIGKILL)
    wait_for(run_lock_free, "the run lock released by the dead supervisor")
    os.kill(task_pid, 0)
    deadline.touch()  # only now may the first hook stop waiting and check
    out, err = first.communicate(timeout=120)
    assert first.returncode == 0, (out, err)
    running(out, task_pid)
    assert "kill -0" in out and "no longer running" in out and "takes no lock" in out, out

    second = hook()
    assert second.returncode == 0, second
    running(second.stdout, task_pid)
    assert setups() == 1, "a second setup started beside the live one:\n" + log.read_text()
    assert len(list(state.glob("run-*"))) == 1, "a second run directory was created"
    assert not (run / "status").exists()
    os.kill(task_pid, 0)  # the hook never signalled the running task
finally:
    release.touch()
    wait_for(lambda: log.exists() and "task completed" in log.read_text(), "task completed")
# The task has exited; wait for it to be gone or reaped.
wait_for(lambda: subprocess.run([real_ps, "-o", "stat=", "-p", str(task_pid)], capture_output=True,
                                text=True).stdout.strip()[:1] in ("", "Z"), "task gone")
# With task gone and no status ever published, the next hook may start fresh;
# without the deadline file it waits for that fresh run's status.
deadline.unlink()
third = hook()
assert third.returncode == 0 and "setup:remote completed." in third.stdout, third
assert setups() == 2, log.read_text()
assert (run / "superseded").exists(), "the dead run was not superseded"
print(f"OK: {clock} clock: a dead supervisor with a live task is observed, never duplicated; a finished one is replaced")
PYSUPERVISOR
    done
    rm "${TMP}/hook-bin/ps"
    # The identity cases below keep the one-second stand-in deadline.
    cat >"${TMP}/hook-bin/timeout" <<EOF2
#!/usr/bin/env bash
[ "\$1" = '90s' ] || exit 99
shift
exec "${REAL_TIMEOUT}" 1s "\$@"
EOF2

    # Keep the working-ps supervisor-only-death case above unchanged. Exercise
    # unknown identity separately, including a real unreaped child on Linux.
    for ps_case in first-fails unavailable-live unavailable-zombie; do
        echo "==> SessionStart unknown process identity: ${ps_case}"
        make_fixture "hook-identity-${ps_case}" -
        cat >"${TMP}/hook-bin/task" <<'EOFIDENTITY'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${HOOK_TASK_LOG}"
echo "$$" >"${HOOK_TASK_PID}"
# Same finite 120 s bound as the supervisor-death case above (#2133).
n=0
while [ ! -f "${HOOK_RELEASE}" ] && [ "$n" -lt 2400 ]; do
    sleep 0.05
    n=$((n + 1))
done
echo 'task completed' >>"${HOOK_TASK_LOG}"
EOFIDENTITY
        cat >"${TMP}/hook-bin/ps" <<'EOFPS'
#!/usr/bin/env bash
if [ "$HOOK_PS_CASE" = first-fails ] && [ -f "$HOOK_PS_SEEN" ]; then
    exec "$HOOK_REAL_PS" "$@"
fi
touch "$HOOK_PS_SEEN"
exit 1
EOFPS
        chmod +x "${TMP}/hook-bin/task" "${TMP}/hook-bin/ps"
        python3 - "${FIX}/scripts/session-start-remote.sh" "${TMP}/hook-bin:${MIN_BIN}" "${ps_case}" "$(command -v ps)" <<'PYIDENTITY'
import ctypes
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

script, path, case, real_ps = sys.argv[1:]
if case == "unavailable-zombie" and not Path("/proc/self/stat").exists():
    print("SKIP: unreaped-zombie fallback requires Linux /proc")
    sys.exit(0)
# Adopt the orphan task so it can be left genuinely unreaped, then reaped by
# this fixture. Never depend on the host's PID 1 reaping (or not reaping) it.
subreaper = sys.platform.startswith("linux")
if subreaper:
    assert ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0) == 0
root = Path(script).parent.parent
state = root / ".git/session-start-remote"
log, pid_file, release, seen = (root / name for name in ("task.log", "task.pid", "release", "ps.seen"))
env = dict(os.environ, CLAUDE_CODE_REMOTE="true", PATH=path, HOOK_PS_CASE=case,
           HOOK_REAL_PS=real_ps, HOOK_PS_SEEN=str(seen), HOOK_TASK_LOG=str(log),
           HOOK_TASK_PID=str(pid_file), HOOK_RELEASE=str(release))


def hook():
    return subprocess.run(["bash", script], env=env, capture_output=True, text=True, timeout=15)


def wait_for(predicate, description="fixture condition"):
    for _ in range(500):
        if predicate():
            return
        time.sleep(0.01)
    raise AssertionError(f"{description} timed out")


def running(result, pid):
    assert result.returncode == 0 and "setup:remote still running" in result.stdout, result
    assert int(re.search(r"worker PID (\d+)", result.stdout).group(1)) == pid, result


first = subprocess.Popen(["bash", script], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
task_pid = None
try:
    wait_for(lambda: pid_file.exists() and pid_file.read_text().strip())
    task_pid = int(pid_file.read_text())
    wait_for(lambda: (state / "active.json").exists(), "launch writing active.json")
    active = json.loads((state / "active.json").read_text())
    run = Path(active["directory"])
    supervisor = active["pid"]
    command = subprocess.check_output([real_ps, "-p", str(supervisor), "-o", "command="], text=True).strip()
    assert supervisor != task_pid and command.endswith(f" - launch {root} {state}"), command
    if case != "unavailable-zombie":
        # With boot identity recorded, the tick comparison decides before the
        # unknown-identity fallback is reached. Drop it, as a host without
        # /proc records nothing there, so these cases exercise that fallback.
        record = json.loads((run / "task.json").read_text())
        assert isinstance(record["boot"], int) == Path("/proc/self/stat").exists(), record
        record["boot"] = record["boot_id"] = None
        (run / "task.json.tmp").write_text(json.dumps(record))
        (run / "task.json.tmp").replace(run / "task.json")  # the first hook may be reading it
    os.kill(supervisor, signal.SIGKILL)  # fixture only; never signal preparation
    with (state / "run.lock").open("a") as probe:
        def unlocked():
            try:
                fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                return False
        wait_for(unlocked)
    out, err = first.communicate(timeout=15)
    if case == "unavailable-zombie":
        running(subprocess.CompletedProcess([], first.returncode, out, err), task_pid)
        release.touch()
        proc = Path(f"/proc/{task_pid}/stat")
        wait_for(lambda: proc.read_text().rsplit(")", 1)[1].split()[0] == "Z")
        os.kill(task_pid, 0)  # succeeds for the zombie, but must not imply alive
        # Observe the ended state before a fresh launcher supersedes this run.
        hook_program = Path(script).read_text()
        embedded = hook_program.split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
        observed = subprocess.run([sys.executable, "-", "check", str(state), str(run)],
                                  input=embedded, env=env, capture_output=True, text=True, timeout=5)
        assert observed.returncode == 0 and observed.stdout.startswith("ended\n"), observed
        second = hook()
        assert second.returncode == 0 and "setup:remote completed." in second.stdout, second
        assert log.read_text().count("--dir ") == 2, log.read_text()
        assert (run / "superseded").exists()
    else:
        # Run subsequent hooks even if the first misreported the task. This
        # catches the original duplicate-setup hazard, not only warning text.
        second, third = hook(), hook()
        assert log.read_text().count("--dir ") == 1, "a second concurrent setup started: " + log.read_text()
        for result in (subprocess.CompletedProcess([], first.returncode, out, err), second, third):
            running(result, task_pid)
        assert len(list(state.glob("run-*"))) == 1
        os.kill(task_pid, 0)
    recorded = json.loads((run / "task.json").read_text())
    assert recorded["start"] is None, "unknown start must be null, never an empty identity"
finally:
    release.touch()
    first.communicate(timeout=15)
    if task_pid:
        if subreaper:
            # Blocking wait is bounded by the stub's finite release loop.
            os.waitpid(task_pid, 0)
        else:
            wait_for(lambda: log.exists() and "task completed" in log.read_text())
print(f"OK: {case}: unknown start normalized; liveness and replacement preserved")
PYIDENTITY
    done
    rm "${TMP}/hook-bin/ps"

    echo "==> SessionStart task identity: start ticks and boot ID decide; without /proc, lstart does"
    python3 - "${REPO_ROOT}/scripts/session-start-remote.sh" "${TMP}" <<'PYTICKS'
import json
from pathlib import Path
import subprocess
import sys
import tempfile

script, fixture_tmp = sys.argv[1:]
embedded = Path(script).read_text().split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
hook = {"__name__": "hook"}
exec(embedded.split("\nrole = sys.argv[1]\n", 1)[0], hook)  # definitions only
run = Path(tempfile.mkdtemp(dir=fixture_tmp))
live = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])


def alive(**record):
    (run / "task.json").write_text(json.dumps(dict(record, pid=live.pid)))
    return hook["task_alive"](run)


try:
    start = hook["process_start"](live.pid)[1]
    assert start, "ps must report the live process start"
    ticks, boot = hook["boot_start"](live.pid), hook["boot_id"]()
    if Path("/proc/self/stat").exists():
        assert isinstance(ticks, int), ticks
        assert alive(start=start, boot=ticks, boot_id=boot), "the live task itself"
        # lstart still matches, so only the tick comparison can reject these.
        assert not alive(start=start, boot=ticks + 1, boot_id=boot), "a live PID with other ticks is reused"
        assert alive(start=start, boot=ticks), "a record without a boot ID falls back as before"
        if boot is not None:
            assert not alive(start=start, boot=ticks, boot_id=boot + "-other"), "a record from another boot"
    else:
        print("SKIP: start ticks and boot ID need /proc; the no-/proc rows below still run")
    # A host without /proc: no boot identity on either side, so the documented
    # fallback is the wall-clock lstart, which a clock step does move. ps is
    # stubbed to a fixed lstart so these rows never depend on the real clock.
    hook["boot_start"] = hook["boot_id"] = lambda *pid: None
    fixed = "Thu Jan  1 00:00:00 2026"
    hook["process_start"] = lambda pid: ("S", fixed)
    assert alive(start=fixed, boot=None, boot_id=None), "no /proc: matching lstart is alive"
    assert not alive(start=fixed[:-4] + "1999", boot=None, boot_id=None), "no /proc: lstart decides"
    assert alive(start=fixed, boot=12345, boot_id="recorded-elsewhere"), "no current identity: lstart decides"
finally:
    live.kill()
    live.wait()
print("OK: ticks and boot ID reject a reused live PID; without /proc lstart decides")
PYTICKS

    echo "==> SessionStart bounds superseded run directories and never deletes one still in use"
    make_fixture hook-prune -
    cat >"${TMP}/hook-bin/task" <<'EOF2'
#!/usr/bin/env bash
echo "ran $*"
EOF2
    cat >"${TMP}/hook-bin/timeout" <<'EOF2'
#!/usr/bin/env bash
[ "$1" = '90s' ] || exit 99
shift
exec "$@"
EOF2
    chmod +x "${TMP}/hook-bin/task" "${TMP}/hook-bin/timeout"
    python3 - "${FIX}/scripts/session-start-remote.sh" "${TMP}/hook-bin:${MIN_BIN}" "${TMP}" <<'PYPRUNE'
import json
import os
import pathlib
import subprocess
import sys
import time

script, path, fixture_tmp = sys.argv[1:]
root = pathlib.Path(script).parent.parent
state = root / ".git/session-start-remote"
env = dict(os.environ, CLAUDE_CODE_REMOTE="true", PATH=path)
DAY = 24 * 60 * 60


def hook():
    result = subprocess.run(["bash", script], env=env, capture_output=True, text=True, timeout=30)
    assert result.returncode == 0 and "setup:remote completed." in result.stdout, result
    return pathlib.Path(json.loads((state / "active.json").read_text())["directory"])


def age(run, seconds, marker=True):
    when = time.time() - seconds
    for item in [*run.rglob("*"), run]:
        os.utime(item, (when, when))
    if marker:
        (run / "superseded").write_text("")
        os.utime(run / "superseded", (when, when))


def runs():
    return {item.name for item in state.glob("run-*")}


def plant(name, **kwargs):
    run = state / name
    run.mkdir()
    (run / "output.log").write_text("old\n")
    (run / "status").write_text("0\n")
    age(run, kwargs.pop("seconds"), **kwargs)
    return run


first = hook()
assert runs() == {first.name} and not (first / "superseded").exists(), "the active run must stay unmarked"
age(first, 3 * DAY, marker=False)  # ancient files, but still the active run
stale = plant("run-stale", seconds=2 * DAY)
recent = plant("run-recent", seconds=600)
future = plant("run-future", seconds=-600)
legacy = plant("run-legacy", seconds=3 * DAY, marker=False)  # left by a hook that never marked runs
outside = pathlib.Path(fixture_tmp) / "outside-target"
outside.mkdir()
(outside / "keep").write_text("keep\n")
(state / "run-link").symlink_to(outside)

second = hook()
assert first.exists() and (first / "superseded").exists(), "the previous run is superseded, not deleted"
assert not stale.exists(), "a run superseded for over a day must be pruned"
assert recent.exists() and future.exists(), "a recently superseded run may still be read"
assert legacy.exists() and (legacy / "superseded").exists(), "an unmarked run is adopted, not deleted"
assert (outside / "keep").exists() and (state / "run-link").is_symlink(), "pruning must not follow symlinks"
assert second.exists() and not (second / "superseded").exists(), "the new active run is untouched"
assert second.name not in {first.name, stale.name}

age(first, 2 * DAY)
age(legacy, 2 * DAY)
third = hook()
assert not first.exists() and not legacy.exists(), "old superseded runs must be pruned"
assert recent.exists() and second.exists() and (second / "superseded").exists() and third.exists()
assert runs() == {recent.name, future.name, second.name, third.name, "run-link"}, runs()
print("OK: superseded runs age out after a day; the active run, fresh runs and symlinks survive")
PYPRUNE

else
    echo "skip: timeout is unavailable; the real deadline scenario cannot run"
fi

echo "test-setup-remote.sh passed"
