#!/usr/bin/env bash
# test-release-title.sh — unit-test require-release-title.sh: a content change
# under a non-releasing title fails; releasing titles and non-content chores
# pass; path-prefix matching respects the `/` boundary; a batch PR is judged
# commit by commit. Run via `task test:release-title`.
set -euo pipefail
cd "$(dirname "$0")/.."
# The title cases below are the local pre-flight: no landing metadata at all.
unset PR_HEAD_REF PR_HEAD_REPO PR_BASE_REF PR_BASE_REPO DEFAULT_BRANCH
guard="./scripts/require-release-title.sh"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}

# run TITLE CHANGED_FILES PREFIX... -> echoes the guard's exit code.
run() {
    _t="$1"
    _c="$2"
    shift 2
    _rc=0
    PR_TITLE="$_t" PR_BODY="" CHANGED_FILES="$_c" "$guard" "$@" >/dev/null 2>&1 || _rc=$?
    echo "$_rc"
}

echo "==> content change under a chore title fails"
[ "$(run 'chore: update to harmon-init v4.0.0' "$(printf 'ai/skills/repo/x.md\nREADME.md')" ai/skills templates scripts)" = 1 ] ||
    fail "chore + skill change should fail"

echo "==> ambient PR_BODY cannot make an unrelated case pass"
PR_BODY='BREAKING CHANGE: inherited from the caller'
[ "$(run 'chore: update to harmon-init v4.0.0' 'ai/skills/repo/x.md' ai/skills)" = 1 ] ||
    fail "run helper leaked the caller's PR_BODY into an isolated test case"
unset PR_BODY

echo "==> the same content change under a fix title passes"
[ "$(run 'fix(standardize-repo): publish skill updates' 'ai/skills/repo/x.md' ai/skills templates scripts)" = 0 ] ||
    fail "fix + skill change should pass"

echo "==> a feat title passes"
[ "$(run 'feat: add a skill' 'ai/skills/new.md' ai/skills)" = 0 ] || fail "feat should pass"

echo "==> a breaking-change (!) chore-shaped title passes"
[ "$(run 'refactor!: drop a skill' 'ai/skills/old.md' ai/skills)" = 0 ] || fail "! breaking should pass"

echo "==> a stray '!:' later in a chore title does NOT bypass the guard"
[ "$(run 'chore: update docs !: not breaking' 'ai/skills/x.md' ai/skills)" = 1 ] ||
    fail "a bare !: elsewhere in the title must not count as breaking"

echo "==> BREAKING CHANGE in the body passes even with a chore title"
_rc=0
PR_TITLE='chore: x' PR_BODY='BREAKING CHANGE: removed foo' CHANGED_FILES='ai/skills/x.md' \
    "$guard" ai/skills >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "BREAKING CHANGE body should pass"

echo "==> a chore touching only non-content paths passes"
[ "$(run 'chore: tidy docs' "$(printf 'docs/x.md\nREADME.md')" ai/skills templates scripts)" = 0 ] ||
    fail "chore without content change should pass"

echo "==> docs is non-releasing: docs title touching a guarded path fails"
[ "$(run 'docs(standardize-repo): tweak' 'ai/skills/repo/x.md' ai/skills)" = 1 ] ||
    fail "docs + guarded content should fail"

echo "==> a nested file under a prefix matches"
[ "$(run 'chore: x' 'templates/scriptTemplates/shellScriptTemplate.sh' templates)" = 1 ] ||
    fail "nested file under templates should match"

echo "==> prefix boundary: a sibling dir sharing a name prefix does NOT match"
[ "$(run 'chore: x' 'ai/skills-extra/x.md' ai/skills)" = 0 ] ||
    fail "ai/skills-extra must not match the ai/skills prefix"

echo "==> a configured prefix written with a trailing slash still matches"
[ "$(run 'chore: x' 'templates/x.sh' templates/)" = 1 ] ||
    fail "a trailing-slash prefix (templates/) must still match templates/x.sh"

echo "==> an unconventional title with a content change fails"
[ "$(run 'update the skills' 'ai/skills/x.md' ai/skills)" = 1 ] ||
    fail "unconventional title + content change should fail"

echo "==> no prefixes configured is inert (exit 0)"
[ "$(run 'chore: x' 'ai/skills/x.md')" = 0 ] || fail "no prefixes should be inert"

echo "==> an empty title is a usage error (exit 2)"
_rc=0
PR_TITLE='' CHANGED_FILES='ai/skills/x.md' "$guard" ai/skills >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "empty title should be a usage error"

