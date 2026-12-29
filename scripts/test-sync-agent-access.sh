#!/usr/bin/env bash
# test-sync-agent-access.sh — unit-test sync-agent-access.sh against fixtures in
# a temporary directory (no network; no real agent settings are touched).
#
# Run via `task test:agent-access`.
set -euo pipefail
cd "$(dirname "$0")/.."

SUT="$(pwd -P)/scripts/sync-agent-access.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-sync-agent-access.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT
TMP="$(cd "${TMP}" && pwd -P)"

fail() {
    # shell-robustness: ok — always exits on failure.
    echo "TEST FAIL: $*" >&2
    exit 1
}

command -v jq >/dev/null 2>&1 || fail "jq is required"

claude=.claude/settings.json
gemini=.gemini/settings.json
codex=.codex/config.toml

# fixture NAME [list line...] — a repository root holding that sibling list.
fixture() {
    repo="${TMP}/$1"
    shift
    mkdir -p "${repo}/.devcontainer"
    printf '%s\n' "$@" >"${repo}/.devcontainer/related-repos.txt"
}

run() {
    "$SUT" "$repo" >"${TMP}/out.log" 2>&1
}

must_run() {
    run || {
        cat "${TMP}/out.log" >&2
        fail "$1: the script failed"
    }
}

# file REL LINE... — write a fixture file, one argument per line.
file() {
    local rel="$1"
    shift
    mkdir -p "$(dirname "${repo}/${rel}")"
    printf '%s\n' "$@" >"${repo}/${rel}"
}

assert_json() {
    local rel="$1" query="$2" expected="$3" actual
    actual="$(jq -c "$query" "${repo}/${rel}")" || fail "${repo##*/}: ${rel} is not JSON"
    [ "$actual" = "$expected" ] || fail "${repo##*/}: ${rel} ${query} is ${actual}, expected ${expected}"
}

assert_file() {
    local rel="$1"
    shift
    printf '%s\n' "$@" >"${TMP}/expected"
    diff -u "${TMP}/expected" "${repo}/${rel}" >&2 || fail "${repo##*/}: ${rel} differs from expected"
}

snapshot() {
    rm -rf "${TMP}/snapshot"
    cp -Rp "$repo" "${TMP}/snapshot"
}

assert_unchanged() {
    diff -r "${TMP}/snapshot" "$repo" >&2 || fail "$1: a file changed"
}

json_for() {
    printf '"../%s","../../../%s","../../../../../%s"' "$1" "$1" "$1"
}

# ── Nothing to do ───────────────────────────────────────────────────
echo "==> a missing, empty or comment-only list changes and creates nothing"
for case_name in missing empty comments; do
    fixture "noop-${case_name}" ""
    case "$case_name" in
    missing) rm "${repo}/.devcontainer/related-repos.txt" ;;
    comments) printf '# someorg/commented\n\n   # another\n' >"${repo}/.devcontainer/related-repos.txt" ;;
    esac
    snapshot
    must_run "$case_name list"
    assert_unchanged "$case_name list"
    file "$claude" '{"permissions":{"allow":[]}}'
    file "$codex" 'model = "x"'
    snapshot
    must_run "$case_name list with configs"
    assert_unchanged "$case_name list with configs"
done

# ── Every entry form, into a repository with no agent files ─────────
echo "==> every entry form gives the expected entries in all three files"
fixture forms \
    '# siblings' \
    'someorg/alpha' \
    'someorg/bravo@main' \
    'https://github.com/someorg/charlie' \
    'https://github.com/someorg/delta.git' \
    'git@github.com:someorg/echo.git' \
    '  someorg/foxtrot@feature/x   # trailing comment  '
must_run forms
expected_json=""
expected_toml=()
for name in alpha bravo charlie delta echo foxtrot; do
    expected_json="${expected_json}${expected_json:+,}$(json_for "$name")"
    expected_toml+=("  \"../../${name}\"," "  \"../../../../${name}\"," "  \"../../../../../../${name}\",")
done
assert_json "$claude" '.' "{\"permissions\":{\"additionalDirectories\":[${expected_json}]}}"
assert_json "$gemini" '.' "{\"context\":{\"includeDirectories\":[${expected_json}]}}"
assert_file "$codex" '[sandbox_workspace_write]' 'writable_roots = [' "${expected_toml[@]}" ']'

echo "==> a second run is byte-identical"
snapshot
must_run "second run"
assert_unchanged "second run"

# ── Existing content survives ───────────────────────────────────────
echo "==> existing entries, other keys and file modes survive"
fixture keep 'someorg/alpha'
file "$claude" \
    '{"permissions":{"allow":["Bash(task:*)"],"additionalDirectories":["../kept","../alpha"]},' \
    ' "sandbox":{"filesystem":{"allowRead":["../kept"]}}}'