# ── Batch PRs: a rebase merge lands every commit under its own subject ──────
# Real commits in a throwaway repository, because the rule is about which commit
# changed which file. GIT_* is cleared so a run inside a git hook cannot point
# these commands at the enclosing checkout.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
guard_abs="$PWD/scripts/require-release-title.sh"
workflow="$PWD/.github/workflows/release-content-guard.yml"
fixture_dir="$(mktemp -d "${TMPDIR:-/tmp}/test-release-title.XXXXXX")"
trap 'rm -rf "$fixture_dir"' EXIT
repo="$fixture_dir/repo"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
git init -q "$repo"
g() { git -C "$repo" "$@"; }
# commit MESSAGE PATH... — one commit that rewrites each path.
commit() {
    _cm_message="$1"
    shift
    for _cm_path in "$@"; do
        mkdir -p "$repo/$(dirname "$_cm_path")"
        printf '%s\n' "$_cm_message" >>"$repo/$_cm_path"
        g add -- "$_cm_path"
    done
    g commit -q --allow-empty -m "$_cm_message"
}
g checkout -q -b main
# Older history, so that a shallow clone below has something to cut off.
commit 'chore: root'
commit 'chore: second'
commit 'feat: base' ai/skills/x.md docs/x.md

# batch — start a fresh batch branch from the default branch.
batch() { g checkout -q -B batch/2026-01-01 main; }
# land HEAD_REF HEAD_REPO BASE_REF TITLE — the guard's exit code for the commits
# main..HEAD, as the workflow would call it. land_base and land_head replace
# either end of that range. Output is kept in $fixture_dir/out.
land() {
    _ld_rc=0
    (
        cd "$repo"
        unset CHANGED_FILES
        PR_HEAD_REF="$1" PR_HEAD_REPO="$2" PR_BASE_REF="$3" PR_BASE_REPO=acme/repo \
            DEFAULT_BRANCH="${land_default-main}" PR_TITLE="$4" PR_BODY="${land_body:-}" \
            BASE_SHA="${land_base-main}" HEAD_SHA="${land_head:-HEAD}" "$guard_abs" ai/skills
    ) >"$fixture_dir/out" 2>&1 || _ld_rc=$?
    echo "$_ld_rc"
}
land_batch() { land batch/2026-01-01 acme/repo main "${1:-feat: a releasing batch title}"; }
# expect WANT GOT MESSAGE
expect() { [ "$2" = "$1" ] || fail "$3 (exit $2, want $1): $(cat "$fixture_dir/out")"; }

echo "==> batch PR: every commit with a subject that fits its own paths passes"
batch
commit 'fix: change a skill' ai/skills/x.md
commit 'docs: explain it' docs/x.md
expect 0 "$(land_batch)" "a releasing title over commits that each fit should pass"

echo "==> batch PR: the title is judged too, in case the batch is squashed"
expect 1 "$(land_batch 'chore: batch')" "right commits must not excuse a non-releasing batch title"
grep -q 'This is a batch PR and its commits are fine' "$fixture_dir/out" || fail "the title failure does not say the commits are fine"
batch
commit 'docs: explain it' docs/x.md
expect 0 "$(land_batch 'docs: batch')" "a batch that changes nothing guarded needs no releasing title"

echo "==> batch PR: one non-releasing commit over guarded content fails, whatever the title"
batch
commit 'feat: a releasing neighbour' ai/skills/x.md
commit 'chore: hide a skill change' ai/skills/hidden.md
expect 1 "$(land_batch 'feat!: everything')" "a releasing title or neighbour must not cover for another commit"
grep -q 'chore: hide a skill change' "$fixture_dir/out" || fail "the failing commit is not named"
grep -q 'ai/skills/hidden.md' "$fixture_dir/out" || fail "the failing path is not named"
! grep -q 'a releasing neighbour' "$fixture_dir/out" || fail "a commit that passes was reported"
land_body='BREAKING CHANGE: only in the PR body'
expect 1 "$(land_batch)" "the PR body never lands, so its footer must not count"
unset land_body

echo "==> batch PR: a commit's own breaking-change footer counts, and only its own"
batch
commit $'refactor: drop a skill\n\nBREAKING CHANGE: it is gone' ai/skills/x.md
expect 0 "$(land_batch)" "a commit's own footer is releasing"
commit 'chore: another skill change' ai/skills/x.md
expect 1 "$(land_batch)" "one commit's footer must not cover for the next"
batch
commit $'chore: tidy\n\nThis is no BREAKING CHANGE for anyone.' ai/skills/x.md
expect 1 "$(land_batch)" "prose that mentions the words is not a footer"