file "$gemini" '{"theme":"x","context":{"fileName":"AGENTS.md"}}'
file "$codex" \
    '# top comment' \
    'project_doc_max_bytes = 131072' \
    '' \
    '[agents.reviewer]' \
    '# writable_roots and sandbox_workspace_write in a comment are ignored' \
    'description = "reviews"'
chmod 600 "${repo}/${claude}"
must_run keep
assert_json "$claude" '.permissions.additionalDirectories' \
    '["../kept","../alpha","../../../alpha","../../../../../alpha"]'
assert_json "$claude" '.permissions.allow' '["Bash(task:*)"]'
assert_json "$claude" '.sandbox' '{"filesystem":{"allowRead":["../kept"]}}'
assert_json "$gemini" '.theme' '"x"'
assert_json "$gemini" '.context.fileName' '"AGENTS.md"'
assert_json "$gemini" '.context.includeDirectories' "[$(json_for alpha)]"
assert_file "$codex" \
    '# top comment' \
    'project_doc_max_bytes = 131072' \
    '' \
    '[sandbox_workspace_write]' \
    'writable_roots = [' \
    '  "../../alpha",' \
    '  "../../../../alpha",' \
    '  "../../../../../../alpha",' \
    ']' \
    '' \
    '[agents.reviewer]' \
    '# writable_roots and sandbox_workspace_write in a comment are ignored' \
    'description = "reviews"'
mode="$(stat -c %a "${repo}/${claude}" 2>/dev/null || stat -f %Lp "${repo}/${claude}")"
[ "$mode" = 600 ] || fail "keep: ${claude} mode became ${mode}"

echo "==> no sandbox key is added to the Claude settings"
fixture nosandbox 'someorg/alpha'
file "$claude" '{"permissions":{"allow":[]}}'
must_run nosandbox
assert_json "$claude" 'keys_unsorted' '["permissions"]'
assert_json "$claude" '.permissions | keys_unsorted' '["additionalDirectories","allow"]'

# ── Where a new TOML table goes ─────────────────────────────────────
echo "==> a new table goes above the first one, or at the end of a file without any"
block=('[sandbox_workspace_write]' 'writable_roots = [' '  "../../alpha",'
    '  "../../../../alpha",' '  "../../../../../../alpha",' ']')

fixture place-tables 'someorg/alpha'
file "$codex" 'model = "x"' '' '[features]' 'a = true' '' '[agents.reviewer]' 'b = 1'
must_run place-tables
assert_file "$codex" 'model = "x"' '' "${block[@]}" '' '[features]' 'a = true' '' '[agents.reviewer]' 'b = 1'

fixture place-comment 'someorg/alpha'
file "$codex" 'model = "x"' '' '# about the targets,' '# over two lines' '[[notify.targets]] # first' 'b = 1'
must_run place-comment
assert_file "$codex" 'model = "x"' '' "${block[@]}" '' '# about the targets,' '# over two lines' \
    '[[notify.targets]] # first' 'b = 1'

fixture place-none 'someorg/alpha'
file "$codex" 'model = "x"'
must_run place-none
assert_file "$codex" 'model = "x"' '' "${block[@]}"

fixture place-array 'someorg/alpha'
arrays=('matrix = [' '[1, 2],' '["a", "b"],' '[3]' ']'
    'flags = [' '[1],' '[true]' ']'
    'limits = [' '[nan] # comment' ']')
file "$codex" "${arrays[@]}" '' '[features]' 'a = true'
must_run place-array
assert_file "$codex" "${arrays[@]}" '' "${block[@]}" '' '[features]' 'a = true'

# A template update adds tables at the end of the file; the two must merge.
base=('model = "x"' '' '[agents.reviewer]' 'b = 1')
fixture place-merge 'someorg/alpha'
file "$codex" "${base[@]}"
must_run place-merge
printf '%s\n' "${base[@]}" >"${TMP}/merge-base.toml"
printf '%s\n' "${base[@]}" '' '[agents.implementer]' 'c = 2' >"${TMP}/merge-update.toml"
git merge-file -p "${repo}/${codex}" "${TMP}/merge-base.toml" "${TMP}/merge-update.toml" >/dev/null ||
    fail "place-merge: the synced file conflicts with a table added at the end"

# ── TOML layouts that are edited ────────────────────────────────────
# (A file without the table is covered above.)
echo "==> a table without the key, and both array layouts, are extended"
all_alpha='"../../alpha", "../../../../alpha", "../../../../../../alpha"'

fixture toml-nokey 'someorg/alpha'
file "$codex" '[sandbox_workspace_write]' 'network_access = true' '' '[other]' 'a = 1'
must_run toml-nokey
assert_file "$codex" '[sandbox_workspace_write]' 'writable_roots = [' \
    '  "../../alpha",' '  "../../../../alpha",' '  "../../../../../../alpha",' ']' \
    'network_access = true' '' '[other]' 'a = 1'

fixture toml-single 'someorg/alpha'
file "$codex" '[sandbox_workspace_write]' 'writable_roots = ["/kept", "../../alpha"]'
must_run toml-single
assert_file "$codex" '[sandbox_workspace_write]' \
    'writable_roots = ["/kept", "../../alpha", "../../../../alpha", "../../../../../../alpha"]'

fixture toml-single-comma 'someorg/alpha'
file "$codex" '[sandbox_workspace_write]' 'writable_roots = ["/kept",]'
must_run toml-single-comma
assert_file "$codex" '[sandbox_workspace_write]' "writable_roots = [\"/kept\", ${all_alpha}]"

fixture toml-empty 'someorg/alpha'
file "$codex" '[sandbox_workspace_write]' 'writable_roots = []'
must_run toml-empty
assert_file "$codex" '[sandbox_workspace_write]' "writable_roots = [${all_alpha}]"

fixture toml-multi 'someorg/alpha'
file "$codex" '[sandbox_workspace_write]' 'writable_roots = [' '    "/kept",' \
    '    "/two"' ']' 'network_access = true'
must_run toml-multi
assert_file "$codex" '[sandbox_workspace_write]' 'writable_roots = [' '    "/kept",' \
    '    "/two",' '    "../../alpha",' '    "../../../../alpha",' '    "../../../../../../alpha",' \
    ']' 'network_access = true'
snapshot
must_run "toml-multi second run"
assert_unchanged "toml-multi second run"

# ── Files that cannot be edited ─────────────────────────────────────
echo "==> a malformed or unsupported file leaves all three untouched"
# refuses NAME REL LINE... — REL holds those lines; the others are fine.
refuses() {
    local name="$1" rel="$2"
    shift 2
    fixture "refuse-${name}" 'someorg/alpha'
    file "$claude" '{"permissions":{}}'
    file "$gemini" '{}'
    file "$codex" 'a = 1'
    file "$rel" "$@"
    snapshot
    if run; then
        fail "${name}: the script accepted ${rel}"
    fi
    assert_unchanged "$name"
    grep -Fq "$rel" "${TMP}/out.log" || fail "${name}: the message does not name ${rel}"
}
refuses claude-json "$claude" '{"permissions":'
refuses claude-two-docs "$claude" '{}' '{}'
refuses claude-shape "$claude" '{"permissions":{"additionalDirectories":"../x"}}'
refuses gemini-json "$gemini" 'not json'
refuses gemini-empty "$gemini" ''
refuses toml-dotted "$codex" 'sandbox_workspace_write.network_access = true'
refuses toml-inline "$codex" 'sandbox_workspace_write = { network_access = true }'
refuses toml-twice "$codex" '[sandbox_workspace_write]' '[sandbox_workspace_write]'
refuses toml-list "$codex" '[[sandbox_workspace_write]]'
refuses toml-not-array "$codex" '[sandbox_workspace_write]' 'writable_roots = "/x"'
refuses toml-numbers "$codex" '[sandbox_workspace_write]' 'writable_roots = [1]'
refuses toml-array-comment "$codex" '[sandbox_workspace_write]' 'writable_roots = [' '  # why' '  "/x",' ']'
refuses toml-trailing-comment "$codex" '[sandbox_workspace_write]' 'writable_roots = ["/x"] # why'
refuses toml-escape "$codex" '[sandbox_workspace_write]' 'writable_roots = ["/a\"b"]'
refuses toml-missing-comma "$codex" '[sandbox_workspace_write]' 'writable_roots = [' '  "/x"' '  "/y"' ']'
refuses toml-key-twice "$codex" '[sandbox_workspace_write]' 'writable_roots = []' 'writable_roots = []'
refuses toml-outside-table "$codex" 'writable_roots = ["/x"]'
refuses toml-other-place "$codex" 'note = "see sandbox_workspace_write"'
refuses toml-open "$codex" '[sandbox_workspace_write]' 'writable_roots = ["/x",'
refuses toml-multiline-string "$codex" 'a = """' '[sandbox_workspace_write]' '"""'
grep -Fq "writable_roots = [${all_alpha}]" "${TMP}/out.log" ||
    fail "an unsupported TOML layout does not print the line to add"