echo "==> batch PR: only a whole conventional subject can release"
for message in \
    'feat: x' 'fix(scope): x' 'fix(a b/c): x' 'feat!: x' 'refactor(api)!: x' \
    $'docs(x): y\n\nBREAKING-CHANGE: z'; do
    batch
    commit "$message" ai/skills/x.md
    expect 0 "$(land_batch)" "a releasing commit was refused: ${message}"
done
for message in \
    'Revert "feat!: drop v1"' 'fix(scope: x' 'fix:x' 'fix(a)b: x' 'feat(: x' 'feat(): x' \
    'wip y!: x' 'this is a note!: hi' 'Fix: x' 'fix : x' 'fix: ' 'chore: x' \
    'BREAKING CHANGE: x' $'no header\n\nBREAKING CHANGE: x' \
    $'chore: x\n\nBREAKING CHANGE:x'; do
    batch
    commit "$message" ai/skills/x.md
    expect 1 "$(land_batch)" "a commit without a complete releasing header passed: ${message}"
done

echo "==> batch PR: a file name that is not valid UTF-8 cannot hide the next one"
# The commit is built from Git objects in a separate index and never checked out,
# because some file systems refuse such a name. The name sorts before the guarded
# path, and the defect shows only in a UTF-8 locale.
locales="$(locale -a 2>/dev/null || true)"
utf8_locale="$(grep -iEm1 '^(C|en_US)\.utf-?8$' <<<"$locales" || true)"
if [ -n "$utf8_locale" ]; then
    blob="$(g rev-parse main:docs/x.md)"
    (
        export GIT_INDEX_FILE="$fixture_dir/odd-name.index"
        g read-tree main
        g update-index --add --cacheinfo "100644,${blob},a/"$'\xc3' \
            --cacheinfo "100644,${blob},ai/skills/y.md"
        g write-tree
    ) >"$fixture_dir/odd-name.tree"
    land_head="$(g commit-tree "$(cat "$fixture_dir/odd-name.tree")" -p main -m 'chore: two files')"
    expect 1 "$(LC_ALL="$utf8_locale" land_batch)" "an incomplete UTF-8 name swallowed the guarded path after it"
    unset land_head
else
    echo "SKIP: no UTF-8 locale here, so the invalid file name case did not run"
fi

echo "==> batch PR: a submodule counts even where .gitmodules ignores it"
batch
printf '[submodule "sub"]\n\tpath = ai/skills/sub\n\turl = ./sub\n\tignore = all\n' >"$repo/.gitmodules"
g add .gitmodules
g update-index --add --cacheinfo "160000,$(g rev-parse main),ai/skills/sub"
g commit -q -m 'fix: add a submodule'
g update-index --cacheinfo "160000,$(g rev-parse main~1),ai/skills/sub"
g commit -q -m 'chore: move the submodule'
expect 1 "$(land_batch)" "a submodule update under a guarded path was not seen"

echo "==> batch PR: names git would quote, and moves out of a prefix, still count"
batch
commit 'chore: accented name' 'ai/skills/é "q".md'
expect 1 "$(land_batch)" "a quoted path must still match its prefix"
batch
g mv ai/skills/x.md docs/moved.md
g commit -q -m 'chore: move a skill away'
expect 1 "$(land_batch)" "moving content out of a guarded path changes that path"

echo "==> batch PR: a clean catch-up from the default branch is not judged"
batch
commit 'fix: change a skill' ai/skills/new.md
g checkout -q main
g tag before-catch-up
commit 'chore: already on the default branch' ai/skills/x.md
g checkout -q batch/2026-01-01
g merge -q --no-edit main
expect 0 "$(land_batch)" "a clean catch-up must pass"

echo "==> batch PR: a merge commit with content of its own is an error"
printf 'smuggled\n' >"$repo/ai/skills/smuggled.md"
g add ai/skills/smuggled.md
g commit -q --amend --no-edit
expect 2 "$(land_batch)" "content only a merge commit holds must fail closed"
grep -q 'cannot be attributed' "$fixture_dir/out" || fail "the merge commit refusal gave the wrong reason"
g checkout -q -B main before-catch-up