# ── Links, and a file where a folder belongs ────────────────────────
echo "==> nothing is written through a symbolic link or over a file"
# guarded NAME — a repository whose three settings files all need entries.
guarded() {
    fixture "$1" 'someorg/alpha'
    file "$claude" '{}'
    file "$gemini" '{}'
    file "$codex" 'a = 1'
}
# must_refuse NAME MESSAGE — exit 1, saying MESSAGE and that nothing changed.
must_refuse() {
    local rc=0
    run || rc=$?
    [ "$rc" -eq 1 ] || fail "$1: exit ${rc}, expected 1"
    grep -Fq "$2. No file was changed." "${TMP}/out.log" || fail "$1: no message '$2'"
}
# still_linked NAME LINK TARGET
still_linked() {
    [ -L "$2" ] && [ "$(readlink "$2")" = "$3" ] || fail "$1: the link changed"
}

guarded link-folder
outside="${TMP}/link-folder-outside"
mv "${repo}/.codex" "$outside"
ln -s "$outside" "${repo}/.codex"
must_refuse link-folder '.codex is a symbolic link'
still_linked link-folder "${repo}/.codex" "$outside"
assert_file "$codex" 'a = 1'
assert_file "$claude" '{}'
assert_file "$gemini" '{}'

guarded link-file
outside="${TMP}/link-file-outside.json"
mv "${repo}/${claude}" "$outside"
chmod 600 "$outside"
ln -s "$outside" "${repo}/${claude}"
must_refuse link-file "${claude} is a symbolic link"
still_linked link-file "${repo}/${claude}" "$outside"
assert_file "$claude" '{}'
mode="$(stat -c %a "$outside" 2>/dev/null || stat -f %Lp "$outside")"
[ "$mode" = 600 ] || fail "link-file: the target's mode became ${mode}"
assert_file "$gemini" '{}'
assert_file "$codex" 'a = 1'

guarded link-dangling
outside="${TMP}/link-dangling-outside.json"
rm "${repo}/${gemini}"
ln -s "$outside" "${repo}/${gemini}"
must_refuse link-dangling "${gemini} is a symbolic link"
still_linked link-dangling "${repo}/${gemini}" "$outside"
[ ! -e "$outside" ] || fail "link-dangling: the target was created"
assert_file "$claude" '{}'
assert_file "$codex" 'a = 1'

guarded folder-is-file
rm -r "${repo}/.gemini"
printf 'kept\n' >"${repo}/.gemini"
must_refuse folder-is-file '.gemini is not a directory'
assert_file .gemini 'kept'
assert_file "$claude" '{}'
assert_file "$codex" 'a = 1'

guarded folder-at-path
rm "${repo}/${codex}"
mkdir "${repo}/${codex}"
must_refuse folder-at-path "${codex} is not a file"
[ -d "${repo}/${codex}" ] && [ -z "$(ls -A "${repo}/${codex}")" ] || fail "folder-at-path: the folder changed"
assert_file "$claude" '{}'
assert_file "$gemini" '{}'

# A file with nothing to add is left alone, link or not.
guarded link-done
must_run link-done
outside="${TMP}/link-done-outside.json"
mv "${repo}/${claude}" "$outside"
ln -s "$outside" "${repo}/${claude}"
must_run "link-done second run"
still_linked link-done "${repo}/${claude}" "$outside"

# ── Names ───────────────────────────────────────────────────────────
echo "==> two entries with one name give one set"
fixture same 'someorg/alpha' 'otherorg/alpha@main' 'https://github.com/someorg/alpha.git'
must_run same
assert_json "$claude" '.permissions.additionalDirectories' "[$(json_for alpha)]"

echo "==> a name GitHub does not allow is skipped with a warning"
fixture badname 'someorg/a"b' 'someorg/sp ace' 'someorg/café' 'someorg/a.b_c-1'
must_run badname
assert_json "$claude" '.permissions.additionalDirectories' "[$(json_for a.b_c-1)]"
[ "$(grep -c 'WARNING: skipping' "${TMP}/out.log")" -eq 3 ] || fail "badname: expected three warnings"
fixture onlybad 'someorg/a"b'
snapshot
must_run onlybad
assert_unchanged onlybad

# ── Without jq ──────────────────────────────────────────────────────
echo "==> without jq the task fails with a message"
mkdir -p "${TMP}/nojq"
for tool in bash dirname mktemp rm awk; do
    ln -s "$(command -v "$tool")" "${TMP}/nojq/${tool}"
done
fixture nojq 'someorg/alpha'
snapshot
if PATH="${TMP}/nojq" "$SUT" "$repo" >"${TMP}/out.log" 2>&1; then
    fail "nojq: the script succeeded without jq"
fi
assert_unchanged nojq
grep -q 'jq is required' "${TMP}/out.log" || fail "nojq: no message about jq"

echo "test-sync-agent-access: PASS"