echo "==> batch PR: an unreadable or incomplete commit list is an error"
batch
expect 2 "$(land_batch)" "an empty commit list must fail closed"
commit 'fix: change a skill' ai/skills/x.md
land_base=no-such-ref
expect 2 "$(land_batch)" "an unresolvable base must fail closed"
land_base=''
expect 2 "$(land_batch)" "a missing base must fail closed"
unset land_base
# Deep enough to hold the base, so only the shallow check can refuse it.
git clone -q --depth 2 --no-single-branch "file://$repo" "$fixture_dir/shallow"
full_repo="$repo"
repo="$fixture_dir/shallow"
land_base=origin/main
expect 2 "$(land_batch)" "a shallow clone must fail closed"
grep -q 'the clone is shallow' "$fixture_dir/out" || fail "the shallow clone was refused for another reason"
unset land_base
repo="$full_repo"
_n=0
_tip="$(g rev-parse HEAD)"
_tree="$(g rev-parse 'HEAD^{tree}')"
while [ "$_n" -lt 250 ]; do
    _tip="$(g commit-tree "$_tree" -p "$_tip" -m 'fix: filler')"
    _n=$((_n + 1))
done
g reset -q --hard "$_tip"
expect 2 "$(land_batch)" "251 commits exceed the API limit and must fail closed"
g reset -q --hard HEAD~1
expect 0 "$(land_batch)" "250 commits are within the limit"

echo "==> squash-merged PRs are judged by their title, whatever their commits say"
batch
commit 'chore: a skill change' ai/skills/x.md
for landing in \
    'feat/lane acme/repo main' \
    'feat/lane acme/repo batch/2026-01-01' \
    'batch/2026-01-01 acme/repo batch/other' \
    'batch/2026-01-01 fork/repo main' \
    'batch acme/repo main' \
    'my-batch/x acme/repo main'; do
    # shellcheck disable=SC2086 # three space-free fields by construction
    expect 0 "$(land $landing 'fix: a releasing title')" "a releasing title should pass for: $landing"
    # shellcheck disable=SC2086
    expect 1 "$(land $landing 'chore: a quiet title')" "a non-releasing title should fail for: $landing"
done
expect 1 "$(land batch/a/b acme/repo main 'fix: a releasing title')" "batch/** covers nested names"

echo "==> a lane title is held to the batch commit rule, an ordinary PR's is not"
for title in 'Revert "feat!: x"' 'fix(scope: x' 'fix:x'; do
    expect 1 "$(land feat/lane acme/repo batch/2026-01-01 "$title")" "a lane title that would fail its batch passed: ${title}"
    expect 0 "$(land feat/lane acme/repo main "$title")" "a title into the default branch is judged as it always was: ${title}"
done
land_body='BREAKING CHANGE: only in the PR body'
expect 1 "$(land feat/lane acme/repo batch/2026-01-01 'chore: x')" "a lane PR's body is not its landing subject"
expect 0 "$(land feat/lane acme/repo main 'chore: x')" "the body note still counts for the default branch"
unset land_body
batch
commit 'chore: explain it' docs/x.md
expect 0 "$(land feat/lane acme/repo batch/2026-01-01 'fix:x')" "a lane that changes nothing guarded needs no releasing title"
batch
g mv ai/skills/x.md docs/moved.md
g commit -q -m 'chore: move a skill away'
expect 1 "$(land feat/lane acme/repo batch/2026-01-01 'chore: move a skill away')" "a lane moving guarded content away would fail its batch later"
expect 0 "$(land feat/lane acme/repo main 'chore: move a skill away')" "the default branch still reads a move by its new name"

echo "==> partial landing metadata is an error, never a fallback to the title"
expect 2 "$(land batch/2026-01-01 '' main 'fix: x')" "a missing head repository must fail closed"
expect 2 "$(land '' acme/repo main 'fix: x')" "a missing head ref must fail closed"
land_default=''
expect 2 "$(land_batch)" "a missing default branch must fail closed"
unset land_default

echo "==> the workflow runs for both bases and passes what the script decides from"
# Generated repos without release_content_paths have the script but no workflow.
if [ -f "$workflow" ]; then
    grep -Fq "branches: [main, 'batch/**']" "$workflow" ||
        fail "release-content-guard.yml must run for PRs into main and batch/**"
    for wiring in \
        'PR_HEAD_REF: ${{ github.event.pull_request.head.ref }}' \
        'PR_HEAD_REPO: ${{ github.event.pull_request.head.repo.full_name }}' \
        'PR_BASE_REF: ${{ github.event.pull_request.base.ref }}' \
        'PR_BASE_REPO: ${{ github.event.pull_request.base.repo.full_name }}' \
        'DEFAULT_BRANCH: ${{ github.event.repository.default_branch }}' \
        'fetch-depth: 0'; do
        grep -Fq "$wiring" "$workflow" || fail "release-content-guard.yml lost: $wiring"
    done
fi

echo "release-title guard: all cases passed"
