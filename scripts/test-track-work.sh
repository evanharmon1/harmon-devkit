#!/usr/bin/env bash
# test-track-work.sh — unit-test the track-work skill's checks and lifecycle
# helpers. Fully
# offline: issue bodies come from fixtures via $ISSUE_BODY_DIR, and the few
# cases that must exercise the live `gh` path use a PATH-stubbed `gh`.
#
# The checks are shipped inside the skill (ai/skills/universal/track-work/assets)
# so consumers vendor them with the skill, but harmon-devkit's own CI runs them
# on every PR via `task guard:closing-keywords` — these tests are what keep that
# guard honest. Run via `task test:track-work`.
set -euo pipefail
cd "$(dirname "$0")/.."

closing="./ai/skills/universal/track-work/assets/check-closing-keywords.sh"
rot="./ai/skills/universal/track-work/assets/check-issue-rot.sh"
metadata="$PWD/ai/skills/universal/track-work/assets/check-issue-metadata.sh"
guidance="$PWD/ai/skills/universal/track-work/assets/discover-label-guidance.sh"
tick="$PWD/ai/skills/universal/track-work/assets/tick-criteria.sh"
completed_tick="$PWD/ai/skills/universal/track-work/assets/tick-completed-criteria.sh"
status_sh="./ai/skills/universal/track-work/assets/set-issue-status.sh"
repo="evanharmon1/harmon-devkit"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}

echo "==> fix run owners capture verified provenance at startup"
python3 - <<'PY_ESCAPE_STARTUP'
from pathlib import Path

skills = Path("ai/skills/universal")
missing = []
for skill, start, kickoff in [
    ("orchestrate", "## Lane briefs", "node assets/provision-lane.mjs"),
    ("orchestrate", "Where integrate §6 requires a fresh run", "--run-id <fresh-id>"),
    ("implement", "1. **Reserve.**", 'node "$support_dir/run-record.mjs" lock acquire'),
]:
    text = (skills / skill / "SKILL.md").read_text()
    begin = text.index(start)
    before = " ".join(text[begin:text.index(kickoff, begin)].split())
    if "`track-work` § Escaped defects" not in before or "compatibility" not in before:
        missing.append(f"{skill} compatibility before {kickoff}")
    if skill == "implement" and not all(term in before for term in (
        "Before creating or updating a fix run", "recording is unavailable and no run exists",
        "inline procedure with the PR body disclosure", "Never discard an existing run",
    )):
        missing.append("solo record compatibility and disclosed recordless fallback")
for skill, start, end, owner in [
    ("orchestrate", "The command composes `run-record.mjs lane-init`", "`--policy` is the complete", "slate owner"),
    ("orchestrate", "Where integrate §6 requires a fresh run", "**Keep the session's live slate.", "slate owner"),
    ("implement", "solo-init --session", "2. **Walk to the stage.", "solo lock owner"),
]:
    text = (skills / skill / "SKILL.md").read_text()
    begin = text.index(start)
    section = " ".join(text[begin:text.index(end, begin)].split())
    if owner not in section or "`track-work` § Escaped defects" not in section:
        missing.append(f"{skill} after {start}")
    if skill == "orchestrate" and "only after successful activation" not in section:
        missing.append(f"activation before attribution after {start}")
guide = (skills / "track-work/SKILL.md").read_text().split("### Escaped defects", 1)[1].split("\n### ", 1)[0]
preflight = " ".join(guide.split("When a fix run opens", 1)[0].split())
if not all(term in preflight for term in ("Before kickoff", "one governing", "read and write", "escaped_defects",
                                          "merge base", "stop and escalate", "before changing", "candidate")):
    missing.append("governing record package compatibility and refusal")
if not all(term in " ".join(guide.split()) for term in ("only after successful activation", "including a successful retry",
                                                       "leave `run.json` unchanged")):
    missing.append("activation retry before attribution")
recipe = 'dev-flow-stats.mjs --repo "$repo" --trusted-actor-id "$actor" --record-dir "$runs" --repo-root "$policy_root"'
if recipe not in guide or ".devflow.toml" not in guide:
    missing.append("retained archive policy checkout")
if not all(term in guide for term in ("single actor", "repeat `--trusted-actor-id`", "--trusted-actors-file", "mixed-policy")):
    missing.append("actor scope and mixed-policy coverage")
if missing:
    raise SystemExit("TEST FAIL: missing escape guidance for " + ", ".join(missing))
PY_ESCAPE_STARTUP

# Keep checker calls and receipt-path references confined to the test fixtures.
python3 - scripts/test-track-work.sh <<'PY_RECEIPT_ISOLATION'
import re
import sys
from pathlib import Path

checker = r'\$(?:\{(?:standalone_)?metadata\}|(?:standalone_)?metadata\b)'
wrapped_checker = re.compile(r'(?<![\w-])isolated_metadata\s+"' + checker + '"')
receipt_path = 'track-work' + '/receipts'
fixture_receipts = re.compile(r'"\$metadata_repo"?/\.git/' + receipt_path)
common_dir_flag = '--git' + '-common-dir'
fixture_lookup = 'if ! common_dir="$(git rev-parse --path-format=absolute ' + common_dir_flag + ')" ||'

for number, line in enumerate(Path(sys.argv[1]).read_text().splitlines(), 1):
    if re.search(checker, wrapped_checker.sub('', line)):
        sys.exit(f'TEST FAIL: line {number}: invoke the metadata checker through isolated_metadata')
    if receipt_path in fixture_receipts.sub('', line) or (
        common_dir_flag in line and line.strip() != fixture_lookup
    ):
        sys.exit(f'TEST FAIL: line {number}: receipt paths must stay in test fixtures')
PY_RECEIPT_ISOLATION

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fixtures="$tmp/issues"
mkdir -p "$fixtures"

# 5 — open acceptance criteria. 6 — everything ticked. 7 — alternate list
# markers, one still open. 8 — no task list at all.
printf '## Acceptance\n\n- [ ] first thing\n- [x] second thing\n' >"$fixtures/evanharmon1_harmon-devkit__5.md"
printf '## Acceptance\n\n- [x] first thing\n- [X] second thing\n' >"$fixtures/evanharmon1_harmon-devkit__6.md"
printf '* [x] done\n+ [ ] not done\n' >"$fixtures/evanharmon1_harmon-devkit__7.md"
printf 'Just prose, no checkboxes.\n' >"$fixtures/evanharmon1_harmon-devkit__8.md"

# run_closing BODY [REPO] -> echoes the exit code. Every case gets an explicit
# ISSUE_BODY_DIR and an empty GH_REPO so an ambient value cannot decide a test.
run_closing() {
    _rc=0
    printf '%s' "$1" |
        env ISSUE_BODY_DIR="$fixtures" GH_REPO="" "$closing" --repo "${2:-$repo}" >/dev/null 2>&1 || _rc=$?
    echo "$_rc"
}

# run_rot BODY -> echoes the exit code.
run_rot() {
    _rc=0
    printf '%s' "$1" | "$rot" >/dev/null 2>&1 || _rc=$?
    echo "$_rc"
}

# run_rot_repo BODY -> echoes the exit code with this checkout supplying the
# exact-path vocabulary.
run_rot_repo() {
    _rc=0
    printf '%s' "$1" | "$rot" --repo-root . >/dev/null 2>&1 || _rc=$?
    echo "$_rc"
}

echo "==> a body with no closing keyword passes"
[ "$(run_closing 'Refs #5 — tracked, not closed.')" = 0 ] || fail "Refs should not trip the guard"

echo "==> an empty body passes"
[ "$(run_closing '')" = 0 ] || fail "empty body should pass"

echo "==> closing an issue with open acceptance criteria fails"
[ "$(run_closing 'Closes #5')" = 1 ] || fail "unchecked boxes should fail"

echo "==> closing a fully ticked issue passes"
[ "$(run_closing 'Closes #6')" = 0 ] || fail "fully ticked issue should pass"

echo "==> closing an issue with no task list at all passes"
[ "$(run_closing 'Closes #8')" = 0 ] || fail "issue without checkboxes should pass"

echo "==> '*' and '+' task-list markers are counted too"
[ "$(run_closing 'Closes #7')" = 1 ] || fail "alternate list markers should be counted"

echo "==> ordered task-list checkboxes are counted (GFM renders them too)"
printf '## Acceptance\n\n1. [x] done\n2. [ ] not done\n' >"$fixtures/evanharmon1_harmon-devkit__9.md"
[ "$(run_closing 'Closes #9')" = 1 ] || fail "ordered '1. [ ]' items should be counted"
printf '## Acceptance\n\n1) [ ] not done\n' >"$fixtures/evanharmon1_harmon-devkit__10.md"
[ "$(run_closing 'Closes #10')" = 1 ] || fail "ordered '1) [ ]' items should be counted"

echo "==> task-list spacing variants all count as unchecked"
# GFM renders every one of these as a checkbox; a formatter can introduce the
# wider gaps on its own, and each would otherwise slip past the guard.
i=11
for item in '-  [ ] two spaces' '*   [ ] three spaces' '1.  [ ] ordered, two spaces' '  - [ ] indented'; do
    printf '## Acceptance\n\n%s\n' "$item" >"$fixtures/evanharmon1_harmon-devkit__${i}.md"
    [ "$(run_closing "Closes #${i}")" = 1 ] || fail "'$item' should count as an unchecked item"
    i=$((i + 1))
done

echo "==> blockquoted task-list items are counted"
# A checklist carried over from another issue arrives as `> - [ ] …` and holds
# exactly the same unfinished work.
printf '## Carried over\n\n> - [ ] still unfinished\n' >"$fixtures/evanharmon1_harmon-devkit__21.md"
[ "$(run_closing 'Closes #21')" = 1 ] || fail "a blockquoted unchecked item should be counted"
printf '## Nested\n\n> > 1. [ ] still unfinished\n' >"$fixtures/evanharmon1_harmon-devkit__22.md"
[ "$(run_closing 'Closes #22')" = 1 ] || fail "a nested blockquoted item should be counted"

echo "==> a checked box is not counted, whatever the spacing"
printf '## Acceptance\n\n-  [x] done\n1.  [X] also done\n' >"$fixtures/evanharmon1_harmon-devkit__20.md"
[ "$(run_closing 'Closes #20')" = 0 ] || fail "checked boxes should not block a close"

echo "==> every closing keyword and inflection is recognised"
for kw in close closes closed fix fixes fixed resolve resolves resolved; do
    [ "$(run_closing "${kw} #5")" = 1 ] || fail "'${kw}' should be treated as a closing keyword"
    upper="$(printf '%s' "$kw" | tr '[:lower:]' '[:upper:]')"
    [ "$(run_closing "${upper} #5")" = 1 ] || fail "'${upper}' should match case-insensitively"
done

echo "==> a word merely ending in a keyword is not a closing keyword"
[ "$(run_closing 'This prefixes #5 with context.')" = 0 ] || fail "'prefixes' must not match 'fixes'"
[ "$(run_closing 'The subcloses #5 marker.')" = 0 ] || fail "'subcloses' must not match 'closes'"

echo "==> 'Closes:' with a colon separator is recognised"
[ "$(run_closing 'Closes: #5')" = 1 ] || fail "colon separator should still close"

echo "==> the full issue URL form resolves to the same issue"
[ "$(run_closing "Fixes https://github.com/${repo}/issues/5")" = 1 ] || fail "URL form should resolve"

echo "==> a cross-repo closing keyword fails even when the issue is fully ticked"
printf '## Acceptance\n\n- [x] all done\n' >"$fixtures/evanharmon1_harmon-init__6.md"
[ "$(run_closing 'closes evanharmon1/harmon-init#6')" = 1 ] || fail "cross-repo close should fail"

echo "==> the same cross-repo issue passes when referenced without a keyword"
[ "$(run_closing 'Refs evanharmon1/harmon-init#6')" = 0 ] || fail "cross-repo Refs should pass"

echo "==> a closing keyword inside a code fence still fails (fail-closed by design)"
[ "$(run_closing 'Example:

```
Closes #5
```
')" = 1 ] || fail "code-fenced closing keyword should still fail"

echo "==> an unreadable issue fails as unverified (2), not as clean"
[ "$(run_closing 'Closes #404')" = 2 ] || fail "missing issue should exit 2"

echo "==> a bare #N resolves against GH_REPO when --repo is absent"
_rc=0
printf 'Closes #5' | env ISSUE_BODY_DIR="$fixtures" GH_REPO="$repo" "$closing" >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "GH_REPO should supply the default repo (got $_rc)"

echo "==> --body-env reads the body without it touching a command line"
_rc=0
env ISSUE_BODY_DIR="$fixtures" GH_REPO="" PR_BODY='Closes #5' \
    "$closing" --repo "$repo" --body-env PR_BODY >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "--body-env should read PR_BODY (got $_rc)"

echo "==> --body-env on an unset variable is an empty body, not an error"
_rc=0
env -u PR_BODY ISSUE_BODY_DIR="$fixtures" GH_REPO="" \
    "$closing" --repo "$repo" --body-env PR_BODY >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "an unset body variable should pass (got $_rc)"

echo "==> a closing keyword in the PR TITLE fails, even with a clean body"
# Squash-merge makes the title the commit subject, which closes issues on main.
_rc=0
env ISSUE_BODY_DIR="$fixtures" GH_REPO="" PR_TITLE='fix: cleanup, closes #5' PR_BODY='Nothing to see.' \
    "$closing" --repo "$repo" --body-env PR_BODY --title-env PR_TITLE >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "a closing keyword in the title should fail (got $_rc)"

echo "==> a title violation is reported as the title, not as a body line"
out="$(env ISSUE_BODY_DIR="$fixtures" GH_REPO="" PR_TITLE='fix: cleanup, closes #5' PR_BODY='Nothing to see.' \
    "$closing" --repo "$repo" --body-env PR_BODY --title-env PR_TITLE 2>&1 || true)"
grep -q 'PR title' <<<"$out" || fail "the violation should be located in the PR title"

echo "==> body line numbers stay correct when a title is also scanned"
out="$(env ISSUE_BODY_DIR="$fixtures" GH_REPO="" PR_TITLE='fix: a clean title' PR_BODY='line one
line two
Closes #5' "$closing" --repo "$repo" --body-env PR_BODY --title-env PR_TITLE 2>&1 || true)"
grep -q 'body line 3' <<<"$out" || fail "body line numbers should exclude the title line"

echo "==> a clean title and a clean body pass together"
_rc=0
env ISSUE_BODY_DIR="$fixtures" GH_REPO="" PR_TITLE='feat: add a thing' PR_BODY='Refs #5' \
    "$closing" --repo "$repo" --body-env PR_BODY --title-env PR_TITLE >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "a clean title and body should pass (got $_rc)"

echo "==> an empty title and body pass together"
_rc=0
env ISSUE_BODY_DIR="$fixtures" GH_REPO="" PR_TITLE='' PR_BODY='' \
    "$closing" --repo "$repo" --body-env PR_BODY --title-env PR_TITLE >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "empty title and body should pass (got $_rc)"

echo "==> a closing keyword in a COMMIT MESSAGE fails, with a clean title and body"
# Commit messages reach main under rebase/merge, and under squash too when the
# repo's squash_merge_commit_message is COMMIT_MESSAGES (as this repo's is).
printf 'fix: tidy up\n\nCloses #5\n' >"$tmp/commits.txt"
_rc=0
env ISSUE_BODY_DIR="$fixtures" GH_REPO="" PR_TITLE='feat: clean title' PR_BODY='Clean body.' \
    "$closing" --repo "$repo" --title-env PR_TITLE --body-env PR_BODY \
    --commits-file "$tmp/commits.txt" >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "a closing keyword in a commit message should fail (got $_rc)"

echo "==> a commit violation is located as a commit message, not a body line"
out="$(env ISSUE_BODY_DIR="$fixtures" GH_REPO="" PR_TITLE='feat: clean' PR_BODY='Clean.' \
    "$closing" --repo "$repo" --title-env PR_TITLE --body-env PR_BODY \
    --commits-file "$tmp/commits.txt" 2>&1 || true)"
grep -q 'commit message line 3' <<<"$out" || fail "commit hits should report their own line numbers"

echo "==> an empty --commits-file value means no commits were supplied"
_rc=0
env ISSUE_BODY_DIR="$fixtures" GH_REPO="" PR_TITLE='feat: clean' PR_BODY='Refs #5' \
    "$closing" --repo "$repo" --title-env PR_TITLE --body-env PR_BODY \
    --commits-file "" >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "an empty --commits-file should be a no-op (got $_rc)"

echo "==> a missing --commits-file path is a usage error, not a silent skip"
_rc=0
env ISSUE_BODY_DIR="$fixtures" GH_REPO="" \
    "$closing" --repo "$repo" --commits-file "$tmp/nope.txt" </dev/null >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "a nonexistent commits file should exit 2 (got $_rc)"

echo "==> clean commits alongside a clean title and body pass"
printf 'feat: add a thing\n\nRefs #5\n' >"$tmp/clean-commits.txt"
_rc=0
env ISSUE_BODY_DIR="$fixtures" GH_REPO="" PR_TITLE='feat: add a thing' PR_BODY='Refs #5' \
    "$closing" --repo "$repo" --title-env PR_TITLE --body-env PR_BODY \
    --commits-file "$tmp/clean-commits.txt" >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "clean commits should pass (got $_rc)"

echo "==> the same issue referenced twice is reported once"
out="$(printf 'Closes #5 and closes #5 again' |
    env ISSUE_BODY_DIR="$fixtures" GH_REPO="" "$closing" --repo "$repo" 2>&1 || true)"
[ "$(printf '%s\n' "$out" | grep -c 'still has')" = 1 ] || fail "duplicate references should be deduped"

# --- the live `gh` path, with a stubbed binary -------------------------------
stub="$tmp/bin"
mkdir -p "$stub"
cat >"$stub/gh" <<'STUB'
#!/bin/sh
# `issue view` rejects a pull-request number; `pr view` accepts it.
case "$1 $2" in
"issue view") exit 1 ;;
"pr view") exit 0 ;;
"repo view") echo "evanharmon1/harmon-devkit" ;;
*) exit 1 ;;
esac
STUB
chmod +x "$stub/gh"

echo "==> a closing keyword pointing at a pull request is skipped, not failed"
_rc=0
printf 'Closes #42' | env PATH="$stub:$PATH" GH_REPO="" "$closing" --repo "$repo" >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "a PR number carries no backlog and should be skipped (got $_rc)"

echo "==> the default repo falls back to \`gh repo view\` when nothing else supplies it"
_rc=0
printf 'Closes #5' |
    env PATH="$stub:$PATH" GH_REPO="" ISSUE_BODY_DIR="$fixtures" "$closing" >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "gh repo view should supply the default repo (got $_rc)"

# --- check-issue-rot.sh ------------------------------------------------------

echo "==> a draft with nothing perishable passes"
[ "$(run_rot 'The guard must reject a skipped verification.')" = 0 ] || fail "clean draft should pass"

echo "==> a file:line citation with no Verify section fails"
[ "$(run_rot 'The check in scripts/foo.sh:42 returns 0 on failure.')" = 1 ] || fail "file:line without Verify should fail"

echo "==> a bare repository path with no Verify section fails"
for path in 'scripts/foo.sh' 'README.md' 'bin/deploy' 'Dockerfile' '.gitignore'; do
    [ "$(run_rot "The defect is in $path.")" = 1 ] ||
        fail "bare path '$path' without Verify should fail"
done

echo "==> a product name with a dotted suffix is not guessed to be a path"
[ "$(run_rot 'Node.js remains supported by the generated project.')" = 0 ] ||
    fail "Node.js should remain ordinary prose without repository evidence"

echo "==> exact checkout paths survive punctuation, earlier URLs, and link fragments"
for prose in 'Update DESIGN.md.' \
    'See https://example.com first, then update DESIGN.md.' \
    'Review [DESIGN.md](https://example.com) before changing it.' \
    'Review [the design](DESIGN.md#goals) before changing it.'; do
    [ "$(run_rot_repo "$prose")" = 1 ] ||
        fail "the exact DESIGN.md path should require Verify: $prose"
done

echo "==> an extensionless file citation counts as perishable"
for cite in 'Dockerfile:12 installs curl.' 'Makefile:8 is wrong.' 'See CODEOWNERS:3 for the owner.'; do
    [ "$(run_rot "$cite")" = 1 ] || fail "'$cite' should be flagged as perishable"
done

echo "==> a bare word before a number is not mistaken for a file citation"
for benign in 'The build runs at 10:30 every day.' 'Serve it on localhost:3000 to check.' 'See section 4:2 of the RFC.'; do
    [ "$(run_rot "$benign")" = 0 ] || fail "'$benign' should not be flagged"
done

echo "==> a host or IP with a port is not a file citation"
# `.com:443` and `1.1:8080` are indistinguishable from `file.ext:line` by shape,
# so a citation now needs a real file cue.
for host in 'See https://example.com:443 for docs.' 'Reach it at 192.168.1.1:8080 now.' 'Check example.com:443 please.' 'The registry is ghcr.io:443 for pulls.'; do
    [ "$(run_rot "$host")" = 0 ] || fail "'$host' should not be flagged as a citation"
done

echo "==> a repository file URL is not a bare local path citation"
for url in 'See https://github.com/org/repo/blob/main/README.md for docs.' \
    'See https://github.com/org/repo/blob/main/scripts/foo.sh:42 for docs.'; do
    [ "$(run_rot "$url")" = 0 ] || fail "'$url' should not be flagged as a local path"
done

echo "==> real citations still register after the host-and-port fix"
for cite in 'scripts/foo.sh:42 is wrong.' 'The value in config.yml:8 is stale.' 'See template/x.yml.jinja:119 for it.' 'a/b/weird.xyz:3 is off.'; do
    [ "$(run_rot "$cite")" = 1 ] || fail "'$cite' should still be flagged"
done

echo "==> citations with unlisted extensions and dotfiles are caught"
# The host exclusion must not become an allowlist of known extensions — that
# silently drops every real citation the list forgot.
for cite in 'component.vue:12 is wrong.' 'Info.plist:8 is wrong.' 'See .gitignore:3 for it.' 'The .env:4 line is stale.' 'Chart.lock:7 drifted.'; do
    [ "$(run_rot "$cite")" = 1 ] || fail "'$cite' should be flagged"
done

echo "==> an unrecognised internet suffix is still not a citation"
[ "$(run_rot 'Use my.site:8080 to reach it.')" = 0 ] || fail "'my.site:8080' should not be flagged"

echo "==> a temporal claim with no Verify section fails"
for phrase in 'Currently it exits 0.' 'Today it exits 0.' 'As of the last run it exits 0.' \
    'Observed 2026-08-17, it exits 0.' 'Right now it exits 0.' \
    'The current behavior drops data.' 'On 2026-08-17 this failed.'; do
    [ "$(run_rot "$phrase")" = 1 ] || fail "'$phrase' should be flagged as perishable"
done

echo "==> an extensionless exact checkout path with a line locator is perishable"
rot_build_repo="$tmp/rot-build"
mkdir -p "$rot_build_repo"
git -C "$rot_build_repo" init -q
: >"$rot_build_repo/BUILD"
_rc=0
printf 'The defect is in BUILD:12.' | "$rot" --repo-root "$rot_build_repo" >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "'BUILD:12' should be flagged against a checkout tracking BUILD (got $_rc)"

echo "==> the same citation passes once a Verify section covers it"
[ "$(run_rot 'scripts/foo.sh:42 returns 0 on failure.

## Verify

```sh
task test:hygiene
```
')" = 0 ] || fail "Verify section should clear the draft"

echo "==> an EMPTY Verify heading does not clear the draft"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

')" = 1 ] || fail "a Verify heading with nothing under it should still fail"

echo "==> an EMPTY tilde-fenced Verify section does not clear the draft either"
# Both fence delimiter spellings are in the authoring profile, so bare tilde
# delimiters must be as non-substantive as bare backtick ones.
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

~~~

~~~
')" = 1 ] || fail "an empty tilde fence under Verify should still fail"

echo "==> an unfilled <placeholder> under Verify does not count as a command"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

```sh
<command that re-checks it, and what its output means>
```
')" = 1 ] || fail "the unfilled skeleton should still fail"

echo "==> Issue Forms' '_No response_' under Verify does not count as a command"
# An optional Issue Forms field left blank renders exactly this, under an h3
# label — the shape every issue filed from .github/ISSUE_TEMPLATE arrives in.
[ "$(run_rot '### Summary

scripts/foo.sh:42 is stale.

### Verify

_No response_
')" = 1 ] || fail "an unfilled Issue Forms Verify field should still fail"

echo "==> other stand-ins for nothing do not count either"
for filler in 'N/A' 'TBD' 'TODO' 'None'; do
    [ "$(run_rot "scripts/foo.sh:42 is stale.

## Verify

${filler}
")" = 1 ] || fail "'${filler}' under Verify should not count as a command"
done

echo "==> a Verify section followed immediately by another heading fails"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

## Notes

Some prose.
')" = 1 ] || fail "an empty Verify before another heading should fail"

echo "==> prose under Verify counts — it need not be a code fence"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

Run `task test:hygiene`; a TEST FAIL means it is still live.
')" = 0 ] || fail "prose under Verify should count"

echo "==> a heading that merely starts with Verify is not a Verify section"
for heading in '## Verify later' '## Verify-notes' '## Verifying the fix'; do
    [ "$(run_rot "scripts/foo.sh:42 is stale.

${heading}

some prose that is not a command
")" = 1 ] || fail "'${heading}' should not satisfy the Verify requirement"
done

echo "==> 'Verification' and closing hashes are accepted spellings"
for heading in '## Verification' '## Verify ##' '##   Verify'; do
    [ "$(run_rot "scripts/foo.sh:42 is stale.

${heading}

task test:hygiene
")" = 0 ] || fail "'${heading}' should count as a Verify section"
done

echo "==> a hash glued to the heading text is heading text, not a closing sequence"
# CommonMark only strips closing hashes preceded by whitespace, so GitHub
# renders '## Verify#' as the heading 'Verify#' — which is not a Verify section.
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify#

task test:hygiene
')" = 1 ] || fail "'## Verify#' must not satisfy the Verify requirement"

echo "==> an indented heading is outside the profile — indeterminate, not guessed"
# An indented ATX heading renders as a heading, but its structural role is
# container-dependent (a list item can scope it), so canonical headings are
# pinned to column 0 and anything indented is refused.
[ "$(run_rot 'scripts/foo.sh:42 is stale.

   ## Verify

   task test:hygiene
')" = 2 ] || fail "an indented Verify heading should be indeterminate (exit 2)"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

  ## Notes

prose
')" = 2 ] || fail "an indented section heading should be indeterminate (exit 2)"

echo "==> a Verify section at any heading level counts"
[ "$(run_rot 'scripts/foo.sh:42 is wrong.

### Verify

Run the test.
')" = 0 ] || fail "### Verify should count"

echo "==> a word merely containing a temporal phrase is not flagged"
[ "$(run_rot 'The representation is stable.')" = 0 ] || fail "'representation' must not match 'present'"

echo "==> usage errors exit 2"
_rc=0
"$rot" "$tmp/does-not-exist.md" >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "a missing draft file should exit 2 (got $_rc)"
_rc=0
"$rot" a b >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "extra arguments should exit 2 (got $_rc)"
_rc=0
printf 'x' | "$closing" --repo >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "--repo without a value should exit 2 (got $_rc)"

echo "==> a shell comment inside a fenced code block does not end the Verify section (backtick fence)"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

```sh
# check the thing
grep -n x foo.sh
```
')" = 0 ] || fail "a shell comment inside a backtick fence should not terminate the Verify section"

echo "==> a shell comment inside a tilde-fenced code block does not end the Verify section"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

~~~
# check the thing
grep -n x foo.sh
~~~
')" = 0 ] || fail "a shell comment inside a tilde fence should not terminate the Verify section"

echo "==> an indented fence delimiter is outside the profile — indeterminate, not guessed"
# CommonMark gives an indented delimiter a container-dependent meaning, so the
# profile pins fence delimiters to column 0 and the guard reports it cannot
# decide rather than guessing which container holds the fence.
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

   ```sh
   # check the thing
   grep -n x foo.sh
   ```
')" = 2 ] || fail "an indented fence delimiter should be indeterminate (exit 2)"

echo "==> a heading-like line inside a fenced script block is content, not a terminator"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

```sh
### Section
echo "starting"
```
')" = 0 ] || fail "an ATX-heading-like line inside a fence must not end the section"

echo "==> a real heading after a fenced Verify block still terminates the section (heading not swallowed)"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

```sh
```
## Notes

Some prose.
')" = 1 ] || fail "a real heading after the closing fence should still end the section"

echo "==> a real heading after a fenced Verify block with a command still terminates the section"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

```sh
# check the thing
grep -n x foo.sh
```

## Notes

Some prose.
')" = 0 ] || fail "a real heading after the closing fence should end the section but the command should count"

echo "==> a Verify-heading-like line inside a fenced block does not reset the parser"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

```sh
## Verify
echo "still captured"
```
')" = 0 ] || fail "a Verify heading inside a fenced block must not reset parser state"

echo "==> a four-backtick fence is not closed by a three-backtick line inside it"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

````sh
# the command
```
echo "three backticks inside, not a closer"
````
')" = 0 ] || fail "a shorter run of the same char must not close a longer fence"

echo "==> a four-backtick fence is closed by a four-backtick closer"
[ "$(run_rot 'scripts/foo.sh:42 is stale.

## Verify

````sh
# the command
echo "three backticks inside"
```
````
')" = 0 ] || fail "a matching-length closer should close the fence"

# The checker writes receipts relative to its working directory, even when
# --repo-root points elsewhere. Check the fixture before running the writer.
isolated_metadata() (
    cd "$metadata_repo" || exit 125
    if ! common_dir="$(git rev-parse --path-format=absolute --git-common-dir)" ||
        [ "$common_dir" != "$metadata_git_dir" ]; then
        echo "TEST FAIL: metadata checker must use the fixture Git directory" >&2
        exit 125
    fi
    "$@"
)

# --- check-issue-metadata.sh ------------------------------------------------

metadata_repo="$tmp/metadata-repo"
metadata_stub="$tmp/metadata-bin"
metadata_fallback="$tmp/metadata-fallback"
metadata_other="$tmp/metadata-other"
mkdir -p "$metadata_repo"
mkdir -p "$metadata_stub" "$metadata_fallback" "$metadata_other"
git -C "$metadata_repo" init -q
metadata_git_dir="$(cd "$metadata_repo/.git" && pwd -P)"
git -C "$metadata_repo" remote add personal https://github.com/testowner/testrepo.git
git -C "$metadata_repo" remote add organization git@github.com:testorg/testrepo.git
: >"$metadata_repo/component.vue"
git -C "$metadata_fallback" init -q
git -C "$metadata_fallback" remote add origin https://github.com/fallback/repo.git
git -C "$metadata_other" init -q
git -C "$metadata_other" remote add origin https://github.com/other/repo.git
cat >"$metadata_stub/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${METADATA_GH_LOG:-}" ]; then printf '%s\n' "$*" >>"$METADATA_GH_LOG"; fi
if [ -n "${METADATA_GH_HOST_LOG:-}" ]; then
    printf '%s|%s\n' "${GH_HOST-<unset>}" "$*" >>"$METADATA_GH_HOST_LOG"
fi
case "${1:-} ${2:-}" in
"api repos/"*"/contents/")
    [ "${METADATA_ROOT_FAIL:-0}" = 0 ] || exit 1
    printf '%s\n' "${METADATA_ROOT_CONTENTS:-[]}"
    ;;
"api repos/"*"/contents/label-registry.json")
    [ "${3:-}" = -H ] && [ "${4:-}" = 'Accept: application/vnd.github.raw+json' ] || exit 97
    if [ "${METADATA_REMOTE_FAIL:-0}" != 0 ]; then
        echo 'gh: Forbidden (HTTP 403)' >&2
        exit 1
    elif [ -n "${METADATA_REMOTE_MANIFEST:-}" ]; then
        cat "$METADATA_REMOTE_MANIFEST"
    else
        echo 'gh: Not Found (HTTP 404)' >&2
        exit 1
    fi
    ;;
"api repos/testowner/testrepo" | "api repos/fallback/repo") printf '%s\n' User ;;
"api repos/testorg/testrepo") printf '%s\n' Organization ;;
"api graphql")
    [ "${METADATA_FIELDS_FAIL:-0}" = 0 ] || exit 1
    if [[ "$*" == *'issueFields(first:'* ]]; then
        if [ -n "${METADATA_FIELDS:-}" ]; then
            printf '%s\n' "$METADATA_FIELDS"
        else
            printf '%s\n' '[{"id":"F_impact","name":"Impact","options":[{"id":"OI_medium","name":"medium"}]},{"id":"F_risk","name":"Risk","options":[{"id":"OR_low","name":"low"}]},{"id":"F_complexity","name":"Complexity","options":[{"id":"OC_s","name":"s"}]}]'
        fi
    elif [[ "$*" == *'issueFieldValues(first:'* ]]; then
        printf '%s\n' '{"id":"I_99","fields":{}}'
    elif [[ "$*" == *'issueType { name }'* ]]; then
        printf '%s\n' 'set:Task'
    else
        exit 97
    fi
    ;;
"issue view") printf '%s\n' feature area:fixture layer:none domain:fixture ai-generated ;;
"api orgs/testorg/issue-types") printf '%s\n' Task Bug Feature Research ;;
"label list")
    [ "${METADATA_LABELS_FAIL:-0}" = 0 ] || exit 1
    if [ "${METADATA_GH_LABELS+x}" = x ]; then
        printf '%s\n' "$METADATA_GH_LABELS"
    else
        printf '%s\n' enhancement feature area:fixture layer:none domain:fixture ai-generated needs-triage 'Rigor:deep' type:fix impact:medium impact:high risk:low complexity:s tier:economy
    fi
    ;;
*) exit 97 ;;
esac
STUB
chmod +x "$metadata_stub/gh"
PATH="$metadata_stub:$PATH"
export PATH
cp agent-registry.json "$metadata_repo/agent-registry.json"
jq '.families |= map(
      if (.family == "area" or .family == "layer" or .family == "domain") then
        .values |= map(select(.value != "none"))
        | .values += [{"value":"none","description":"Fixture explicit absence"}]
      else . end
      | if .family == "area" then
        .values += [{"value":"fixture","description":"Fixture-only area"}]
      elif .family == "domain" then
        .values += [{"value":"fixture","description":"Fixture-only domain"}]
      elif .family == "concern" then
        .values += [{"value":"trusted-review","description":"Fixture trusted concern",
                     "writers":["trusted-human"]}]
      else . end
    )' label-registry.json >"$metadata_repo/label-registry.json"
cp "$metadata_repo/label-registry.json" "$metadata_other/label-registry.json"

valid_body="$tmp/metadata-valid.md"
cat >"$valid_body" <<'BODY'
## Problem

Make issue metadata deterministic before creation.

## Acceptance criteria

- [ ] [CI] The metadata checker accepts this draft

## Provenance

Authored for an offline contract test.
BODY

perishable_body="$tmp/metadata-perishable.md"
cat >"$perishable_body" <<'BODY'
## Problem

scripts/example.sh:12 currently returns the wrong result.

## Acceptance criteria

- [ ] [CI] The regression is covered
BODY

verified_body="$tmp/metadata-verified.md"
cat >"$verified_body" <<'BODY'
## Problem

scripts/example.sh:12 currently returns the wrong result.

## Acceptance criteria

- [ ] [CI] The regression is covered

## Verify

Run `task test:track-work`; a failure means the violation remains.
BODY

run_metadata() {
    _rc=0
    _metadata_args=()
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --title ] && [ "${METADATA_RAW_TITLE:-0}" != 1 ]; then
            _metadata_args+=(--title "(tests): $2")
            shift 2
        else
            _metadata_args+=("$1")
            shift
        fi
    done
    isolated_metadata "$metadata" "${_metadata_args[@]}" >"$tmp/metadata.out" 2>&1 || _rc=$?
    echo "$_rc"
}

run_personal() {
    _title="$1"
    _body="$2"
    shift 2
    run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
        --owner-type personal --title "$_title" --body-file "$_body" \
        --agent-authored --label feature --label area:fixture \
        --label layer:none --label domain:fixture --label ai-generated \
        --label impact:medium --label risk:low --label complexity:s "$@"
}

run_organization() {
    _title="$1"
    _body="$2"
    shift 2
    PATH="$metadata_stub:$PATH" run_metadata --repo testorg/testrepo --repo-root "$metadata_repo" \
        --owner-type organization --issue-type Task --title "$_title" \
        --body-file "$_body" --agent-authored --label area:fixture \
        --label layer:none --label domain:fixture --label ai-generated \
        --impact medium --risk low --complexity s "$@"
}

echo "==> metadata: a complete personal-account draft passes from the target root manifest"
if [ "$(run_personal 'Validate issue metadata before creation' "$valid_body")" != 0 ]; then
    # Re-run with the checker's debug dump so a CI-only failure carries the
    # vocabulary and toolchain it was judged against.
    CHECK_ISSUE_METADATA_DEBUG=1 run_personal 'Validate issue metadata before creation' \
        "$valid_body" >/dev/null
    fail "valid personal draft should pass: $(cat "$tmp/metadata.out")"
fi

# The implementer record (harmon-devkit#1269). The checkout carries the
# harmon-init manifest shape that provisions the four implementer families from
# the agent registry, so the shared interpreter must accept them too.
metadata_model="$tmp/metadata-model"
mkdir -p "$metadata_model"
git -C "$metadata_model" init -q
git -C "$metadata_model" remote add personal https://github.com/testowner/testrepo.git
git -C "$metadata_model" remote add organization git@github.com:testorg/testrepo.git
cp agent-registry.json "$metadata_model/agent-registry.json"
jq '.families |= map(select(.family != "model-family" and .family != "model"
      and .family != "model-version" and .family != "model-effort"))
    | .families += [("model-family", "model", "model-version", "model-effort") as $f | {
      family: $f, prefix: $f,
      purpose: "Implementer record: \($f).", axis: "model",
      source: "agent-registry", registry_set: $f, writers: ["agent"],
      writer_note: "the implementing agent, as a record of fact",
      readers: "humans, saved views — never read to select a model",
      lifecycle: "durable", lifecycle_note: "kept; replaced by the next implementer",
      trust_note: "a record of fact, never a routing input",
      exclusive: true, provision: true, placeholder: "<\($f)>", color: "C2E0C6",
      values: []}]' "$metadata_repo/label-registry.json" >"$metadata_model/label-registry.json"
model_live_labels="$(printf '%s\n' enhancement feature area:fixture layer:none domain:fixture \
    ai-generated needs-triage impact:medium risk:low complexity:s \
    model-family:claude model-family:gpt model-family:deepseek model:opus model:sol model:flash \
    model-version:5.5 model-version:6.1 model-version:4 model-effort:medium model-effort:high)"
run_model_personal() {
    METADATA_GH_LABELS="$model_live_labels" run_metadata --repo testowner/testrepo \
        --repo-root "$metadata_model" --owner-type personal \
        --title 'Record the implementing model' --body-file "$valid_body" \
        --agent-authored --label feature --label area:fixture --label layer:none \
        --label domain:fixture --label ai-generated --label impact:medium \
        --label risk:low --label complexity:s "$@"
}
run_model_organization() {
    METADATA_GH_LABELS="$model_live_labels" run_metadata --repo testorg/testrepo \
        --repo-root "$metadata_model" --owner-type organization --issue-type Task \
        --title 'Record the implementing model' --body-file "$valid_body" \
        --agent-authored --label area:fixture --label layer:none --label domain:fixture \
        --label ai-generated --impact medium --risk low --complexity s "$@"
}
claude_record=(--label model-family:claude --label model:opus --label model-version:5.5 --label model-effort:medium)

echo "==> metadata: a manifest provisioning the implementer families still loads"
[ "$(run_model_personal)" = 0 ] ||
    fail "the implementer families must not invalidate the manifest: $(cat "$tmp/metadata.out")"

echo "==> metadata: personal accounts accept the four implementer labels"
[ "$(run_model_personal "${claude_record[@]}")" = 0 ] ||
    fail "a valid personal implementer record must pass: $(cat "$tmp/metadata.out")"

echo "==> metadata: organizations accept the four implementer issue fields"
[ "$(run_model_organization --model-family gpt --model sol --model-version 6.1 --model-effort high)" = 0 ] ||
    fail "a valid organization implementer record must pass: $(cat "$tmp/metadata.out")"

echo "==> metadata: a second implementer replaces the first, never sits beside it"
[ "$(run_model_personal "${claude_record[@]}" --label model-family:gpt --label model:sol)" = 1 ] ||
    fail "two implementers' values must be refused"
grep -qF 'exactly one model-family:* label (found 2)' "$tmp/metadata.out" ||
    fail "the second implementer refusal must name the family: $(cat "$tmp/metadata.out")"
grep -qF 'exactly one model:* label (found 2)' "$tmp/metadata.out" ||
    fail "the second implementer refusal must name the line: $(cat "$tmp/metadata.out")"

echo "==> metadata: family, line and version come together; the effort is optional"
[ "$(run_model_personal --label model-family:claude --label model:opus --label model-version:5.5)" = 0 ] ||
    fail "a personal record without an effort (an efforts-free harness) must pass: $(cat "$tmp/metadata.out")"
[ "$(run_model_organization --model-family gpt --model sol --model-version 6.1)" = 0 ] ||
    fail "an organization record without an effort must pass: $(cat "$tmp/metadata.out")"
[ "$(run_model_personal --label model-family:claude --label model:opus --label model-effort:medium)" = 1 ] &&
    grep -qF 'exactly one model-version:* label (found 0)' "$tmp/metadata.out" ||
    fail "a personal record without a version must be refused: $(cat "$tmp/metadata.out")"
[ "$(run_model_organization --model-family gpt --model sol)" = 1 ] &&
    grep -qF 'needs all of --model-family, --model and --model-version' "$tmp/metadata.out" ||
    fail "a partial organization record must be refused: $(cat "$tmp/metadata.out")"

echo "==> metadata: implementer values are validated against the agent registry"
[ "$(run_model_personal --label model-family:claude --label model:sol --label model-version:6.1 \
    --label model-effort:medium)" = 1 ] &&
    grep -qF 'model line "sol" is not a line of family "claude"' "$tmp/metadata.out" ||
    fail "a line of another family must be refused: $(cat "$tmp/metadata.out")"
[ "$(run_model_personal --label model-family:deepseek --label model:flash --label model-version:4 \
    --label model-effort:high)" = 0 ] ||
    fail "a retired personal version must remain recordable as fact: $(cat "$tmp/metadata.out")"
[ "$(run_model_organization --model-family deepseek --model flash --model-version 4 \
    --model-effort high)" = 0 ] ||
    fail "a retired organization version must remain recordable as fact: $(cat "$tmp/metadata.out")"
[ "$(run_model_organization --model-family gpt --model sol --model-version 9.9 --model-effort high)" = 1 ] &&
    grep -qF 'model version "9.9"' "$tmp/metadata.out" ||
    fail "an unknown organization version must be refused: $(cat "$tmp/metadata.out")"
[ "$(run_model_organization --model-family gpt --model sol --model-version 6.1 --model-effort turbo)" = 1 ] &&
    grep -qF 'effort "turbo" is not on the registry effort_ladder' "$tmp/metadata.out" ||
    fail "an effort off the ladder must be refused: $(cat "$tmp/metadata.out")"

echo "==> metadata: each owner type uses its own implementer surface"
[ "$(run_model_organization "${claude_record[@]}")" = 1 ] &&
    grep -qF 'pass --model-family instead of' "$tmp/metadata.out" ||
    fail "organization implementer labels must point at the field flags: $(cat "$tmp/metadata.out")"
[ "$(run_model_personal --model-family gpt --model sol --model-version 6.1 --model-effort high)" = 1 ] &&
    grep -qF 'not field flags' "$tmp/metadata.out" ||
    fail "personal implementer field flags must be refused: $(cat "$tmp/metadata.out")"

echo "==> metadata: an unprovisioned implementer label is refused"
[ "$(run_model_personal --label model-family:claude --label model:sonnet --label model-version:5.5 \
    --label model-effort:medium)" = 1 ] &&
    grep -qF "implementer label 'model:sonnet' is not provisioned" "$tmp/metadata.out" ||
    fail "an unprovisioned implementer label must be refused: $(cat "$tmp/metadata.out")"

echo "==> metadata: host-qualified targets bind every direct gh read to their host"
metadata_host="$tmp/metadata-host"
mkdir -p "$metadata_host"
git -C "$metadata_host" init -q
git -C "$metadata_host" remote add personal https://ghe.example.com/testowner/testrepo.git
git -C "$metadata_host" remote add organization git@ghe.example.com:testorg/testrepo.git
cp "$metadata_repo/label-registry.json" "$metadata_host/label-registry.json"
: >"$tmp/metadata-host-gh.log"
for owner_kind in personal organization; do
    host_args=(--work-type-label feature)
    host_owner=testowner
    if [ "$owner_kind" = organization ]; then
        host_args=(--issue-type Task)
        host_owner=testorg
    fi
    [ "$(METADATA_GH_LOG="$tmp/metadata-host-gh.log" run_metadata \
        --repo "ghe.example.com/$host_owner/testrepo" --repo-root "$metadata_host" \
        --owner-type "$owner_kind" --title 'Bind enterprise metadata reads' \
        --body-file "$valid_body" --human-authored "${host_args[@]}")" = 0 ] ||
        fail "host-qualified $owner_kind preflight must pass: $(cat "$tmp/metadata.out")"
done
# Remote discovery exercises both the raw manifest read and the authorized
# root listing that proves a missing manifest's absence.
for manifest_kind in present absent; do
    remote_manifest=""
    [ "$manifest_kind" != present ] || remote_manifest="$metadata_host/label-registry.json"
    axis_contract="$(METADATA_GH_LOG="$tmp/metadata-host-gh.log" \
        METADATA_REMOTE_MANIFEST="$remote_manifest" isolated_metadata "$metadata" \
        --required-axes --repo ghe.example.com/testowner/testrepo)" ||
        fail "host-qualified remote discovery must handle $manifest_kind manifests"
    jq -e '.axes | length > 0' <<<"$axis_contract" >/dev/null ||
        fail "host-qualified discovery must emit axes"
done
awk '
    $1 == "api" {
        if ($2 !~ /^(repos\/(testowner|testorg)\/testrepo|orgs\/testorg\/issue-types)/ ||
            $(NF-1) != "--hostname" || $NF != "ghe.example.com") exit 1
        next
    }
    $1 == "label" && $2 == "list" {
        if ($3 != "--repo" || $4 !~ /^ghe\.example\.com\/(testowner|testorg)\/testrepo$/) exit 1
        next
    }
    { exit 1 }
' "$tmp/metadata-host-gh.log" || fail "every enterprise gh read must carry its host"
for expected_read in 'api repos/testowner/testrepo ' 'api orgs/testorg/issue-types ' \
    'api repos/testowner/testrepo/contents/label-registry.json ' \
    'api repos/testowner/testrepo/contents/ ' 'label list --repo ghe.example.com/'; do
    grep -qF "$expected_read" "$tmp/metadata-host-gh.log" ||
        fail "enterprise regression did not exercise $expected_read"
done

echo "==> metadata: bare targets preserve gh arguments without --hostname"
: >"$tmp/metadata-bare-gh.log"
[ "$(METADATA_GH_LOG="$tmp/metadata-bare-gh.log" run_personal \
    'Preserve bare metadata reads' "$valid_body")" = 0 ] ||
    fail "bare agent preflight must still pass"
METADATA_GH_LOG="$tmp/metadata-bare-gh.log" \
    isolated_metadata "$metadata" --required-axes --repo testowner/testrepo >/dev/null ||
    fail "bare remote axis discovery must still pass"
if grep -q -- '--hostname' "$tmp/metadata-bare-gh.log"; then
    fail "bare targets must not gain --hostname"
fi
grep -qx 'api repos/testowner/testrepo --jq .owner.type' "$tmp/metadata-bare-gh.log" ||
    fail "bare owner lookup arguments must remain unchanged"
grep -qx 'label list --repo testowner/testrepo --limit 1000 --json name -q .\[\].name' \
    "$tmp/metadata-bare-gh.log" || fail "bare label arguments must remain unchanged"

echo "==> metadata: qualified agent classification inherits its host with a bare repo"
: >"$tmp/metadata-classification-host.log"
for owner_kind in personal organization; do
    host_owner=testowner
    host_args=(--work-type-label feature --label impact:medium --label risk:low --label complexity:s)
    if [ "$owner_kind" = organization ]; then
        host_owner=testorg
        host_args=(--issue-type Task --impact medium --risk low --complexity s)
    fi
    [ "$(GH_HOST=ambient.example.com METADATA_GH_HOST_LOG="$tmp/metadata-classification-host.log" \
        run_metadata --repo "ghe.example.com/$host_owner/testrepo" --repo-root "$metadata_host" \
        --owner-type "$owner_kind" --title 'Bind enterprise agent classification' \
        --body-file "$valid_body" --agent-authored --label area:fixture \
        --label layer:none --label domain:fixture --label ai-generated "${host_args[@]}")" = 0 ] ||
        fail "qualified $owner_kind agent preflight must pass: $(cat "$tmp/metadata.out")"
    grep -qxF "ghe.example.com|api repos/$host_owner/testrepo -q .owner.type" \
        "$tmp/metadata-classification-host.log" || fail "classification helper must use bare repo on explicit host"
    grep -qxF "ghe.example.com|label list --repo $host_owner/testrepo --limit 1000 --json name -q .[].name" \
        "$tmp/metadata-classification-host.log" || fail "delegated label reads must inherit the explicit host"
done
grep -q '^ghe.example.com|api graphql ' "$tmp/metadata-classification-host.log" ||
    fail "organization classification GraphQL must inherit the explicit host"
# Direct calls remain independently host-qualified, without changing the
# operator environment that the classification child temporarily overrides.
grep -qxF 'ambient.example.com|api repos/testowner/testrepo --jq .owner.type --hostname ghe.example.com' \
    "$tmp/metadata-classification-host.log" || fail "GH_HOST override must be scoped to the helper"

echo "==> metadata: bare agent classification leaves unset or inherited GH_HOST untouched"
for ambient_host in '<unset>' ambient.example.com; do
    : >"$tmp/metadata-classification-bare.log"
    _rc="$(
        if [ "$ambient_host" = '<unset>' ]; then
            unset GH_HOST
        else
            export GH_HOST="$ambient_host"
        fi
        METADATA_GH_HOST_LOG="$tmp/metadata-classification-bare.log" \
            run_personal 'Preserve classification host environment' "$valid_body"
    )"
    [ "$_rc" = 0 ] || fail "bare agent preflight must preserve $ambient_host: $(cat "$tmp/metadata.out")"
    grep -qxF "$ambient_host|api repos/testowner/testrepo -q .owner.type" \
        "$tmp/metadata-classification-bare.log" || fail "bare classification helper must preserve $ambient_host"
    awk -F '|' -v expected="$ambient_host" '$1 != expected { exit 1 }' \
        "$tmp/metadata-classification-bare.log" || fail "bare target must not assign GH_HOST"
done

echo "==> metadata: checkout binding compares host across plain, ported and trailing-slash remotes"
for remote_url in 'https://ghe.example.com/testowner/testrepo.git' \
    'https://user@ghe.example.com/testowner/testrepo.git' \
    'http://ghe.example.com/testowner/testrepo.git' \
    'git@ghe.example.com:testowner/testrepo.git' \
    'ssh://git@ghe.example.com/testowner/testrepo.git' \
    'ssh://git@ghe.example.com:2222/testowner/testrepo.git' \
    'https://ghe.example.com:8443/testowner/testrepo.git' \
    'https://ghe.example.com/testowner/testrepo.git/' \
    'https://ghe.example.com/testowner/testrepo/'; do
    git -C "$metadata_host" remote set-url personal "$remote_url"
    isolated_metadata "$metadata" --required-axes --repo ghe.example.com/testowner/testrepo \
        --repo-root "$metadata_host" >/dev/null || fail "enterprise remote must bind: $remote_url"
    for target in testowner/testrepo github.com/testowner/testrepo other.example.com/testowner/testrepo; do
        for mode in discovery filing; do
            _rc=0
            : >"$tmp/metadata-mismatch-gh.log"
            if [ "$mode" = discovery ]; then
                METADATA_GH_LOG="$tmp/metadata-mismatch-gh.log" isolated_metadata "$metadata" \
                    --required-axes --repo "$target" --repo-root "$metadata_host" \
                    >"$tmp/metadata.out" 2>&1 || _rc=$?
            else
                _rc="$(METADATA_GH_LOG="$tmp/metadata-mismatch-gh.log" run_metadata \
                    --repo "$target" --repo-root "$metadata_host" --owner-type personal \
                    --title 'Refuse mismatched host' --body-file "$valid_body" --human-authored)"
            fi
            [ "$_rc" = 2 ] || fail "$mode must refuse host mismatch for $target ($remote_url)"
            grep -q 'no GitHub remote matching' "$tmp/metadata.out" || fail "host mismatch must name binding refusal"
            [ ! -s "$tmp/metadata-mismatch-gh.log" ] || fail "host mismatch must refuse before gh reads"
        done
    done
done
for remote_url in 'https://github.com/testowner/testrepo.git' \
    'http://github.com/testowner/testrepo.git' 'git@github.com:testowner/testrepo.git' \
    'ssh://git@github.com/testowner/testrepo.git' \
    'ssh://git@ssh.github.com:443/testowner/testrepo.git' \
    'ssh://git@ssh.github.com/testowner/testrepo.git' \
    'ssh://git@SSH.GITHUB.COM/testowner/testrepo.git'; do
    git -C "$metadata_host" remote set-url personal "$remote_url"
    for target in testowner/testrepo github.com/testowner/testrepo; do
        isolated_metadata "$metadata" --required-axes --repo "$target" --repo-root "$metadata_host" \
            >/dev/null || fail "GitHub remote alias must bind: $remote_url ($target)"
    done
done

echo "==> metadata: both modes reject malformed repository shapes with usage status"
for target in owner /owner/repo owner/repo/ /owner/repo/ host//owner/repo host/owner/repo/extra 'host/owner/re po'; do
    for mode in discovery filing; do
        _rc=0
        if [ "$mode" = discovery ]; then
            isolated_metadata "$metadata" --required-axes --repo "$target" >"$tmp/metadata.out" 2>&1 || _rc=$?
        else
            _rc="$(run_metadata --repo "$target" --repo-root "$metadata_repo" \
                --owner-type personal --title 'Refuse malformed target' --body-file "$valid_body" --human-authored)"
        fi
        [ "$_rc" = 2 ] || fail "$mode must refuse malformed repository $target"
        grep -qF '[HOST/]OWNER/REPO' "$tmp/metadata.out" || fail "usage refusal must document optional host"
    done
done

echo "==> metadata: required prefixes include custom axes and honor subset manifests"
cp "$metadata_repo/label-registry.json" "$tmp/metadata-registry-axes.json"
jq '.families += [(.families[] | select(.family == "area") |
    .family = "delivery-target" | .prefix = "surface" |
    .values = [{"value":"api","description":"Fixture delivery target"},
               {"value":"none","description":"Fixture explicit absence"}])]' \
    "$tmp/metadata-registry-axes.json" >"$metadata_repo/label-registry.json"
[ "$(run_personal 'Require custom classification' "$valid_body")" = 1 ] ||
    fail "custom exclusive classification prefix must be required"
grep -q 'surface missing' "$tmp/metadata.out" || fail "refusal must name the custom prefix"
[ "$(run_personal 'Supply custom classification' "$valid_body" --label surface:api)" = 0 ] ||
    fail "custom prefix must satisfy completeness: $(cat "$tmp/metadata.out")"
[ "$(run_personal 'Record custom absence' "$valid_body" --label surface:none)" = 0 ] ||
    fail "custom explicit none must satisfy completeness"
[ "$(run_personal 'Reject custom conflict' "$valid_body" --label surface:api --label surface:none)" = 1 ] ||
    fail "custom exclusive axis must reject multiple values"
[ "$(run_personal 'Reject custom attestation' "$valid_body" --inapplicable surface)" = 1 ] ||
    fail "custom prefix with none must require its persisted label"
jq '(.families[] | select(.family == "delivery-target").values) |= map(select(.value != "none"))' \
    "$metadata_repo/label-registry.json" >"$tmp/metadata-custom-no-none.json"
cp "$tmp/metadata-custom-no-none.json" "$metadata_repo/label-registry.json"
[ "$(run_personal 'Record unavailable custom absence' "$valid_body" --inapplicable surface)" = 0 ] ||
    fail "custom prefix missing none must allow the validated filing fallback"
jq '.families |= map(select(.family != "layer" and .family != "domain"))' \
    "$tmp/metadata-registry-axes.json" >"$metadata_repo/label-registry.json"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Use subset classification' --body-file "$valid_body" \
    --agent-authored --label feature --label area:fixture --label ai-generated \
    --label impact:medium --label risk:low --label complexity:s)" = 0 ] ||
    fail "a subset manifest must not require absent canonical axes: $(cat "$tmp/metadata.out")"
# Nonexclusive and retired families are not completeness axes.
jq '.families += [(.families[] | select(.family == "area") |
    .family = "optional-axis" | .prefix = "optional" | .exclusive = false),
    (.families[] | select(.family == "area") |
    .family = "retired-axis" | .prefix = "retired" | .retired = true | .provision = false)]' \
    "$tmp/metadata-registry-axes.json" >"$metadata_repo/label-registry.json"
[ "$(run_personal 'Ignore optional and retired axes' "$valid_body")" = 0 ] ||
    fail "optional and retired classification families must not be required"
cp "$tmp/metadata-registry-axes.json" "$metadata_repo/label-registry.json"

echo "==> metadata: required-axes mode is the authoring and delegation contract"
metadata_axes="$tmp/metadata-required-axes"
mkdir -p "$metadata_axes/nested"
git -C "$metadata_axes" init -q
git -C "$metadata_axes" remote add origin https://github.com/testowner/testrepo.git
cp "$metadata_repo/agent-registry.json" "$metadata_axes/agent-registry.json"
jq '.families += [(.families[] | select(.family == "area") |
    .family = "delivery-target" | .prefix = "surface" |
    .values = [{"value":"api","description":"Fixture delivery target"},
               {"value":"none","description":"Fixture explicit absence"}])]' \
    "$tmp/metadata-registry-axes.json" >"$metadata_axes/label-registry.json"
: >"$tmp/required-axes-gh.log"
axis_contract="$(METADATA_GH_LOG="$tmp/required-axes-gh.log" isolated_metadata "$metadata" \
    --required-axes --repo testowner/testrepo --repo-root "$metadata_axes/nested")" ||
    fail "required axes must be readable from a custom manifest"
[ ! -s "$tmp/required-axes-gh.log" ] || fail "required-axes must make no GitHub reads or writes"
jq -e '.source == "manifest" and
    ([.axes[].axis] == ["area", "domain", "layer", "surface"]) and
    all(.axes[]; .agent_writable_value == true and .agent_writable_none == true) and
    (.axes[] | select(.axis == "surface").family) == "delivery-target"' \
    <<<"$axis_contract" >/dev/null || fail "custom axis contract must retain families and writer availability"
# Remote proposal mode shares the exact local required-axis contract.
local_axis_contract="$axis_contract"
: >"$tmp/remote-axes-gh.log"
remote_axis_contract="$(METADATA_REMOTE_MANIFEST="$metadata_axes/label-registry.json" \
    METADATA_GH_LOG="$tmp/remote-axes-gh.log" isolated_metadata "$metadata" --required-axes --repo testowner/testrepo)" ||
    fail "remote manifest must supply required axes without a checkout"
[ "$(jq -S . <<<"$remote_axis_contract")" = "$(jq -S . <<<"$local_axis_contract")" ] ||
    fail "remote and local modes must derive identical axes from the same manifest"
grep -qF 'api repos/testowner/testrepo/contents/label-registry.json -H Accept: application/vnd.github.raw+json' \
    "$tmp/remote-axes-gh.log" || fail "remote mode must read the default-branch manifest as raw content"
remote_axis_contract="$(isolated_metadata "$metadata" --required-axes --repo testowner/testrepo)" ||
    fail "missing remote manifest must retain the canonical fallback"
jq -e '.source == "canonical-fallback" and [.axes[].axis] == ["area", "layer", "domain"] and
    all(.axes[]; .agent_writable_value == null and .agent_writable_none == null)' \
    <<<"$remote_axis_contract" >/dev/null || fail "missing remote manifest must match canonical local fallback"
for root_case in denied present; do
    _rc=0
    if [ "$root_case" = denied ]; then
        METADATA_ROOT_FAIL=1 isolated_metadata "$metadata" --required-axes --repo testowner/testrepo \
            >"$tmp/remote-axes.out" 2>&1 || _rc=$?
    else
        METADATA_ROOT_CONTENTS='[{"name":"label-registry.json"}]' isolated_metadata "$metadata" \
            --required-axes --repo testowner/testrepo >"$tmp/remote-axes.out" 2>&1 || _rc=$?
    fi
    [ "$_rc" = 2 ] || fail "contents 404 with $root_case root listing must fail closed"
    grep -q 'remote label-registry.json is unreadable' "$tmp/remote-axes.out" ||
        fail "contents 404 must require authorized proof of absence ($root_case)"
done
_rc=0
METADATA_ROOT_CONTENTS="$(jq -cn '[range(1000) | {name: ("fixture-" + tostring)}]')" \
    isolated_metadata "$metadata" --required-axes --repo testowner/testrepo >"$tmp/remote-axes.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "contents 404 with 1000 root entries must fail closed"
grep -q 'remote label-registry.json is unreadable.*listing may be truncated' "$tmp/remote-axes.out" ||
    fail "1000-entry root refusal must explain possible truncation"
printf '{invalid json\n' >"$tmp/remote-invalid-manifest.json"
_rc=0
METADATA_REMOTE_MANIFEST="$tmp/remote-invalid-manifest.json" isolated_metadata "$metadata" \
    --required-axes --repo testowner/testrepo >"$tmp/remote-axes.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "invalid remote manifest must fail closed"
_rc=0
METADATA_REMOTE_FAIL=1 isolated_metadata "$metadata" --required-axes --repo testowner/testrepo \
    >"$tmp/remote-axes.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "unreadable remote manifest must fail closed"
grep -q 'remote label-registry.json is unreadable' "$tmp/remote-axes.out" ||
    fail "unreadable remote manifest must not fall back"

_rc=0
isolated_metadata "$metadata" --required-axes --repo another/repository --repo-root "$metadata_axes" \
    >"$tmp/required-axes.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "required-axes must refuse a checkout bound to another repository"
grep -q 'no GitHub remote matching --repo another/repository' "$tmp/required-axes.out" ||
    fail "mode repository mismatch must explain the required remote binding"
axes_draft=(--repo testowner/testrepo --repo-root "$metadata_axes"
    --owner-type personal --title 'Consume the required axis contract' --body-file "$valid_body"
    --agent-authored --label feature --label ai-generated
    --label impact:medium --label risk:low --label complexity:s)
reported_axes="$(jq -r '.axes[].axis' <<<"$axis_contract")"
reported_labels=()
while IFS= read -r axis; do
    reported_labels+=(--label "$axis:none")
done <<<"$reported_axes"
[ "$(run_metadata "${axes_draft[@]}" "${reported_labels[@]}")" = 0 ] ||
    fail "exactly the mode's reported axes must pass enforcement: $(cat "$tmp/metadata.out")"
while IFS= read -r missing; do
    remaining_labels=()
    while IFS= read -r axis; do
        [ "$axis" = "$missing" ] || remaining_labels+=(--label "$axis:none")
    done <<<"$reported_axes"
    [ "$(run_metadata "${axes_draft[@]}" "${remaining_labels[@]}")" = 1 ] ||
        fail "enforcement must refuse missing reported axis $missing"
    grep -q "$missing missing" "$tmp/metadata.out" || fail "refusal must name reported axis $missing"
done <<<"$reported_axes"

# A required classification prefix is unique across ALL active families.
cp "$metadata_axes/label-registry.json" "$tmp/metadata-axes-unambiguous.json"
for sibling_kind in classification open-concern nonexclusive; do
    jq --arg kind "$sibling_kind" '.families += [(.families[] | select(.family == "area") |
        .family = "area-sibling" | .values = [{"value":"sibling","description":"Sibling"}] |
        if $kind == "open-concern" then
            .axis = "concern" | .exclusive = false | .open_values = true | .placeholder = "area:<value>"
        elif $kind == "nonexclusive" then .exclusive = false
        else . end)]' \
        "$tmp/metadata-axes-unambiguous.json" >"$metadata_axes/label-registry.json"
    _rc=0
    isolated_metadata "$metadata" --required-axes --repo testowner/testrepo --repo-root "$metadata_axes" \
        >"$tmp/required-axes.out" 2>&1 || _rc=$?
    [ "$_rc" = 2 ] || fail "mode must refuse a shared required prefix ($sibling_kind)"
    [ "$(run_metadata "${axes_draft[@]}" "${reported_labels[@]}")" = 2 ] ||
        fail "preflight must refuse a shared required prefix ($sibling_kind)"
    for diagnostic in "$tmp/required-axes.out" "$tmp/metadata.out"; do
        grep -q 'families area and area-sibling share prefix area' "$diagnostic" ||
            fail "ambiguous-axis refusal must name both families and their shared prefix ($sibling_kind)"
    done
done
cp "$tmp/metadata-axes-unambiguous.json" "$metadata_axes/label-registry.json"

jq '.families |= map(select(.family != "layer" and .family != "domain" and .family != "delivery-target"))' \
    "$metadata_axes/label-registry.json" >"$tmp/metadata-axes-subset.json"
cp "$metadata_axes/label-registry.json" "$tmp/metadata-axes-custom.json"
cp "$tmp/metadata-axes-subset.json" "$metadata_axes/label-registry.json"
axis_contract="$(isolated_metadata "$metadata" --required-axes --repo testowner/testrepo --repo-root "$metadata_axes")" ||
    fail "subset axis contract must be readable"
jq -e '[.axes[].axis] == ["area"]' <<<"$axis_contract" >/dev/null || fail "subset mode must require only the provisioned axis"
[ "$(run_metadata "${axes_draft[@]}" --label area:none)" = 0 ] ||
    fail "subset enforcement must agree with the mode"
[ "$(run_metadata "${axes_draft[@]}")" = 1 ] || fail "subset enforcement must refuse its reported axis's absence"

jq '(.families[] | select(.family == "delivery-target").writers) = ["human"]' \
    "$tmp/metadata-axes-custom.json" >"$metadata_axes/label-registry.json"
axis_contract="$(isolated_metadata "$metadata" --required-axes --repo testowner/testrepo --repo-root "$metadata_axes")" ||
    fail "an unavailable writer must be reported, not fail discovery"
jq -e '.axes[] | select(.axis == "surface") |
    .agent_writable_value == false and .agent_writable_none == false' \
    <<<"$axis_contract" >/dev/null || fail "a human-only required family must be reported as unavailable"
jq '(.families[] | select(.family == "delivery-target").values[] |
    select(.value == "none").writers) = ["human"]' \
    "$tmp/metadata-axes-custom.json" >"$metadata_axes/label-registry.json"
axis_contract="$(isolated_metadata "$metadata" --required-axes --repo testowner/testrepo --repo-root "$metadata_axes")" ||
    fail "human-only none must remain discoverable"
jq -e '.axes[] | select(.axis == "surface") |
    .agent_writable_value == true and .agent_writable_none == false' \
    <<<"$axis_contract" >/dev/null || fail "value availability must be distinct from none availability"

# Authoring refuses exactly the active classification families triage cannot govern.
for unsupported in open prefixless reserved; do
    jq --arg kind "$unsupported" '(.families[] | select(.family == "delivery-target")) |=
        (if $kind == "open" then .open_values = true | .placeholder = "surface:<value>"
         elif $kind == "prefixless" then .prefix = null
         else .prefix = "agent" end)' \
        "$tmp/metadata-axes-custom.json" >"$metadata_axes/label-registry.json"
    for mode in local remote preflight; do
        _rc=0
        case "$mode" in
        local) isolated_metadata "$metadata" --required-axes --repo testowner/testrepo --repo-root "$metadata_axes" \
            >"$tmp/unsupported-axis.out" 2>&1 || _rc=$? ;;
        remote) METADATA_REMOTE_MANIFEST="$metadata_axes/label-registry.json" isolated_metadata "$metadata" \
            --required-axes --repo testowner/testrepo >"$tmp/unsupported-axis.out" 2>&1 || _rc=$? ;;
        preflight)
            _rc="$(run_metadata "${axes_draft[@]}" --label area:none --label domain:none --label layer:none)"
            cp "$tmp/metadata.out" "$tmp/unsupported-axis.out"
            ;;
        esac
        [ "$_rc" = 2 ] || fail "$mode must refuse $unsupported active classification family"
        grep -q 'triage cannot govern.*delivery-target' "$tmp/unsupported-axis.out" ||
            fail "$mode refusal must name the ungovernable $unsupported family"
    done
done
jq '(.families[] | select(.family == "delivery-target")) |=
    (.open_values = true | .placeholder = "surface:<value>" | .retired = true | .provision = false)' \
    "$tmp/metadata-axes-custom.json" >"$metadata_axes/label-registry.json"
for mode in local remote; do
    if [ "$mode" = local ]; then
        axis_contract="$(isolated_metadata "$metadata" --required-axes --repo testowner/testrepo --repo-root "$metadata_axes")" ||
            fail "retired open classification must not be refused locally"
    else
        axis_contract="$(METADATA_REMOTE_MANIFEST="$metadata_axes/label-registry.json" isolated_metadata "$metadata" \
            --required-axes --repo testowner/testrepo)" || fail "retired open classification must not be refused remotely"
    fi
    jq -e '[.axes[].axis] == ["area", "domain", "layer"]' <<<"$axis_contract" >/dev/null ||
        fail "retired open classification must not contribute a required axis"
done
[ "$(run_metadata "${axes_draft[@]}" --label area:none --label domain:none --label layer:none)" = 0 ] ||
    fail "retired open classification must not block filing: $(cat "$tmp/metadata.out")"

: >"$tmp/required-axes-gh.log"
axis_contract="$(METADATA_GH_LOG="$tmp/required-axes-gh.log" isolated_metadata "$metadata" \
    --required-axes --repo fallback/repo --repo-root "$metadata_fallback")" ||
    fail "no-manifest mode must return its canonical fallback"
jq -e '.source == "canonical-fallback" and
    ([.axes[].axis] == ["area", "layer", "domain"]) and
    all(.axes[]; .agent_writable_value == null and .agent_writable_none == null)' \
    <<<"$axis_contract" >/dev/null || fail "no-manifest mode must preserve the canonical axis set without inventing live availability"
[ ! -s "$tmp/required-axes-gh.log" ] || fail "canonical mode must not need GitHub"
fallback_axis_labels=()
while IFS= read -r axis; do
    axis_value=fixture
    [ "$axis" != layer ] || axis_value=none
    fallback_axis_labels+=(--label "$axis:$axis_value")
done < <(jq -r '.axes[].axis' <<<"$axis_contract")
[ "$(run_metadata --repo fallback/repo --repo-root "$metadata_fallback" \
    --owner-type personal --title 'Consume fallback axes' --body-file "$valid_body" \
    --agent-authored --work-type-label enhancement --label ai-generated \
    --label impact:medium --label risk:low --label complexity:s "${fallback_axis_labels[@]}")" = 0 ] ||
    fail "canonical mode and enforcement must agree"
printf '{invalid json\n' >"$metadata_axes/label-registry.json"
_rc=0
isolated_metadata "$metadata" --required-axes --repo testowner/testrepo --repo-root "$metadata_axes" \
    >"$tmp/required-axes.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "required-axes must refuse an invalid manifest"
rm "$metadata_axes/label-registry.json"
mkdir "$metadata_axes/label-registry.json"
_rc=0
isolated_metadata "$metadata" --required-axes --repo testowner/testrepo --repo-root "$metadata_axes" \
    >"$tmp/required-axes.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "required-axes must refuse a non-readable manifest path"

echo "==> metadata: a same-prefix concern makes required classification ambiguous"
jq '.families += [(.families[] | select(.family == "area") |
    .family = "area-concern" | .axis = "concern" | .exclusive = false |
    .values = [{"value":"shadow","description":"Same prefix, different family"}])]' \
    "$tmp/metadata-registry-axes.json" >"$metadata_repo/label-registry.json"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Reject a shadow classification value' --body-file "$valid_body" \
    --agent-authored --label feature --label area:shadow --label layer:none \
    --label domain:fixture --label ai-generated --label impact:medium \
    --label risk:low --label complexity:s)" = 2 ] ||
    fail "same-prefix concern must make the required axis ambiguous"
grep -q 'families area and area-concern share prefix area' "$tmp/metadata.out" ||
    fail "same-prefix concern refusal must name both families"
[ "$(run_personal 'Reject a same-prefix concern' "$valid_body" --label area:shadow)" = 2 ] ||
    fail "a real area member cannot resolve a same-prefix family ambiguity: $(cat "$tmp/metadata.out")"
cp "$tmp/metadata-registry-axes.json" "$metadata_repo/label-registry.json"

echo "==> metadata: filing marker must be non-exclusive workflow policy"
for marker_shape in wrong-axis exclusive; do
    jq --arg shape "$marker_shape" '(.families[] | select(.family == "workflow")) |=
        (if $shape == "wrong-axis" then .family = "misplaced-marker" | .axis = "meta"
         else .exclusive = true end)' "$tmp/metadata-registry-axes.json" \
        >"$metadata_repo/label-registry.json"
    [ "$(run_personal 'Refuse malformed filing marker' "$valid_body")" = 1 ] ||
        fail "filing marker must refuse $marker_shape policy"
    if [ "$marker_shape" = wrong-axis ]; then
        grep -q "filing marker 'needs-triage' must have axis workflow (got 'meta')" "$tmp/metadata.out" ||
            fail "marker axis refusal must identify the wrong axis"
    else
        grep -q "filing marker 'needs-triage' must be non-exclusive (got 'true')" "$tmp/metadata.out" ||
            fail "marker exclusivity refusal must identify exclusivity"
    fi
done
# The actual shipped registry needs no marker-policy mutation to pass filing.
cp label-registry.json "$metadata_repo/label-registry.json"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Accept shipped workflow marker' --body-file "$valid_body" \
    --human-authored --work-type-label feature)" = 0 ] ||
    fail "harmon-devkit's shipped filing marker must pass: $(cat "$tmp/metadata.out")"
cp "$tmp/metadata-registry-axes.json" "$metadata_repo/label-registry.json"
[ "$(run_personal 'Reject case-variant duplicate classification' "$valid_body" --label Area:Fixture)" = 1 ] ||
    fail "agent draft must refuse case-variant duplicate label arguments"
grep -q "label 'Area:Fixture' is proposed more than once" "$tmp/metadata.out" ||
    fail "case-variant duplicate refusal must come from the existing duplicate guard"

echo "==> metadata: filing marker requires agent policy even for human content"
jq '(.families[] | select(.family == "workflow").values[] |
    select(.value == "needs-triage").writers) = ["human"]' \
    "$tmp/metadata-registry-axes.json" >"$metadata_repo/label-registry.json"
[ "$(run_personal 'Reserve helper failure marker' "$valid_body")" = 1 ] ||
    fail "complete agent draft must reserve an agent-writable helper-failure marker"
grep -q "filing marker 'needs-triage' is not writable by an agent" "$tmp/metadata.out" ||
    fail "marker refusal must identify agent writer policy"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'File incomplete human draft' --body-file "$valid_body" \
    --human-authored)" = 1 ] || fail "human content must not bypass filing agent permissions"
cp "$tmp/metadata-registry-axes.json" "$metadata_repo/label-registry.json"
echo "==> metadata: declared but unprovisioned filing marker refuses creation"
[ "$(METADATA_GH_LABELS=$'impact:medium\nrisk:low\ncomplexity:s' \
    run_personal 'Reject unprovisioned marker' "$valid_body")" = 1 ] ||
    fail "a manifest declaration must not prove live marker provisioning"
grep -q "filing marker 'needs-triage' is not provisioned" "$tmp/metadata.out" ||
    fail "marker refusal must explain provisioning action"
jq '(.families[] | select(.family == "workflow").values) |= map(select(.value != "needs-triage"))' \
    "$tmp/metadata-registry-axes.json" >"$metadata_repo/label-registry.json"
[ "$(run_personal 'Reject undeclared marker' "$valid_body")" = 1 ] ||
    fail "a live marker must not bypass missing manifest policy"
grep -q "filing marker 'needs-triage' does not exist in the target vocabulary" "$tmp/metadata.out" ||
    fail "marker refusal must name missing manifest declaration"
cp "$tmp/metadata-registry-axes.json" "$metadata_repo/label-registry.json"

echo "==> metadata: possibly truncated label listings are indeterminate"
truncated_labels="$(
    printf '%s\n' needs-triage impact:medium risk:low complexity:s
    for ((label_index = 4; label_index < 1000; label_index++)); do
        printf 'fixture-%s\n' "$label_index"
    done
)"
[ "$(METADATA_GH_LABELS="$truncated_labels" \
    run_personal 'Refuse truncated marker provisioning' "$valid_body")" = 2 ] ||
    fail "1000 labels must be indeterminate even when the marker is visible"
grep -q 'fetch may be truncated' "$tmp/metadata.out" ||
    fail "truncation refusal must explain the incomplete listing"

echo "==> metadata: human-majority drafts require human; collectors require human + umbrella"
cp "$metadata_repo/label-registry.json" "$tmp/metadata-registry-before-human.json"
jq '.families |= map(select(.family != "human-work" and .family != "initiative"))
    | .families += [{"family":"human-work","prefix":null,
    "purpose":"Work primarily completed by a human","axis":"meta",
    "source":"inline","writers":["human","agent"],"readers":"fixture",
    "lifecycle":"durable","exclusive":false,"provision":false,
    "values":[{"value":"human"}]},
    {"family":"initiative","prefix":null,"purpose":"Collector horizon",
    "axis":"meta","source":"inline","writers":["human","agent"],
    "readers":"fixture","lifecycle":"durable","exclusive":true,
    "provision":false,"values":[{"value":"umbrella"}]}]' \
    "$tmp/metadata-registry-before-human.json" >"$metadata_repo/label-registry.json"
human_body="$tmp/metadata-human.md"
cat >"$human_body" <<'BODY'
## Problem

Choose and approve access.

## Acceptance criteria

- [ ] [HUMAN] Approve access
- [x] [HUMAN] Choose account
BODY
[ "$(run_personal 'Approve access' "$human_body")" = 1 ] ||
    fail "human-majority draft without human must fail"
grep -q "requires label 'human'" "$tmp/metadata.out" || fail "human refusal must explain why"
[ "$(run_personal 'Approve access' "$human_body" --label human)" = 0 ] ||
    fail "human-labelled majority draft must pass: $(cat "$tmp/metadata.out")"
agent_body="$tmp/metadata-agent-human.md"
cat >"$agent_body" <<'BODY'
## Problem

Implement a feature with manual verification later.

## Acceptance criteria

- [ ] [CI] Test feature
- [x] [CI] Ship feature
- [ ] [HUMAN] Try by hand
BODY
[ "$(run_personal 'Implement feature' "$agent_body")" = 0 ] ||
    fail "one human box must not require human: $(cat "$tmp/metadata.out")"
for collector_title in '(HUMAN): Complete setup' '(QA): Verify shipped work'; do
    [ "$(METADATA_RAW_TITLE=1 run_personal "$collector_title" "$valid_body" --label human --label umbrella)" = 0 ] ||
        fail "collector human + umbrella must pass: $(cat "$tmp/metadata.out")"
    [ "$(METADATA_RAW_TITLE=1 run_personal "$collector_title" "$valid_body" --label human)" = 1 ] ||
        fail "collector must require umbrella even with CI criteria"
    [ "$(METADATA_RAW_TITLE=1 run_metadata --repo testowner/testrepo \
        --repo-root "$metadata_repo" --owner-type personal --title "$collector_title" \
        --body-file "$valid_body" --human-authored --label human)" = 1 ] ||
        fail "human-authored collector without umbrella must fail"
    grep -q "a collector requires 'umbrella'" "$tmp/metadata.out" ||
        fail "human-authored collector refusal must name the missing umbrella"
    [ "$(METADATA_RAW_TITLE=1 run_metadata --repo testowner/testrepo \
        --repo-root "$metadata_repo" --owner-type personal --title "$collector_title" \
        --body-file "$valid_body" --human-authored --label human --label umbrella)" = 0 ] ||
        fail "human-authored collector with both labels must pass: $(cat "$tmp/metadata.out")"
done
cp "$tmp/metadata-registry-before-human.json" "$metadata_repo/label-registry.json"

echo "==> guidance: Track Work exposes read-only descriptions and family purpose"
guidance_output="$("$guidance" --repo testowner/testrepo --repo-root "$metadata_repo")" ||
    fail "track-work guidance should render from the target manifest"
printf '%s\n' "$guidance_output" |
    jq -se 'any(.[]; . == {record: "guidance", label: "area:fixture", description: "Fixture-only area", family: "area", purpose: "Codebase subsystem the work lives in (solution space); at most one per issue."})' >/dev/null ||
    fail "track-work guidance should expose the shared label description and family purpose"
if printf '%s\n' "$guidance_output" |
    jq -e 'select(.label | test("^(claim|suggest|agent|foreman):"; "i"))' >/dev/null; then
    fail "track-work guidance must not surface execution controls"
fi

echo "==> guidance: Track Work refuses a checkout bound to another repository"
_rc=0
"$guidance" --repo testowner/testrepo --repo-root "$metadata_other" >"$tmp/guidance.out" 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "guidance must reject a mismatched target checkout"
grep -q 'no GitHub remote matching --repo testowner/testrepo' "$tmp/guidance.out" ||
    fail "guidance should name the target-checkout binding failure"

echo "==> metadata: track-work works from a standalone vendored support bundle"
standalone_track_work="$tmp/standalone-track-work"
mkdir -p "$standalone_track_work"
cp -R ai/skills/universal/track-work "$standalone_track_work/track-work"
cp -R ai/skills/universal/label-registry-support \
    "$standalone_track_work/label-registry-support"
cp -R ai/skills/universal/issue-title-support \
    "$standalone_track_work/issue-title-support"
cp -R ai/skills/universal/triage "$standalone_track_work/triage"
standalone_metadata="$standalone_track_work/track-work/assets/check-issue-metadata.sh"
standalone_guidance="$standalone_track_work/track-work/assets/discover-label-guidance.sh"
_rc=0
PATH="$metadata_stub:$PATH" isolated_metadata "$standalone_metadata" \
    --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title '(tests): Validate standalone metadata' \
    --body-file "$valid_body" --agent-authored --label feature \
    --label area:fixture --label layer:none --label domain:fixture \
    --label ai-generated --label impact:medium --label risk:low \
    --label complexity:s >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 0 ] ||
    fail "standalone track-work metadata should pass: $(cat "$tmp/metadata.out")"

standalone_guidance_output="$("$standalone_guidance" --repo testowner/testrepo --repo-root "$metadata_repo")" ||
    fail "standalone track-work guidance should find its vendored support bundle"
printf '%s\n' "$standalone_guidance_output" |
    jq -se 'any(.[]; .label == "area:fixture")' >/dev/null ||
    fail "standalone track-work guidance should render fixture labels"

echo "==> metadata: an organization draft uses native Issue Type and no work-type label"
[ "$(run_organization 'Validate organization issue metadata' "$valid_body")" = 0 ] ||
    fail "valid organization draft should pass: $(cat "$tmp/metadata.out")"

echo "==> metadata: every agent rating is required on both owner types"
for missing in impact risk complexity; do
    personal_ratings=()
    organization_ratings=()
    for rating in impact risk complexity; do
        [ "$rating" != "$missing" ] || continue
        value=low
        [ "$rating" != impact ] || value=medium
        [ "$rating" != complexity ] || value=s
        personal_ratings+=(--label "$rating:$value")
        organization_ratings+=("--$rating" "$value")
    done
    for owner in personal organization; do
        proposal=(--repo testowner/testrepo --owner-type personal --label feature)
        ratings=("${personal_ratings[@]}")
        if [ "$owner" = organization ]; then
            proposal=(--repo testorg/testrepo --owner-type organization --issue-type Task)
            ratings=("${organization_ratings[@]}")
        fi
        [ "$(run_metadata "${proposal[@]}" --repo-root "$metadata_repo" \
            --title 'Require complete ratings' --body-file "$valid_body" \
            --agent-authored --label area:none --label layer:none --label domain:none \
            --label ai-generated "${ratings[@]}")" = 1 ] ||
            fail "$owner must refuse a missing $missing rating"
        grep -q "require.*$missing" "$tmp/metadata.out" ||
            fail "refusal must name missing $missing: $(cat "$tmp/metadata.out")"
    done
done

echo "==> metadata: human drafts are exempt from classification completeness"
for owner in personal organization; do
    target=testowner/testrepo
    [ "$owner" != organization ] || target=testorg/testrepo
    [ "$(run_metadata --repo "$target" --repo-root "$metadata_repo" \
        --owner-type "$owner" --title 'Allow human intake' --body-file "$valid_body" \
        --human-authored)" = 0 ] ||
        fail "a human draft may omit every classification value: $(cat "$tmp/metadata.out")"
done

echo "==> metadata: a human draft with supplied classification may omit ratings"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Keep human ratings optional' --body-file "$valid_body" \
    --human-authored --label feature --label area:fixture --label layer:none \
    --label domain:fixture --label needs-triage)" = 0 ] ||
    fail "human supplied classification without ratings must pass: $(cat "$tmp/metadata.out")"

echo "==> metadata: agent drafts require persisted none; human legacy flags remain valid"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Record explicit absence' --body-file "$valid_body" \
    --agent-authored --label feature --label area:none --label layer:none \
    --label domain:none --label impact:medium --label risk:low --label complexity:s \
    --label ai-generated)" = 0 ] || fail "none must decide every label axis: $(cat "$tmp/metadata.out")"
absence_draft=(--repo testowner/testrepo --repo-root "$metadata_repo"
    --owner-type personal --title 'Record layer absence' --body-file "$valid_body"
    --label feature --label area:fixture --label domain:fixture --label ai-generated
    --label impact:medium --label risk:low --label complexity:s)
[ "$(run_metadata "${absence_draft[@]}" --agent-authored --inapplicable layer)" = 1 ] ||
    fail "agent legacy inapplicability must be refused"
grep -Fq 'use the `layer:none` label' "$tmp/metadata.out" ||
    fail "agent refusal must name the persisted label: $(cat "$tmp/metadata.out")"
[ "$(run_metadata "${absence_draft[@]}" --agent-authored --label layer:none)" = 0 ] ||
    fail "the same agent draft must pass with layer:none: $(cat "$tmp/metadata.out")"
[ "$(run_metadata "${absence_draft[@]}" --human-authored --inapplicable layer)" = 0 ] ||
    fail "human legacy inapplicability must remain accepted: $(cat "$tmp/metadata.out")"
[ "$(run_metadata "${absence_draft[@]}" --human-authored \
    --inapplicable layer --label layer:none)" = 1 ] ||
    fail "a label and an inapplicability declaration must not coexist"

echo "==> metadata: agent absence fallback requires a valid manifest missing none"
metadata_without_none="$tmp/metadata-without-none"
mkdir -p "$metadata_without_none"
git -C "$metadata_without_none" init -q
git -C "$metadata_without_none" remote add origin https://github.com/testowner/testrepo.git
cp "$metadata_repo/agent-registry.json" "$metadata_without_none/agent-registry.json"
jq '(.families[] | select(.family == "layer").values) |= map(select(.value != "none"))' \
    "$metadata_repo/label-registry.json" >"$metadata_without_none/label-registry.json"
fallback_absence=(--repo testowner/testrepo --repo-root "$metadata_without_none"
    --owner-type personal --title 'Record unavailable layer absence' --body-file "$valid_body"
    --agent-authored --label feature --label area:fixture --label domain:fixture
    --label ai-generated --label impact:medium --label risk:low --label complexity:s)
[ "$(run_metadata "${fallback_absence[@]}" --inapplicable layer)" = 0 ] ||
    fail "a valid manifest without layer:none must allow explicit absence: $(cat "$tmp/metadata.out")"
grep -Fq "warning: registry has no agent-writable 'layer:none' member" "$tmp/metadata.out" ||
    fail "fallback warning must name missing layer:none: $(cat "$tmp/metadata.out")"
grep -Fq 'needs-triage on the created issue' "$tmp/metadata.out" ||
    fail "fallback warning must name the filing marker"
# Cross-checkout preflight: run_metadata invokes from A (metadata_repo), targeting B
# (metadata_without_none); the verifier in A must find that receipt.
# SELF-1: the receipt must bind the labels required by the create recipe,
# while preserving the proposed label set and the checker refusal below.
receipt_verifier="$PWD/ai/skills/universal/track-work/assets/verify-issue-receipt.sh"
fallback_create=(gh issue create --repo testowner/testrepo
    --title '(tests): Record unavailable layer absence' --body-file "$valid_body"
    --label feature --label area:fixture --label domain:fixture --label ai-generated
    --label impact:medium --label risk:low --label complexity:s)
"$receipt_verifier" --repo-root "$metadata_repo" -- "${fallback_create[@]}" \
    --label needs-triage >"$tmp/fallback-receipt.out" 2>&1 ||
    fail "fallback receipt must authorize create with needs-triage: $(cat "$tmp/fallback-receipt.out")"
_rc=0
"$receipt_verifier" --repo-root "$metadata_repo" -- "${fallback_create[@]}" \
    >"$tmp/fallback-receipt.out" 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "fallback create without required marker must be refused"
jq -se 'any(.[]; .needs_triage_reason == "inapplicability-fallback" and
    (.proposed_labels | index("needs-triage") == null) and
    (.draft.labels | index("needs-triage") != null))' \
    "$metadata_repo"/.git/track-work/receipts/*.json >/dev/null ||
    fail "fallback receipt must retain proposed labels separately"
[ "$(run_metadata "${fallback_absence[@]}" --inapplicable layer --label needs-triage)" = 1 ] ||
    fail "fallback must not authorize needs-triage on an agent draft"
[ "$(run_metadata "${fallback_absence[@]}" --label layer:none)" = 1 ] ||
    fail "fallback must not invent a missing manifest label"
echo "==> metadata: missing-none fallback validates its filing marker before creation"
jq '(.families[] | select(.family == "workflow").values[] |
    select(.value == "needs-triage").writers) = ["human"]' \
    "$metadata_without_none/label-registry.json" >"$tmp/metadata-no-none-human-marker.json"
cp "$metadata_without_none/label-registry.json" "$tmp/metadata-no-none-agent-marker.json"
cp "$tmp/metadata-no-none-human-marker.json" "$metadata_without_none/label-registry.json"
[ "$(run_metadata "${fallback_absence[@]}" --inapplicable layer)" = 1 ] ||
    fail "missing-none fallback must refuse a human-only filing marker"
grep -q "filing marker 'needs-triage' is not writable by an agent" "$tmp/metadata.out" ||
    fail "missing-none refusal must name marker writer policy"
cp "$tmp/metadata-no-none-agent-marker.json" "$metadata_without_none/label-registry.json"
[ "$(METADATA_GH_LABELS=$'impact:medium\nrisk:low\ncomplexity:s' \
    run_metadata "${fallback_absence[@]}" --inapplicable layer)" = 1 ] ||
    fail "missing-none fallback must refuse an unprovisioned marker"

echo "==> metadata: human-only none retains the agent inapplicability fallback"
jq '(.families[] | select(.family == "layer").values[] |
    select(.value == "none").writers) = ["human"]' \
    "$metadata_repo/label-registry.json" >"$metadata_without_none/label-registry.json"
[ "$(run_metadata "${fallback_absence[@]}" --inapplicable layer)" = 0 ] ||
    fail "human-only none must allow agent fallback: $(cat "$tmp/metadata.out")"
grep -Fq "warning: registry has no agent-writable 'layer:none' member" "$tmp/metadata.out" ||
    fail "human-only none warning must explain the missing writer grant"
# Closed enumerated none authorizes each draft by its own writer policy.
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_without_none" \
    --owner-type personal --title 'Accept human closed none' --body-file "$valid_body" \
    --human-authored --work-type-label feature --label layer:none)" = 0 ] ||
    fail "closed human-only none must pass for a human draft: $(cat "$tmp/metadata.out")"
[ "$(run_metadata "${fallback_absence[@]}" --label layer:none)" = 1 ] ||
    fail "fallback must not authorize an agent to write human-only none"
grep -Fq "label 'layer:none' is not writable by an agent" "$tmp/metadata.out" ||
    fail "direct human-only none refusal must name the writer policy"

jq '(.families[] | select(.family == "layer").values[] |
    select(.value == "none").writers) = ["agent"]' \
    "$metadata_repo/label-registry.json" >"$metadata_without_none/label-registry.json"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_without_none" \
    --owner-type personal --title 'Refuse agent-only none for human' --body-file "$valid_body" \
    --human-authored --work-type-label feature --label layer:none)" = 1 ] ||
    fail "human draft must not write agent-only none"
grep -q "label 'layer:none' is not writable by a human" "$tmp/metadata.out" ||
    fail "human none refusal must use the correct article"

jq '(.families[] | select(.family == "layer").values[] |
    select(.value == "none").writers) = ["trusted-human"]' \
    "$metadata_repo/label-registry.json" >"$metadata_without_none/label-registry.json"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_without_none" \
    --owner-type personal --title 'Refuse unverified trusted human' --body-file "$valid_body" \
    --human-authored --work-type-label feature --label layer:none)" = 2 ] ||
    fail "trusted-human-only none must use the actor-verification refusal exit"
grep -q 'actor-verifying trusted-human workflow' "$tmp/metadata.out" ||
    fail "trusted-human-only none refusal must explain actor verification"

echo "==> metadata: a retired none member does not block the agent absence fallback"
jq '(.families[] | select(.family == "layer").values[] | select(.value == "none").retired) = true' \
    "$metadata_repo/label-registry.json" >"$metadata_without_none/label-registry.json"
[ "$(run_metadata "${fallback_absence[@]}" --inapplicable layer)" = 0 ] ||
    fail "retired layer:none must permit agent inapplicability: $(cat "$tmp/metadata.out")"
grep -Fq "warning: registry has no agent-writable 'layer:none' member" "$tmp/metadata.out" ||
    fail "retired none fallback must warn about the unavailable value: $(cat "$tmp/metadata.out")"
[ "$(run_metadata "${fallback_absence[@]}" --label layer:none)" = 1 ] ||
    fail "retired layer:none must remain unavailable as a proposed label"

printf '%s\n' '{' >"$metadata_without_none/label-registry.json"
[ "$(run_metadata "${fallback_absence[@]}" --inapplicable layer)" = 2 ] ||
    fail "absence fallback must not bypass manifest validation"

for missing in area layer domain; do
    axes=()
    for axis in area layer domain; do
        [ "$axis" = "$missing" ] || axes+=(--label "$axis:none")
    done
    [ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
        --owner-type personal --title 'Require every label axis' --body-file "$valid_body" \
        --agent-authored --label feature --label ai-generated \
        --label impact:medium --label risk:low --label complexity:s \
        "${axes[@]}" --label needs-triage)" = 1 ] ||
        fail "needs-triage cannot exempt an agent's missing $missing"
    grep -q "$missing missing" "$tmp/metadata.out" ||
        fail "missing axis must be named: $(cat "$tmp/metadata.out")"
done

echo "==> metadata: ratings use only the provisioned owner-appropriate storage"
[ "$(run_personal 'Reject multiple ratings' "$valid_body" --label impact:high)" = 1 ] ||
    fail "personal rating families must have exactly one value"
[ "$(run_personal 'Reject field flags on personal drafts' "$valid_body" --impact medium)" = 1 ] ||
    fail "personal ratings are label proposals"
[ "$(run_organization 'Reject stray rating labels' "$valid_body" --label risk:low)" = 1 ] ||
    fail "organization ratings are field proposals"
[ "$(run_metadata --repo testorg/testrepo --repo-root "$metadata_repo" \
    --owner-type organization --title 'Reject unknown ratings' --body-file "$valid_body" \
    --human-authored --impact massive)" = 1 ] ||
    fail "a human proposal still needs provisioned field values"
[ "$(METADATA_FIELDS='[]' run_organization 'Require provisioned fields' "$valid_body")" = 1 ] ||
    fail "unprovisioned fields cannot count as classified"
[ "$(METADATA_FIELDS_FAIL=1 run_organization 'Fail closed on unreadable fields' "$valid_body")" = 2 ] ||
    fail "unreadable organization classification is indeterminate"
[ "$(run_metadata --title-only --title 'Reject unrelated rating flags' --impact medium)" = 2 ] ||
    fail "title-only still rejects metadata flags"

echo "==> metadata: organization ratings must use canonical provisioned case"
for impact_value in Medium medium; do
    expected_rc=0
    [ "$impact_value" != Medium ] || expected_rc=1
    [ "$(run_metadata --repo testorg/testrepo --repo-root "$metadata_repo" \
        --owner-type organization --issue-type Task --title 'Use canonical ratings' \
        --body-file "$valid_body" --agent-authored --label area:fixture \
        --label layer:none --label domain:fixture --label ai-generated \
        --impact "$impact_value" --risk low --complexity s)" = "$expected_rc" ] ||
        fail "organization impact $impact_value returned the wrong status: $(cat "$tmp/metadata.out")"
    if [ "$impact_value" = Medium ]; then
        grep -Fq "use 'medium'" "$tmp/metadata.out" ||
            fail "case refusal must name canonical medium: $(cat "$tmp/metadata.out")"
    fi
done

echo "==> guidance: classification discovery delegates the storage catalogue"
for target in testowner/testrepo testorg/testrepo; do
    catalogue="$("$guidance" --repo "$target" --repo-root "$metadata_repo" --classification-axes)" ||
        fail "classification discovery failed for $target"
    storage=label
    [ "$target" != testorg/testrepo ] || storage=field
    jq -e --arg storage "$storage" '.storage == $storage and .required == ["impact","risk","complexity"]' \
        <<<"$catalogue" >/dev/null || fail "wrong discovery storage for $target"
done

echo "==> create recipe: the real shared helper plans personal labels and organization fields"
classification_apply="$PWD/ai/skills/universal/triage/assets/triage-apply.sh"
classification_policy="$PWD/ai/schemas/fixtures/devflow-conformance/policy.toml"
for target in testowner/testrepo testorg/testrepo; do
    : >"$tmp/metadata-gh.log"
    _rc=0
    METADATA_GH_LOG="$tmp/metadata-gh.log" "$classification_apply" label \
        --repo "$target" --issue 99 --impact medium --risk low --complexity s \
        --manifest "$metadata_repo/label-registry.json" --policy "$classification_policy" \
        >"$tmp/classification-apply.out" 2>&1 || _rc=$?
    [ "$_rc" = 0 ] || fail "shared create helper failed: $(cat "$tmp/classification-apply.out")"
    grep -q "would add 'tier:economy'" "$tmp/classification-apply.out" ||
        fail "Tier must be a derived label on every owner type"
    if [ "$target" = testowner/testrepo ]; then
        for label in impact:medium risk:low complexity:s; do
            grep -q "would add '$label'" "$tmp/classification-apply.out" ||
                fail "personal create helper must write $label"
        done
        if grep -q 'would set issue field' "$tmp/classification-apply.out"; then
            fail "personal helper must use labels"
        fi
    else
        for field in Impact Risk Complexity; do
            grep -q "would set issue field '$field'" "$tmp/classification-apply.out" ||
                fail "organization helper must write field $field"
        done
        if grep -qE "would add '(impact|risk|complexity):" "$tmp/classification-apply.out"; then
            fail "organization helper must not write stray rating labels"
        fi
    fi
    if grep -qE '^issue edit|--input' "$tmp/metadata-gh.log"; then
        fail "create-recipe fixture must remain a read-only dry run"
    fi
done

echo "==> metadata: owner type is verified against the target repository"
[ "$(PATH="$metadata_stub:$PATH" run_metadata --repo testorg/testrepo \
    --repo-root "$metadata_repo" --owner-type personal \
    --title 'Reject mismatched owner classification' --body-file "$valid_body" \
    --human-authored --label feature --inapplicable area --inapplicable layer \
    --inapplicable domain)" = 1 ] ||
    fail "an organization repository declared personal should fail"
[ "$(PATH="$metadata_stub:$PATH" run_metadata --repo testowner/testrepo \
    --repo-root "$metadata_repo" --owner-type organization --issue-type Task \
    --title 'Reject mismatched owner classification' --body-file "$valid_body" \
    --human-authored --label area:fixture --inapplicable layer \
    --inapplicable domain)" = 1 ] ||
    fail "a personal repository declared organization is a contract violation (1), not indeterminate"
grep -q 'does not match target repository owner type' "$tmp/metadata.out" ||
    fail "the owner mismatch should be the reported violation"

echo "==> metadata: exact title boundary is 100 soft / 120 hard code points"
title100="(scope): $(printf 'a%.0s' {1..91})"
title110="(scope): $(printf 'a%.0s' {1..101})"
title120="(scope): $(printf 'a%.0s' {1..111})"
title121="${title120}a"
[ "$(METADATA_RAW_TITLE=1 run_personal "$title100" "$valid_body")" = 0 ] ||
    fail "100 code points should pass clean"
grep -q "warning:" "$tmp/metadata.out" &&
    fail "100 code points should not emit a warning: $(cat "$tmp/metadata.out")"

[ "$(METADATA_RAW_TITLE=1 run_personal "$title110" "$valid_body")" = 0 ] ||
    fail "110 code points should warn and exit 0"
grep -q "warning: title is 110 code points; exceeds soft limit of 100" "$tmp/metadata.out" ||
    fail "110 code points should warn with measured count and soft limit: $(cat "$tmp/metadata.out")"

[ "$(METADATA_RAW_TITLE=1 run_personal "$title120" "$valid_body")" = 0 ] ||
    fail "120 code points should pass with warning and exit 0"
grep -q "warning: title is 120 code points; exceeds soft limit of 100" "$tmp/metadata.out" ||
    fail "120 code points should warn with measured count and soft limit: $(cat "$tmp/metadata.out")"

[ "$(METADATA_RAW_TITLE=1 run_personal "$title121" "$valid_body")" = 1 ] ||
    fail "121 code points should fail"
grep -q "title is 121 code points; exceeds hard limit of 120 (ceiling is 120)" "$tmp/metadata.out" ||
    fail "121 code points should report measured count, hard limit, and ceiling: $(cat "$tmp/metadata.out")"

echo "==> metadata: (HUMAN)/(QA) collector titles fit the canonical grammar"
for collector_title in '(HUMAN): Complete manual setup for v1.2 remote environments' \
    '(QA): Verify v1.2 remote environments end to end'; do
    [ "$(METADATA_RAW_TITLE=1 run_metadata --title-only --title "$collector_title")" = 0 ] ||
        fail "collector title '$collector_title' should pass: $(cat "$tmp/metadata.out")"
done
[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
    --title '[QA]: Verify v1.2 remote environments end to end')" = 1 ] ||
    fail "the bracket form [QA]: is not the collector shape and must fail"

echo "==> metadata: title-only mode refuses prefix-truncating retitles"
[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only --title "$title100" \
    --previous-title "$title120")" = 1 ] ||
    fail "prefix-truncating retitle should fail"
grep -q "proposed title is a truncated prefix of the previous title" "$tmp/metadata.out" ||
    fail "prefix-truncating retitle should explain refusal: $(cat "$tmp/metadata.out")"

[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
    --title '(scope): Rewritten outcome stating real intent' \
    --previous-title "$title120")" = 0 ] ||
    fail "non-truncating retitle rewrite should pass: $(cat "$tmp/metadata.out")"

# semantic retitle ending in punctuation passes (e.g. C APIs to C++)
[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
    --title '(compiler): Support C++' \
    --previous-title '(compiler): Support C APIs')" = 0 ] ||
    fail "semantic retitle ending in punctuation should pass: $(cat "$tmp/metadata.out")"

# terminal punctuation deletion is refused as a truncation (e.g. deleting trailing '.' or '...')
[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
    --title '(scope): Reject stale entries' \
    --previous-title '(scope): Reject stale entries.')" = 1 ] ||
    fail "deleting terminal punctuation without rewrite must be refused as truncation"
grep -q "proposed title is a truncated prefix of the previous title" "$tmp/metadata.out" ||
    fail "refusal must explain truncation: $(cat "$tmp/metadata.out")"

# truncated prefixes with appended punctuation are refused as truncation
for punct_suffix in '...' '…' '.' '!'; do
    [ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
        --title "(scope): Reject stale entries$punct_suffix" \
        --previous-title '(scope): Reject stale entries when cache is cold')" = 1 ] ||
        fail "truncated prefix with appended punctuation '$punct_suffix' must be refused"
    grep -q "proposed title is a truncated prefix of the previous title" "$tmp/metadata.out" ||
        fail "refusal must explain truncation for '$punct_suffix': $(cat "$tmp/metadata.out")"
done

# typographic and unicode closing punctuation in truncation checks
[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
    --title '(scope): “Reject stale entries…”' \
    --previous-title '(scope): “Reject stale entries when cache is cold”')" = 1 ] ||
    fail "typographic quote with ellipsis must be refused as truncation"
grep -q "proposed title is a truncated prefix of the previous title" "$tmp/metadata.out" ||
    fail "refusal must explain truncation: $(cat "$tmp/metadata.out")"

[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
    --title '(scope): «Reject stale entries…»' \
    --previous-title '(scope): «Reject stale entries when cache is cold»')" = 1 ] ||
    fail "guillemet with ellipsis must be refused as truncation"
grep -q "proposed title is a truncated prefix of the previous title" "$tmp/metadata.out" ||
    fail "refusal must explain truncation: $(cat "$tmp/metadata.out")"

# truncated prefix whose raw length exceeds previous title due to appended punctuation is refused
[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
    --title '(scope): Reject stale entrie...' \
    --previous-title '(scope): Reject stale entries')" = 1 ] ||
    fail "truncated prefix with length exceeding previous title due to punctuation must be refused"
grep -q "proposed title is a truncated prefix of the previous title" "$tmp/metadata.out" ||
    fail "refusal must explain truncation: $(cat "$tmp/metadata.out")"

[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
    --title '(scope): Reject stale entries' \
    --previous-title '')" = 2 ] ||
    fail "empty --previous-title argument must be refused"
grep -q -- "--previous-title requires a non-empty title argument" "$tmp/metadata.out" ||
    fail "refusal must explain empty previous title: $(cat "$tmp/metadata.out")"

echo "==> metadata: per-rule failure messages name the rule and code-point count (harmon-devkit#588)"
[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only --title 'Metadata is missing')" = 1 ] ||
    fail "missing scope prefix must fail"
grep -q "missing (scope): prefix" "$tmp/metadata.out" ||
    fail "failure must name missing (scope): $(cat "$tmp/metadata.out")"
grep -q "title is 19 code points" "$tmp/metadata.out" ||
    fail "failure must name code-point count: $(cat "$tmp/metadata.out")"

[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only --title '(scope): [Bug]: Metadata is missing')" = 1 ] ||
    fail "nested prefix must fail"
grep -q "outcome contains forbidden nested prefix" "$tmp/metadata.out" ||
    fail "failure must name nested prefix: $(cat "$tmp/metadata.out")"
grep -q "title is 35 code points" "$tmp/metadata.out" ||
    fail "failure must name code-point count: $(cat "$tmp/metadata.out")"

[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only --title '(nested(scope)): Repair metadata')" = 1 ] ||
    fail "parentheses in scope must fail"
grep -q "scope contains parentheses" "$tmp/metadata.out" ||
    fail "failure must name parentheses in scope: $(cat "$tmp/metadata.out")"

[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only --title '(foo:bar(baz)): Repair metadata')" = 1 ] ||
    fail "colon-bearing scope with parentheses must fail"
grep -q "scope contains parentheses" "$tmp/metadata.out" ||
    fail "failure must name parentheses in scope for colon-bearing scope: $(cat "$tmp/metadata.out")"

[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only --title '( scope): Repair metadata')" = 1 ] ||
    fail "surrounding whitespace in scope must fail"
grep -q "surrounding whitespace in scope" "$tmp/metadata.out" ||
    fail "failure must name surrounding whitespace: $(cat "$tmp/metadata.out")"

echo "==> metadata: free-form Unicode, spaced, and punctuated scopes pass"
for title in '(CI/CD): Reject stale runs' '(Build Tools): Repair cache keys' \
    '(déploiement 🚀): Verify rollback' '(parser): Handle ((nested)): tokens'; do
    [ "$(METADATA_RAW_TITLE=1 run_personal "$title" "$valid_body")" = 0 ] ||
        fail "valid scoped title should pass: $title ($(cat "$tmp/metadata.out"))"
done

echo "==> metadata: empty, unscoped, malformed, and nested-prefix titles fail"
for title in '' 'Metadata is missing' '(): Repair metadata' '( scope): Repair metadata' \
    '(scope ): Repair metadata' '(nested(scope)): Repair metadata' \
    '(scope):Repair metadata' '(scope) : Repair metadata' '(scope): ' \
    '(scope): [] Metadata is missing' '(scope): [Bug]: Metadata is missing' \
    '(scope): Bug: Metadata is missing' \
    '(scope): fix: Add metadata' '(scope): fix(track-work): Add metadata' \
    '(scope): P1: Repair metadata'; do
    [ "$(METADATA_RAW_TITLE=1 run_personal "$title" "$valid_body")" = 1 ] ||
        fail "malformed or nested-prefix title should fail: $title ($(cat "$tmp/metadata.out"))"
done

echo "==> metadata: surrounding whitespace and controls fail"
unicode_invalid_titles=(
    $'(\u00a0scope): Repair metadata'
    $'(scope\u00a0): Repair metadata'
    $'(scope): \u00a0Repair metadata'
    $'(scope): Repair metadata\u00a0'
    $'(scope): Repair\tmetadata'
    $'(scope): Repair\001metadata'
)
for title in ' (scope): Repair metadata' '(scope): Repair metadata ' \
    "(scope): Repair"$'\n'"metadata" \
    "${unicode_invalid_titles[@]}"; do
    [ "$(METADATA_RAW_TITLE=1 run_personal "$title" "$valid_body")" = 1 ] ||
        fail "authoring must reject Unicode boundary whitespace and controls: '$title'"
    [ "$(METADATA_RAW_TITLE=1 run_metadata --title-only --title "$title")" = 1 ] ||
        fail "title-only mode must reject the same invalid title: '$title'"
done

echo "==> metadata: title-only mode validates retitles without draft metadata"
[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
    --title '(delivery queue): Reject stale dispatches')" = 0 ] ||
    fail "valid title-only retitle should pass: $(cat "$tmp/metadata.out")"
[ "$(METADATA_RAW_TITLE=1 run_metadata --title-only \
    --title 'Reject stale dispatches')" = 1 ] ||
    fail "legacy unscoped title-only retitle should fail"

echo "==> metadata: required headings must exist once, be nonempty, and stay ordered"
for case_name in missing-problem missing-acceptance duplicate-problem empty-problem out-of-order; do
    case "$case_name" in
    missing-problem) body='## Acceptance criteria

- [ ] [CI] Covered' ;;
    missing-acceptance) body='## Problem

Something is wrong.' ;;
    duplicate-problem) body='## Problem

One.

## Problem

Two.

## Acceptance criteria

- [ ] [CI] Covered' ;;
    empty-problem) body='## Problem

## Acceptance criteria

- [ ] [CI] Covered' ;;
    out-of-order) body='## Acceptance criteria

- [ ] [CI] Covered

## Problem

Something is wrong.' ;;
    esac
    printf '%s\n' "$body" >"$tmp/metadata-$case_name.md"
    [ "$(run_personal 'Validate the issue skeleton' "$tmp/metadata-$case_name.md")" = 1 ] ||
        fail "$case_name should fail"
done

echo "==> metadata: breakdown-shaped draft with ## Surface passes, duplicates and out-of-order fail (#1197)"
cat >"$tmp/metadata-breakdown-surface.md" <<'BODY'
## Problem

Decomposed chunks need a canonical surface listing for overlap analysis.

## Surface

- `ai/skills/universal/breakdown/SKILL.md`
- `ai/skills/universal/track-work/SKILL.md`

## Acceptance criteria

- [ ] [CI] Breakdown drafts pass the metadata gate

## Verify

```sh
task test:track-work
```

## Provenance

Parent issue: #1197
BODY
[ "$(run_personal 'Accept breakdown-shaped draft with Surface' "$tmp/metadata-breakdown-surface.md")" = 0 ] ||
    fail "breakdown-shaped draft with ## Surface should pass: $(cat "$tmp/metadata.out")"

cat >"$tmp/metadata-current-and-surface.md" <<'BODY'
## Problem

Decomposed chunks with dated observations also carry a Surface section.

## Current violation (observed 2026-10-14)

`ai/skills/universal/breakdown/SKILL.md:264` requires `## Surface`.

## Surface

- `ai/skills/universal/breakdown/SKILL.md`

## Acceptance criteria

- [ ] [CI] Current violation before Surface is accepted

## Verify

```sh
task test:track-work
```

## Out of scope

Other authoring sections.

## Provenance

Parent issue: #1197
BODY
[ "$(run_personal 'Accept Current violation followed by Surface' "$tmp/metadata-current-and-surface.md")" = 0 ] ||
    fail "Current violation followed by ## Surface should pass: $(cat "$tmp/metadata.out")"

cat >"$tmp/metadata-duplicate-surface.md" <<'BODY'
## Problem

Duplicate optional Surface headings must be rejected.

## Surface

- `ai/skills/universal/breakdown/SKILL.md`

## Surface

- `ai/skills/universal/track-work/SKILL.md`

## Acceptance criteria

- [ ] [CI] Duplicate Surface is rejected

## Verify

```sh
task test:track-work
```
BODY
[ "$(run_personal 'Reject duplicate Surface heading' "$tmp/metadata-duplicate-surface.md")" = 1 ] ||
    fail "duplicate ## Surface should fail"
grep -qF "body repeats the optional surface heading" "$tmp/metadata.out" ||
    fail "duplicate ## Surface must report 'body repeats the optional surface heading': $(cat "$tmp/metadata.out")"

for surface_order_case in before-problem before-current after-acceptance; do
    case "$surface_order_case" in
    before-problem) body='## Surface

- `ai/skills/universal/breakdown/SKILL.md`

## Problem

Surface precedes Problem.

## Acceptance criteria

- [ ] [CI] Covered

## Verify

```sh
task test:track-work
```' ;;
    before-current) body='## Problem

Surface precedes Current violation.

## Surface

- `ai/skills/universal/breakdown/SKILL.md`

## Current violation (observed 2026-10-14)

`ai/skills/universal/breakdown/SKILL.md:264` observed.

## Acceptance criteria

- [ ] [CI] Covered

## Verify

```sh
task test:track-work
```' ;;
    after-acceptance) body='## Problem

Surface follows Acceptance criteria.

## Acceptance criteria

- [ ] [CI] Covered

## Surface

- `ai/skills/universal/breakdown/SKILL.md`

## Verify

```sh
task test:track-work
```' ;;
    esac
    printf '%s\n' "$body" >"$tmp/metadata-surface-$surface_order_case.md"
    [ "$(run_personal 'Reject out-of-order Surface heading' "$tmp/metadata-surface-$surface_order_case.md")" = 1 ] ||
        fail "out-of-order ## Surface ($surface_order_case) should fail"
    grep -qF "canonical headings are duplicated or out of order" "$tmp/metadata.out" ||
        fail "out-of-order ## Surface ($surface_order_case) must report order error: $(cat "$tmp/metadata.out")"
done

echo "==> metadata: breakdown/SKILL.md §5 headings are all accepted by canonical() (#1197)"
breakdown_s5_headings="$(awk '
  /^## 5\./ { in_s5 = 1; next }
  /^## 6\./ { in_s5 = 0 }
  in_s5 { buf = buf " " $0 }
  END {
    gsub(/[[:space:]]+/, " ", buf)
    while (match(buf, /`## [A-Za-z][^`]*`/)) {
      token = substr(buf, RSTART + 1, RLENGTH - 2)
      print token
      buf = substr(buf, RSTART + RLENGTH)
    }
  }
' ./ai/skills/universal/breakdown/SKILL.md)"
[ -n "$breakdown_s5_headings" ] ||
    fail "expected breakdown/SKILL.md §5 to name at least one ## <Heading>"
for expected_s5_heading in '## Acceptance Criteria' '## Out of scope' '## Surface'; do
    grep -qxF "$expected_s5_heading" <<<"$breakdown_s5_headings" ||
        fail "expected breakdown/SKILL.md §5 heading list to include '$expected_s5_heading' (got: $breakdown_s5_headings)"
done
while IFS= read -r s5_heading; do
    [ -n "$s5_heading" ] || continue
    s5_heading_lower="$(printf '%s' "$s5_heading" | tr '[:upper:]' '[:lower:]')"
    case "$s5_heading_lower" in
    '## problem')
        cat >"$tmp/metadata-s5-heading.md" <<EOF
$s5_heading

Something is wrong.

## Acceptance criteria

- [ ] [CI] Covered
EOF
        ;;
    '## acceptance criteria')
        cat >"$tmp/metadata-s5-heading.md" <<EOF
## Problem

Something is wrong.

$s5_heading

- [ ] [CI] Covered
EOF
        ;;
    '## current violation'*)
        cat >"$tmp/metadata-s5-heading.md" <<EOF
## Problem

Something is wrong.

${s5_heading/YYYY-MM-DD/2026-10-14}

Observed in live code.

## Acceptance criteria

- [ ] [CI] Covered

## Verify

\`\`\`sh
task test:track-work
\`\`\`
EOF
        ;;
    '## surface')
        cat >"$tmp/metadata-s5-heading.md" <<EOF
## Problem

Something is wrong.

$s5_heading

- \`ai/skills/universal/breakdown/SKILL.md\`

## Acceptance criteria

- [ ] [CI] Covered

## Verify

\`\`\`sh
task test:track-work
\`\`\`
EOF
        ;;
    *)
        cat >"$tmp/metadata-s5-heading.md" <<EOF
## Problem

Something is wrong.

## Acceptance criteria

- [ ] [CI] Covered

$s5_heading

Section content.
EOF
        ;;
    esac
    [ "$(run_personal "Validate breakdown §5 heading $s5_heading" "$tmp/metadata-s5-heading.md")" = 0 ] ||
        fail "breakdown/SKILL.md §5 heading '$s5_heading' was rejected by check-issue-metadata.sh: $(cat "$tmp/metadata.out")"
done <<<"$breakdown_s5_headings"

cat >"$tmp/metadata-s5-negative.md" <<'BODY'
## Problem

Something is wrong.

## Acceptance criteria

- [ ] [CI] Covered

## Noncanonical Section

Section content.
BODY
[ "$(run_personal 'Reject noncanonical breakdown heading' "$tmp/metadata-s5-negative.md")" = 1 ] ||
    fail "negative control with noncanonical ## heading must fail"
grep -qF "has noncanonical level-two heading 'Noncanonical Section'" "$tmp/metadata.out" ||
    fail "negative control must report noncanonical level-two heading: $(cat "$tmp/metadata.out")"

expected_canonical_skeleton=$'## Problem\n## Current violation (observed YYYY-MM-DD)\n## Surface\n## Acceptance criteria\n## Verify\n## Out of scope\n## Provenance'
for skeleton_doc in \
    ./ai/skills/universal/track-work/SKILL.md \
    ./ai/skills/universal/track-work/references/issue-authoring.md; do
    doc_skeleton="$(awk '
      /^### Body contract$/ || /^## Canonical body$/ { in_sec = 1; next }
      in_sec && /^```markdown$/ { in_fence = 1; next }
      in_fence && /^```$/ { exit }
      in_fence && /^## / { print }
    ' "$skeleton_doc")"
    [ "$doc_skeleton" = "$expected_canonical_skeleton" ] ||
        fail "$skeleton_doc canonical skeleton drifted (got: $doc_skeleton)"
done

echo "==> metadata: a list-wrapped skeleton cannot satisfy the canonical sections"
# GitHub scopes a two-space-indented heading and task to the wrapping list
# item, so a skeleton nested under `- wrapper` is not the top-level contract;
# the profile refuses the indented heading rather than deciding its container.
cat >"$tmp/metadata-list-wrapped.md" <<'BODY'
## Problem

Explain it.

- wrapper
  ## Acceptance criteria
  - [ ] [CI] This is nested under wrapper
BODY
[ "$(run_personal 'Reject list-wrapped skeletons' "$tmp/metadata-list-wrapped.md")" = 1 ] ||
    fail "a list-wrapped acceptance section must not satisfy the contract"

echo "==> metadata: a glued closing hash is heading text, so the heading is noncanonical"
cat >"$tmp/metadata-glued-hash.md" <<'BODY'
## Problem#

GitHub renders the hash as part of the heading text.

## Acceptance criteria

- [ ] [CI] Covered
BODY
[ "$(run_personal 'Reject glued closing hashes' "$tmp/metadata-glued-hash.md")" = 1 ] ||
    fail "'## Problem#' renders as 'Problem#' and must not count as canonical"

echo "==> metadata: the authoring profile refuses hidden or forged structure"
# Each fixture below is a construct an adversarial review round once used to
# hide, forge, or shift canonical structure while the checker emulated GFM
# rendering. The profile answers the whole class at once: every one is a
# named contract violation, never a guess about what GitHub renders.
cat >"$tmp/metadata-commented.md" <<'BODY'
<!--
## Problem

Hidden.

## Acceptance criteria

- [ ] [CI] Hidden criterion
-->
BODY
[ "$(run_personal 'Ignore hidden issue sections' "$tmp/metadata-commented.md")" = 1 ] ||
    fail "HTML-comment-hidden sections must not satisfy the body contract"
grep -q 'outside the authoring profile' "$tmp/metadata.out" ||
    fail "the refusal should name the authoring profile: $(cat "$tmp/metadata.out")"
grep -q 'HTML comment' "$tmp/metadata.out" ||
    fail "the refusal should name the offending construct"

cat >"$tmp/metadata-container-fence.md" <<'BODY'
## Problem

Keep examples out of the issue skeleton.

- ```markdown
  ## Problem

  - [ ] [CI] Example only
  ```

## Acceptance criteria

- [ ] [CI] The real criterion remains visible
BODY
[ "$(run_personal 'Refuse container-nested fences' \
    "$tmp/metadata-container-fence.md")" = 1 ] ||
    fail "a fence opened as list-item content is outside the profile: $(cat "$tmp/metadata.out")"

cat >"$tmp/metadata-raw-html.md" <<'BODY'
<pre>
## Problem
## Acceptance criteria
- [ ] [CI] Hidden example
</pre>

<div>
## Problem

## Problem

Ignore raw HTML examples.

## Acceptance criteria

- [ ] [CI] The real criterion remains visible
BODY
[ "$(run_personal 'Refuse raw HTML headings' "$tmp/metadata-raw-html.md")" = 1 ] ||
    fail "raw HTML blocks are outside the profile: $(cat "$tmp/metadata.out")"

cat >"$tmp/metadata-list-fence-boundary.md" <<'BODY'
- ```text
  Example inside the list item.
```
## Problem

Hidden by the new top-level fence.

## Acceptance criteria

- [ ] [CI] Hidden criterion
BODY
[ "$(run_personal 'Refuse list fence boundaries' \
    "$tmp/metadata-list-fence-boundary.md")" = 1 ] ||
    fail "a list-item fence whose extent depends on containers must be refused"

cat >"$tmp/metadata-malformed-pre-close.md" <<'BODY'
<pre>
Example rendered verbatim.
</pre invalid
## Problem

Still rendered inside the preformatted block.

## Acceptance criteria

- [ ] [CI] Hidden criterion
BODY
[ "$(run_personal 'Refuse malformed raw HTML' \
    "$tmp/metadata-malformed-pre-close.md")" = 1 ] ||
    fail "a malformed closing tag must not expose raw HTML contents"

cat >"$tmp/metadata-comment-boundary.md" <<'BODY'
#<!-- hidden --># Problem

Visible-looking prose.

#<!-- hidden --># Acceptance criteria

- [<!-- hidden --> ] [CI] Forged criterion
BODY
[ "$(run_personal 'Refuse comment token forgeries' \
    "$tmp/metadata-comment-boundary.md")" = 1 ] ||
    fail "inline comments must not forge headings or task syntax"

cat >"$tmp/metadata-html-container-end.md" <<'BODY'
## Problem

Keep visible structure outside an HTML container.

- <div>
  Example inside the list item.
## Acceptance criteria

- [ ] [CI] The top-level heading remains visible
BODY
[ "$(run_personal 'Refuse container-scoped raw HTML' \
    "$tmp/metadata-html-container-end.md")" = 1 ] ||
    fail "raw HTML whose extent depends on containers must be refused: $(cat "$tmp/metadata.out")"

cat >"$tmp/metadata-backticked-placeholders.md" <<'BODY'
## Problem

Fix placeholders in `fixed in <sha>`, `tier:<role>:*`, and `[role.<slug>]`.

## Acceptance criteria

- [ ] [CI] `parse-issue-markdown.awk` accepts `<sha>` inside backticks

## Provenance

Authored for an inline placeholder test.
BODY
[ "$(run_personal 'Accept backticked placeholders' "$tmp/metadata-backticked-placeholders.md")" = 0 ] ||
    fail "backticked angle-bracket placeholders should pass: $(cat "$tmp/metadata.out")"

cat >"$tmp/metadata-fenced-placeholder.md" <<'BODY'
## Problem

```text
git diff <merge-base>..HEAD
```

## Acceptance criteria

- [ ] [CI] The checker accepts fenced placeholders
BODY
[ "$(run_personal 'Accept fenced placeholders' "$tmp/metadata-fenced-placeholder.md")" = 0 ] ||
    fail "placeholders in fenced code blocks should pass: $(cat "$tmp/metadata.out")"

cat >"$tmp/metadata-bare-details-tag.md" <<'BODY'
## Problem

<details>
<summary>Details</summary>
Hidden text
</details>

## Acceptance criteria

- [ ] [CI] Criterion
BODY
[ "$(run_personal 'Refuse bare details tag' "$tmp/metadata-bare-details-tag.md")" = 1 ] ||
    fail "a bare details tag in prose must fail"

cat >"$tmp/metadata-bold-in-prose.md" <<'BODY'
## Problem

This is <b>bold</b> text in prose.

## Acceptance criteria

- [ ] [CI] Criterion
BODY
[ "$(run_personal 'Refuse bold tag in prose' "$tmp/metadata-bold-in-prose.md")" = 1 ] ||
    fail "a bold tag in prose must fail"

cat >"$tmp/metadata-unbalanced-backtick-tag.md" <<'BODY'
## Problem

An unclosed ` backtick with <details> in prose.

## Acceptance criteria

- [ ] [CI] Criterion
BODY
[ "$(run_personal 'Refuse unbalanced backtick with tag' "$tmp/metadata-unbalanced-backtick-tag.md")" = 1 ] ||
    fail "an unbalanced backtick followed by an HTML tag must fail closed"

echo "==> metadata: acceptance criteria are tagged rendered task-list items"
for case_name in untagged non-task; do
    if [ "$case_name" = untagged ]; then
        criterion='- [ ] The checker passes'
    else
        criterion='[CI] The checker passes'
    fi
    cat >"$tmp/metadata-$case_name.md" <<BODY
## Problem

Make metadata deterministic.

## Acceptance criteria

$criterion
BODY
    [ "$(run_personal 'Validate acceptance criteria' "$tmp/metadata-$case_name.md")" = 1 ] ||
        fail "$case_name criterion should fail"
done
cat >"$tmp/metadata-nested-untagged.md" <<'BODY'
## Problem

Validate nested criteria.

## Acceptance criteria

- [ ] [CI] Parent criterion
  - [ ] Untagged nested criterion
BODY
[ "$(run_personal 'Validate nested acceptance criteria' \
    "$tmp/metadata-nested-untagged.md")" = 1 ] ||
    fail "a nested untagged criterion should fail"
sed 's/\[ \] Untagged/\[ \] [HUMAN] Tagged/' "$tmp/metadata-nested-untagged.md" \
    >"$tmp/metadata-nested-tagged.md"
[ "$(run_personal 'Validate nested acceptance criteria' \
    "$tmp/metadata-nested-tagged.md")" = 0 ] ||
    fail "a canonical two-space nested tagged criterion should pass: $(cat "$tmp/metadata.out")"
cat >"$tmp/metadata-deep-nested.md" <<'BODY'
## Problem

Validate nesting depth.

## Acceptance criteria

- [ ] [CI] Parent criterion
    - [ ] [HUMAN] Four-space nested criterion
BODY
[ "$(run_personal 'Refuse non-canonical nesting depth' \
    "$tmp/metadata-deep-nested.md")" = 1 ] ||
    fail "nesting deeper than the canonical two spaces is outside the profile"
cat >"$tmp/metadata-inline-raw-task.md" <<'BODY'
## Problem

Preserve inline HTML in rendered criteria.

## Acceptance criteria

- [ ] [CI] Preserve the criterion <pre></pre>
BODY
[ "$(run_personal 'Refuse inline raw HTML tasks' \
    "$tmp/metadata-inline-raw-task.md")" = 1 ] ||
    fail "inline raw HTML in a criterion is outside the profile: $(cat "$tmp/metadata.out")"
for invalid_marker in '1234567890. [ ] [CI] Too many marker digits' \
    '-     [ ] [CI] Checkbox rendered as code'; do
    cat >"$tmp/metadata-nonrendered-task.md" <<BODY
## Problem

Reject task syntax that GFM does not render.

## Acceptance criteria

$invalid_marker
BODY
    [ "$(run_personal 'Reject non-rendered task markers' \
        "$tmp/metadata-nonrendered-task.md")" = 1 ] ||
        fail "a non-rendered task marker must fail: $invalid_marker"
done
cat >"$tmp/metadata-indented-code-task.md" <<'BODY'
## Problem

Reject criteria rendered as code.

## Acceptance criteria

- [ ] [CI] Visible criterion
      - [ ] [CI] Hidden as indented code
BODY
[ "$(run_personal 'Reject indented code criteria' \
    "$tmp/metadata-indented-code-task.md")" = 1 ] ||
    fail "task syntax rendered as indented code must not count as a criterion"
{
    printf '%s\n' '## Problem' '' 'Reject empty criteria.' '' '## Acceptance criteria' ''
    printf '%s \n' '- [ ] [CI]'
} >"$tmp/metadata-empty-criterion.md"
[ "$(run_personal 'Reject empty acceptance criteria' \
    "$tmp/metadata-empty-criterion.md")" = 1 ] ||
    fail "a tagged criterion with no descriptive text should fail"

echo "==> metadata: the existing perishable-fact checker is the Verify gate"
[ "$(run_personal 'Cover perishable issue facts' "$perishable_body")" = 1 ] ||
    fail "perishable facts without Verify should fail"
[ "$(run_personal 'Cover perishable issue facts' "$verified_body")" = 0 ] ||
    fail "perishable facts with Verify should pass: $(cat "$tmp/metadata.out")"
cat >"$tmp/metadata-bare-path.md" <<'BODY'
## Problem

The defect is in scripts/example.sh, observed 2026-08-17.

## Acceptance criteria

- [ ] [CI] The regression is covered
BODY
[ "$(run_personal 'Cover bare path observations' "$tmp/metadata-bare-path.md")" = 1 ] ||
    fail "a bare path and observed date without Verify should fail"
cat >"$tmp/metadata-repository-path.md" <<'BODY'
## Problem

component.vue contains the stale behavior.

## Acceptance criteria

- [ ] [CI] The stale behavior is removed
BODY
[ "$(run_personal 'Resolve exact repository paths' \
    "$tmp/metadata-repository-path.md")" = 1 ] ||
    fail "an exact target-checkout path without Verify should fail"
sed 's/component\.vue/[the component](component.vue)/' \
    "$tmp/metadata-repository-path.md" >"$tmp/metadata-linked-repository-path.md"
[ "$(run_personal 'Resolve linked repository paths' \
    "$tmp/metadata-linked-repository-path.md")" = 1 ] ||
    fail "an exact target-checkout path used as a link destination should require Verify"
sed 's/^## Verify$/### Verify/' "$verified_body" >"$tmp/metadata-wrong-verify-level.md"
[ "$(run_personal 'Require the canonical Verify heading' \
    "$tmp/metadata-wrong-verify-level.md")" = 1 ] ||
    fail "a perishable fact with only a noncanonical Verify heading should fail"
cat >"$tmp/metadata-current-no-verify.md" <<'BODY'
## Problem

Preserve a durable invariant.

## Current violation (observed 2026-08-17)

The target is stale.

## Acceptance criteria

- [ ] [CI] The target is refreshed
BODY
[ "$(run_personal 'Require Verify for observed violations' \
    "$tmp/metadata-current-no-verify.md")" = 1 ] ||
    fail "Current violation must require Verify even when rot patterns do not match its prose"
cat >"$tmp/metadata-fenced-comment.md" <<'BODY'
## Problem

```html
<!-- scripts/example.sh:12 currently fails -->
```

## Acceptance criteria

- [ ] [CI] Cover the visible stale citation
BODY
[ "$(run_personal 'Preserve fenced comment literals' \
    "$tmp/metadata-fenced-comment.md")" = 1 ] ||
    fail "a perishable citation inside a fenced comment literal should require Verify"

echo "==> metadata: labels must be known and exclusive families cannot conflict"
[ "$(run_personal 'Reject unknown labels' "$valid_body" --label unknown-label)" = 1 ] ||
    fail "unknown label should fail"
[ "$(run_personal 'Reject conflicting axes' "$valid_body" --label area:skills)" = 1 ] ||
    fail "two area labels should fail"

echo "==> metadata: agent-authored issues require ai-generated and agent-writable labels"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Require issue provenance' --body-file "$valid_body" \
    --agent-authored --label feature --label area:fixture --label layer:none \
    --label domain:fixture)" = 1 ] || fail "missing ai-generated should fail"
[ "$(run_personal 'Respect label writers' "$valid_body" --label sec)" = 1 ] ||
    fail "an agent must not propose a human-only concern"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Allow true concern labels' --body-file "$valid_body" \
    --human-authored --label feature --label area:fixture --inapplicable layer \
    --label domain:fixture --label sec)" = 0 ] ||
    fail "a human-authored draft may carry a true concern: $(cat "$tmp/metadata.out")"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Reject tool-owned authoring state' \
    --body-file "$valid_body" --human-authored --label feature --label area:fixture \
    --inapplicable layer --label domain:fixture --label 'autorelease: pending')" = 1 ] ||
    fail "a human author must not propose a tool-owned label"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Require attributable trusted labels' \
    --body-file "$valid_body" --human-authored --label feature --label area:fixture \
    --inapplicable layer --label domain:fixture --label trusted-review)" = 2 ] ||
    fail "a self-asserted human author cannot authorize a trusted-human label"
grep -q 'actor-verifying trusted-human workflow' "$tmp/metadata.out" ||
    fail "trusted-human refusal should name the required verification path"

echo "==> metadata: manifest open-value families resolve proposed live labels"
: >"$tmp/metadata-gh.log"
_rc=0
METADATA_GH_LOG="$tmp/metadata-gh.log" isolated_metadata "$metadata" \
    --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title '(tests): Allow a live open-value label' \
    --body-file "$valid_body" --human-authored --label feature \
    --label area:fixture --inapplicable layer --label domain:fixture \
    --label type:fix >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "a live open-value label should pass: $(cat "$tmp/metadata.out")"
[ "$(grep -c '^label list ' "$tmp/metadata-gh.log")" = 1 ] ||
    fail "open-value resolution should make one bounded label-list read"
grep -q 'label list.*--repo testowner/testrepo.*--limit 1000.*--json name' \
    "$tmp/metadata-gh.log" || fail "open-value label read must be repo-bound and bounded"
[ "$(run_personal 'Enforce open-value family writers' "$valid_body" --label type:fix)" = 1 ] ||
    fail "an agent must not write a human-only open-value label"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Reject an absent open-value label' \
    --body-file "$valid_body" --human-authored --label feature \
    --label area:fixture --inapplicable layer --label domain:fixture \
    --label type:missing)" = 1 ] || fail "an absent open-value label should remain unknown"

echo "==> metadata: general nonclassification open policy remains a track-work capability"
metadata_open_general="$tmp/metadata-open-general"
mkdir -p "$metadata_open_general"
git -C "$metadata_open_general" init -q
git -C "$metadata_open_general" remote add origin \
    https://github.com/testowner/testrepo.git
jq '.families |= map(
      if .family == "area" then
        .axis = "concern" | .exclusive = false | .open_values = true | .placeholder = "area:<value>" | .values = []
      else . end)' "$metadata_repo/label-registry.json" \
    >"$metadata_open_general/label-registry.json"
_rc=0
PATH="$metadata_stub:$PATH" isolated_metadata "$metadata" --repo testowner/testrepo \
    --repo-root "$metadata_open_general" --owner-type personal \
    --title '(tests): Allow a general open family' --body-file "$valid_body" \
    --human-authored --label feature --label area:fixture \
    --inapplicable layer --label domain:fixture >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 0 ] ||
    fail "track-work should accept a live member of a nonclassification open family: $(cat "$tmp/metadata.out")"

echo "==> metadata: enumerated open members use case-insensitive vocabulary lookup"
metadata_open_enumerated="$tmp/metadata-open-enumerated"
mkdir -p "$metadata_open_enumerated"
git -C "$metadata_open_enumerated" init -q
git -C "$metadata_open_enumerated" remote add origin \
    https://github.com/testowner/testrepo.git
jq '.families |= map(
      if .family == "area" then
        .axis = "concern" | .exclusive = false | .open_values = true | .placeholder = "area:<value>"
      else . end)' "$metadata_repo/label-registry.json" \
    >"$metadata_open_enumerated/label-registry.json"
_rc=0
METADATA_GH_LABELS="$(printf '%s\n' enhancement 'Area:track-work' domain:fixture needs-triage)" \
    PATH="$metadata_stub:$PATH" isolated_metadata "$metadata" --repo testowner/testrepo \
    --repo-root "$metadata_open_enumerated" --owner-type personal \
    --title '(tests): Allow a case-insensitive open member' --body-file "$valid_body" \
    --human-authored --label feature --label 'Area:track-work' \
    --inapplicable layer --label domain:fixture >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 0 ] ||
    fail "an enumerated open member should validate with live casing: $(cat "$tmp/metadata.out")"

echo "==> metadata: a label matching two open-value families is ambiguous, not first-match"
metadata_ambiguous="$tmp/metadata-ambiguous"
mkdir -p "$metadata_ambiguous"
git -C "$metadata_ambiguous" init -q
git -C "$metadata_ambiguous" remote add origin https://github.com/testowner/testrepo.git
jq '.families += [{
      "family": "type-shadow", "prefix": "type",
      "purpose": "Fixture sibling family sharing the type prefix",
      "axis": "meta", "source": "inline", "writers": ["agent"],
      "readers": "fixture", "lifecycle": "durable", "exclusive": false,
      "provision": false, "open_values": true, "placeholder": "type:example",
      "values": []
    }]' "$metadata_repo/label-registry.json" >"$metadata_ambiguous/label-registry.json"
_rc=0
PATH="$metadata_stub:$PATH" isolated_metadata "$metadata" --repo testowner/testrepo \
    --repo-root "$metadata_ambiguous" --owner-type personal \
    --title '(tests): Reject ambiguous open-value prefixes' --body-file "$valid_body" \
    --human-authored --label feature --label area:fixture --inapplicable layer \
    --label domain:fixture --label type:fix >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "an ambiguous open-value label should be indeterminate (got $_rc): $(cat "$tmp/metadata.out")"
grep -q 'matches multiple open-value families' "$tmp/metadata.out" ||
    fail "the refusal should name the ambiguity"
grep -q 'type-override' "$tmp/metadata.out" && grep -q 'type-shadow' "$tmp/metadata.out" ||
    fail "the refusal should name both families"

echo "==> metadata: an enumerated open-value member absent from the live read fails as unknown"
metadata_enumerated="$tmp/metadata-enumerated"
mkdir -p "$metadata_enumerated"
git -C "$metadata_enumerated" init -q
git -C "$metadata_enumerated" remote add origin https://github.com/testowner/testrepo.git
jq '.families |= map(
      if .family == "type-override" then
        .values += [{"value": "stale-member",
                     "description": "Enumerated but absent from the live read"}]
      else . end)' "$metadata_repo/label-registry.json" \
    >"$metadata_enumerated/label-registry.json"
_rc=0
PATH="$metadata_stub:$PATH" isolated_metadata "$metadata" --repo testowner/testrepo \
    --repo-root "$metadata_enumerated" --owner-type personal \
    --title '(tests): Reject absent enumerated open members' --body-file "$valid_body" \
    --human-authored --label feature --label area:fixture --inapplicable layer \
    --label domain:fixture --label type:stale-member >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 1 ] ||
    fail "an enumerated open member missing live should fail as unknown (got $_rc): $(cat "$tmp/metadata.out")"
grep -q "label 'type:stale-member' does not exist" "$tmp/metadata.out" ||
    fail "the absent enumerated open member should be reported as unknown"

echo "==> metadata: the manifest is resolved from the checkout top level, not the subdirectory"
metadata_subdir_root="$tmp/metadata-subdir"
mkdir -p "$metadata_subdir_root/nested/deeper"
git -C "$metadata_subdir_root" init -q
git -C "$metadata_subdir_root" remote add origin https://github.com/testowner/testrepo.git
printf '{not json\n' >"$metadata_subdir_root/label-registry.json"
: >"$tmp/metadata-gh.log"
_rc=0
PATH="$metadata_stub:$PATH" METADATA_GH_LOG="$tmp/metadata-gh.log" \
    isolated_metadata "$metadata" --repo testowner/testrepo --repo-root "$metadata_subdir_root/nested/deeper" \
    --owner-type personal --title '(tests): Resolve the top-level manifest' \
    --body-file "$valid_body" --human-authored --label feature --inapplicable area \
    --inapplicable layer --inapplicable domain >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] ||
    fail "a subdirectory --repo-root must still find (and fail closed on) the top-level manifest (got $_rc)"
[ ! -s "$tmp/metadata-gh.log" ] ||
    fail "a bypassed top-level manifest must not fall through to gh"

echo "==> metadata: a strategy-axis family is authoring-forbidden whatever its prefix"
metadata_strategy="$tmp/metadata-strategy"
mkdir -p "$metadata_strategy"
git -C "$metadata_strategy" init -q
git -C "$metadata_strategy" remote add origin https://github.com/testowner/testrepo.git
jq '.families += [{
      "family": "route-hint", "prefix": "route",
      "purpose": "Fixture strategy family under an unlisted prefix",
      "axis": "strategy", "source": "inline", "writers": ["agent"],
      "readers": "fixture", "lifecycle": "durable", "exclusive": false,
      "provision": false,
      "values": [{"value": "fast", "description": "Fixture routing hint"}]
    }]' "$metadata_repo/label-registry.json" >"$metadata_strategy/label-registry.json"
_rc=0
PATH="$metadata_stub:$PATH" isolated_metadata "$metadata" --repo testowner/testrepo \
    --repo-root "$metadata_strategy" --owner-type personal \
    --title '(tests): Reject renamed strategy families' --body-file "$valid_body" \
    --agent-authored --label feature --label area:fixture --label layer:none \
    --label domain:fixture --label ai-generated --label route:fast \
    >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "a strategy-axis label under a new prefix should fail (got $_rc)"
grep -q "authoring-forbidden 'strategy' axis" "$tmp/metadata.out" ||
    fail "the rejection should name the strategy axis"

echo "==> metadata: needs-triage on a fully decided classification is stale"
[ "$(run_personal 'Reject stale triage labels' "$valid_body" --label needs-triage)" = 1 ] ||
    fail "needs-triage with every axis decided should fail"
grep -q 'needs-triage is derived' "$tmp/metadata.out" ||
    fail "the rejection should name the derived marker contract"

echo "==> metadata: a retired open-family member is not resurrected by its live label"
metadata_retired="$tmp/metadata-retired"
mkdir -p "$metadata_retired"
git -C "$metadata_retired" init -q
git -C "$metadata_retired" remote add origin https://github.com/testowner/testrepo.git
jq '.families |= map(
      if .family == "type-override" then
        .values += [{"value": "fix", "description": "Retired fixture member",
                     "retired": true}]
      else . end)' "$metadata_repo/label-registry.json" \
    >"$metadata_retired/label-registry.json"
_rc=0
PATH="$metadata_stub:$PATH" isolated_metadata "$metadata" --repo testowner/testrepo \
    --repo-root "$metadata_retired" --owner-type personal \
    --title '(tests): Reject retired open members' --body-file "$valid_body" \
    --human-authored --label feature --label area:fixture --inapplicable layer \
    --label domain:fixture --label type:fix >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 1 ] ||
    fail "a retired open-family member should fail even with a live label (got $_rc): $(cat "$tmp/metadata.out")"
grep -q "label 'type:fix' is retired by the manifest" "$tmp/metadata.out" ||
    fail "the rejection should say the label is retired"

echo "==> metadata: a required section holding only an empty fence is empty"
cat >"$tmp/metadata-empty-fence-problem.md" <<'BODY'
## Problem

```sh
```

## Acceptance criteria

- [ ] [CI] Covered
BODY
[ "$(run_personal 'Reject empty fenced sections' \
    "$tmp/metadata-empty-fence-problem.md")" = 1 ] ||
    fail "a Problem section holding only an empty fence should fail"
cat >"$tmp/metadata-fenced-problem.md" <<'BODY'
## Problem

```text
the problem, stated inside a code block
```

## Acceptance criteria

- [ ] [CI] Covered
BODY
[ "$(run_personal 'Accept fenced problem content' \
    "$tmp/metadata-fenced-problem.md")" = 0 ] ||
    fail "a fence with real contents should still count as section content: $(cat "$tmp/metadata.out")"

echo "==> a rot remediation template matches the canonical skeleton"
_out="$(printf 'scripts/foo.sh:42 is stale.' | "$rot" 2>&1 || true)"
grep -q '## Problem' <<<"$_out" ||
    fail "the rot remediation should teach the canonical Problem skeleton"
grep -q '## Acceptance criteria' <<<"$_out" ||
    fail "the rot remediation should include Acceptance criteria"
if grep -q '## Invariant' <<<"$_out"; then
    fail "the rot remediation must not teach the legacy Invariant skeleton"
fi

echo "==> metadata: a concrete record shadowing an open family is ambiguous too"
metadata_shadowed="$tmp/metadata-shadowed"
mkdir -p "$metadata_shadowed"
git -C "$metadata_shadowed" init -q
git -C "$metadata_shadowed" remote add origin https://github.com/testowner/testrepo.git
jq '.families += [{
      "family": "type-concrete",
      "purpose": "Fixture concrete family enumerating a name the open family covers",
      "prefix": "type", "axis": "meta", "source": "inline", "writers": ["agent"],
      "readers": "fixture", "lifecycle": "durable", "exclusive": false,
      "provision": false,
      "values": [{"value": "fix", "description": "Fixture shadowing value"}]
    }]' "$metadata_repo/label-registry.json" >"$metadata_shadowed/label-registry.json"
_rc=0
PATH="$metadata_stub:$PATH" isolated_metadata "$metadata" --repo testowner/testrepo \
    --repo-root "$metadata_shadowed" --owner-type personal \
    --title '(tests): Reject shadowed open-value labels' --body-file "$valid_body" \
    --human-authored --label feature --label area:fixture --inapplicable layer \
    --label domain:fixture --label type:fix >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "an open label shadowed by a concrete family should be indeterminate (got $_rc): $(cat "$tmp/metadata.out")"
grep -q 'no unique policy' "$tmp/metadata.out" ||
    fail "the refusal should say the policy is not unique"
grep -q 'type-concrete' "$tmp/metadata.out" && grep -q 'type-override' "$tmp/metadata.out" ||
    fail "the refusal should name the concrete and open families"

echo "==> metadata: incomplete agent classification fails even with needs-triage"
_rc="$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title '(tests): Keep incomplete classification visible' \
    --body-file "$valid_body" --agent-authored --label feature \
    --label area:fixture --label layer:none --label ai-generated)"
[ "$_rc" = 1 ] || fail "missing domain without needs-triage should fail"
grep -qi 'domain' "$tmp/metadata.out" || fail "the undecided domain axis should be named"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title '(tests): Keep incomplete classification visible' \
    --body-file "$valid_body" --agent-authored --label feature \
    --label area:fixture --label layer:none --label ai-generated \
    --label needs-triage)" = 1 ] ||
    fail "needs-triage must not authorize an incomplete agent draft: $(cat "$tmp/metadata.out")"

echo "==> metadata: human drafts may omit work classification"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title '(tests): Require a work type' --body-file "$valid_body" \
    --human-authored --label area:fixture --inapplicable layer --label domain:fixture)" = 0 ] ||
    fail "human personal draft may omit a work type"
[ "$(run_personal 'Reject stacked work types' "$valid_body" --label task)" = 1 ] ||
    fail "personal repo with two work types should fail"
[ "$(run_organization 'Reject labels in place of Issue Type' "$valid_body" --label feature)" = 1 ] ||
    fail "organization repo with a work-type label should fail"
[ "$(run_metadata --repo testorg/testrepo --repo-root "$metadata_repo" \
    --owner-type organization --title '(tests): Require native Issue Type' --body-file "$valid_body" \
    --human-authored --label area:fixture --inapplicable layer --label domain:fixture)" = 0 ] ||
    fail "human organization draft may omit native Issue Type"
[ "$(PATH="$metadata_stub:$PATH" run_metadata --repo testorg/testrepo \
    --repo-root "$metadata_repo" --owner-type organization \
    --issue-type 'Definitely Not A Real Type' --title '(tests): Validate native Issue Types' \
    --body-file "$valid_body" --human-authored --label area:fixture --inapplicable layer \
    --label domain:fixture)" = 1 ] || fail "unknown native Issue Type should fail"

echo "==> metadata: authoring-time strategy, routing, claim, and Foreman labels are forbidden"
for label in rigor:deep tier:apex tier:implementer:frontier strategy:plan method:plan priority:high effort:m tier:pinned claim:gpt foreman:approved agent:codex; do
    [ "$(run_personal 'Reject authoring-time control labels' "$valid_body" --label "$label")" = 1 ] ||
        fail "$label should be forbidden during authoring"
    grep -qF "$label" "$tmp/metadata.out" || fail "the rejection should name $label"
done

echo "==> metadata: suggestion spelling alone is no longer an execution-control ban"
metadata_retired_prefix="$tmp/metadata-retired-prefix"
mkdir -p "$metadata_retired_prefix"
git -C "$metadata_retired_prefix" init -q
git -C "$metadata_retired_prefix" remote add origin https://github.com/testowner/testrepo.git
jq '.families |= map(select(.prefix != "suggest" and .prefix != "priority"))
    | .families += [{
      "family": "ordinary-suggestion", "purpose": "Fixture ordinary metadata",
      "prefix": "suggest", "axis": "meta", "source": "inline",
      "writers": ["agent"], "readers": "fixture", "lifecycle": "durable",
      "exclusive": false, "provision": false,
      "values": [{"value": "fixture", "description": "Ordinary fixture label"}]
    }, {
      "family": "human-priority", "purpose": "Fixture human metadata",
      "prefix": "priority", "axis": "meta", "source": "inline",
      "writers": ["human", "agent"], "readers": "fixture", "lifecycle": "durable",
      "exclusive": false, "provision": false,
      "values": [{"value": "high", "description": "Human priority"}]
    }]' "$metadata_repo/label-registry.json" >"$metadata_retired_prefix/label-registry.json"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_retired_prefix" \
    --owner-type personal --title 'Allow ordinary label policy' --body-file "$valid_body" \
    --agent-authored --label feature --label area:none --label layer:none --label domain:none \
    --label impact:medium --label risk:low --label complexity:s --label ai-generated \
    --label suggest:fixture)" = 0 ] || fail "suggest spelling must defer to ordinary label policy: $(cat "$tmp/metadata.out")"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_retired_prefix" \
    --owner-type personal --title 'Keep priority human owned' --body-file "$valid_body" \
    --agent-authored --label priority:high)" = 1 ] || fail "hostile agent grant cannot authorize Priority"
grep -q 'forbidden authoring-time family' "$tmp/metadata.out" ||
    fail "the independent never-list must reject Priority"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_retired_prefix" \
    --owner-type personal --title 'Allow human priority intake' --body-file "$valid_body" \
    --human-authored --label priority:high)" = 0 ] || fail "valid Priority proposal is human-only"

echo "==> metadata: an absent manifest falls back to one bounded label read"
: >"$tmp/metadata-gh.log"
_rc=0
PATH="$metadata_stub:$PATH" METADATA_GH_LOG="$tmp/metadata-gh.log" \
    isolated_metadata "$metadata" --repo fallback/repo --repo-root "$metadata_fallback" \
    --owner-type personal --title '(tests): Validate fallback metadata' \
    --body-file "$valid_body" --agent-authored --work-type-label enhancement \
    --label area:fixture --label layer:none --label domain:fixture \
    --label ai-generated --label impact:medium --label risk:low \
    --label complexity:s >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "fallback draft should pass: $(cat "$tmp/metadata.out")"
[ "$(grep -c '^label list ' "$tmp/metadata-gh.log")" = 2 ] ||
    fail "fallback uses one ordinary vocabulary read and one shared classification read"
grep -q 'label list.*--repo fallback/repo.*--limit 1000.*--json name' "$tmp/metadata-gh.log" ||
    fail "fallback label read must be repo-bound and bounded"

echo "==> metadata: no-manifest filing marker still requires live provisioning"
[ "$(METADATA_GH_LABELS=$'enhancement\narea:fixture\nlayer:none\ndomain:fixture\nai-generated\nimpact:medium\nrisk:low\ncomplexity:s' \
    run_metadata --repo fallback/repo --repo-root "$metadata_fallback" \
    --owner-type personal --title 'Require fallback filing marker' --body-file "$valid_body" \
    --agent-authored --work-type-label enhancement --label area:fixture \
    --label layer:none --label domain:fixture --label ai-generated \
    --label impact:medium --label risk:low --label complexity:s)" = 1 ] ||
    fail "no-manifest fallback must refuse an unprovisioned filing marker"
grep -q "filing marker 'needs-triage' is not provisioned" "$tmp/metadata.out" ||
    fail "no-manifest marker refusal must explain provisioning"

echo "==> metadata: a manifest granting the collector labels lets an agent file a collector"
metadata_collector="$tmp/metadata-collector"
mkdir -p "$metadata_collector"
git -C "$metadata_collector" init -q
git -C "$metadata_collector" remote add origin https://github.com/testowner/testrepo.git
# The harmon-init families that carry the collector pair: initiative (epic,
# umbrella; exclusive) and human-work (human), both writable by agents.
jq '.families |= map(select(.family != "human-work" and .family != "initiative"))
    | .families += [
      {"family":"initiative","prefix":null,"purpose":"Parent issue horizon.",
       "axis":"meta","source":"inline","writers":["human","agent"],
       "readers":"humans","lifecycle":"durable","exclusive":true,"provision":true,
       "color":"8250DF","values":[
         {"value":"epic","description":"Time-bound parent"},
         {"value":"umbrella","description":"Open-ended parent or collector"}]},
      {"family":"human-work","prefix":null,"purpose":"Human-only work.",
       "axis":"meta","source":"inline","writers":["human","agent"],
       "readers":"humans","lifecycle":"durable","exclusive":false,"provision":true,
       "color":"FBCA04","values":[
         {"value":"human","description":"Human-only work"}]}
    ]' "$metadata_repo/label-registry.json" >"$metadata_collector/label-registry.json"
collector_body="$tmp/metadata-collector.md"
cat >"$collector_body" <<'BODY'
## Problem

Collect the human verification owed for the fixture release.

## Acceptance criteria

- [ ] [HUMAN] Try the fixture release by hand (from #12)

## Provenance

Collector scope: repository
BODY
collector_run() {
    METADATA_RAW_TITLE=1 run_metadata --repo testowner/testrepo \
        --repo-root "$metadata_collector" --owner-type personal \
        --title '(QA): Verify the fixture release end to end' \
        --body-file "$collector_body" --agent-authored --label task \
        --label area:fixture --label layer:none --label domain:fixture \
        --label ai-generated --label impact:medium --label risk:low \
        --label complexity:s "$@"
}
[ "$(collector_run --label human --label umbrella)" = 0 ] ||
    fail "a manifest-backed agent collector should pass: $(cat "$tmp/metadata.out")"
[ "$(collector_run --label human --label umbrella --label epic)" = 1 ] ||
    fail "umbrella and epic share the exclusive initiative family and must not combine"

echo "==> metadata: no-registry human work and collectors permit agents, and require their labels"
export METADATA_GH_LABELS
METADATA_GH_LABELS="$(printf '%s\n' task area:fixture layer:none domain:fixture \
    ai-generated needs-triage human umbrella impact:medium risk:low complexity:s)"
fallback_human_args=(--repo fallback/repo --repo-root "$metadata_fallback"
    --owner-type personal --agent-authored --work-type-label task
    --label area:fixture --label layer:none --label domain:fixture
    --label ai-generated --label impact:medium --label risk:low --label complexity:s)
[ "$(run_metadata "${fallback_human_args[@]}" --title 'Approve human access' \
    --body-file "$human_body" --label human)" = 0 ] ||
    fail "no-registry agent human-majority draft must pass with human: $(cat "$tmp/metadata.out")"
[ "$(run_metadata "${fallback_human_args[@]}" --title 'Approve human access' \
    --body-file "$human_body")" = 1 ] ||
    fail "no-registry human-majority draft must fail without human"
grep -q "requires label 'human'" "$tmp/metadata.out" || fail "missing human must be the refusal"
[ "$(METADATA_RAW_TITLE=1 run_metadata "${fallback_human_args[@]}" \
    --title '(QA): Verify the fixture release end to end' --body-file "$valid_body" \
    --label human --label umbrella)" = 0 ] ||
    fail "no-registry agent collector must pass with both labels: $(cat "$tmp/metadata.out")"
for missing in human umbrella; do
    keep=human
    [ "$missing" != human ] || keep=umbrella
    [ "$(METADATA_RAW_TITLE=1 run_metadata "${fallback_human_args[@]}" \
        --title '(QA): Verify the fixture release end to end' --body-file "$valid_body" \
        --label "$keep")" = 1 ] || fail "no-registry collector must require $missing"
    grep -q "a collector requires '$missing'" "$tmp/metadata.out" ||
        fail "collector refusal must name $missing"
done
unset METADATA_GH_LABELS

echo "==> metadata: forbidden fallback families are case-insensitive"
_rc=0
PATH="$metadata_stub:$PATH" isolated_metadata "$metadata" --repo fallback/repo \
    --repo-root "$metadata_fallback" --owner-type personal \
    --title '(tests): Reject authoring controls' --body-file "$valid_body" \
    --agent-authored --work-type-label 'Rigor:deep' --label area:fixture \
    --label layer:none --label domain:fixture --label ai-generated \
    >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "mixed-case forbidden family should exit 1 (got $_rc)"
grep -qF 'Rigor:deep' "$tmp/metadata.out" || fail "forbidden-family error should name the label"

echo "==> metadata: pipe-bearing fallback labels cannot forge writer records"
_rc=0
METADATA_GH_LABELS="$(printf '%s\n' enhancement area:fixture domain:fixture \
    ai-generated sec 'sec|concern|concern|human,agent|false')" \
    isolated_metadata "$metadata" --repo fallback/repo --repo-root "$metadata_fallback" \
    --owner-type personal --title '(tests): Reject forged fallback writers' \
    --body-file "$valid_body" --agent-authored --work-type-label enhancement \
    --label area:fixture --label layer:none --label domain:fixture \
    --label ai-generated --label sec >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "a pipe-bearing live label must not forge an agent writer record"
grep -q "label 'sec' is not writable by an agent" "$tmp/metadata.out" ||
    fail "the real human-only fallback record should control writer validation"

echo "==> metadata: an invalid present manifest fails closed without a gh fallback"
printf '{not json\n' >"$metadata_fallback/label-registry.json"
: >"$tmp/metadata-gh.log"
_rc=0
PATH="$metadata_stub:$PATH" METADATA_GH_LOG="$tmp/metadata-gh.log" \
    isolated_metadata "$metadata" --repo fallback/repo --repo-root "$metadata_fallback" \
    --owner-type personal --title '(tests): Reject an invalid manifest' \
    --body-file "$valid_body" --human-authored --label feature --inapplicable area \
    --inapplicable layer --inapplicable domain >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "invalid present manifest should exit 2 (got $_rc)"
[ ! -s "$tmp/metadata-gh.log" ] || fail "invalid manifest must not fall through to gh"

echo "==> metadata: a structurally invalid present manifest also fails closed"
jq '.families[0].writers = "agent"' label-registry.json >"$metadata_fallback/label-registry.json"
: >"$tmp/metadata-gh.log"
_rc=0
PATH="$metadata_stub:$PATH" METADATA_GH_LOG="$tmp/metadata-gh.log" \
    isolated_metadata "$metadata" --repo fallback/repo --repo-root "$metadata_fallback" \
    --owner-type personal --title '(tests): Reject an invalid manifest shape' \
    --body-file "$valid_body" --human-authored --label feature --inapplicable area \
    --inapplicable layer --inapplicable domain >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "structurally invalid manifest should exit 2 (got $_rc)"
[ ! -s "$tmp/metadata-gh.log" ] || fail "structural failure must not fall through to gh"

echo "==> metadata: incomplete and duplicate-value manifests fail closed"
for mutation in missing-required duplicate-value; do
    case "$mutation" in
    missing-required)
        jq 'del(.families[0].readers)' label-registry.json \
            >"$metadata_fallback/label-registry.json"
        ;;
    duplicate-value)
        jq '.families[0].values += [(.families[0].values[0] | .writers = ["agent"])]' \
            label-registry.json >"$metadata_fallback/label-registry.json"
        ;;
    esac
    _rc=0
    isolated_metadata "$metadata" --repo fallback/repo --repo-root "$metadata_fallback" \
        --owner-type personal --title '(tests): Reject invalid manifest records' \
        --body-file "$valid_body" --human-authored --label feature \
        --inapplicable area --inapplicable layer --inapplicable domain \
        >"$tmp/metadata.out" 2>&1 || _rc=$?
    [ "$_rc" = 2 ] || fail "$mutation manifest should exit 2 (got $_rc)"
done

echo "==> metadata: the portless ssh.github.com remote form binds the checkout"
# AGENTS.md documents four GitHub SSH remote spellings; the port-443 and
# portless ssh.github.com forms are distinct and both must normalize.
metadata_sshport="$tmp/metadata-sshport"
mkdir -p "$metadata_sshport"
git -C "$metadata_sshport" init -q
git -C "$metadata_sshport" remote add origin 'ssh://git@ssh.github.com/testowner/testrepo.git'
cp "$metadata_repo/label-registry.json" "$metadata_sshport/label-registry.json"
[ "$(PATH="$metadata_stub:$PATH" run_metadata --repo testowner/testrepo \
    --repo-root "$metadata_sshport" --owner-type personal \
    --title '(tests): Bind portless ssh remotes' --body-file "$valid_body" \
    --human-authored --label feature --label area:fixture --inapplicable layer \
    --label domain:fixture)" = 0 ] ||
    fail "a portless ssh.github.com remote should bind: $(cat "$tmp/metadata.out")"

echo "==> guidance: the portless ssh.github.com remote form binds the checkout"
guidance_sshport="$("$guidance" --repo testowner/testrepo --repo-root "$metadata_sshport")" ||
    fail "guidance should bind a portless ssh.github.com remote"
printf '%s\n' "$guidance_sshport" |
    jq -se 'any(.[]; .label == "area:fixture")' >/dev/null ||
    fail "guidance should render from a portless ssh.github.com remote"

echo "==> metadata: the checkout remote must match the requested repository"
_rc=0
isolated_metadata "$metadata" --repo another/repo --repo-root "$metadata_repo" \
    --owner-type personal --title '(tests): Bind the target checkout' --body-file "$valid_body" \
    --human-authored --label feature --inapplicable area --inapplicable layer \
    --inapplicable domain >"$tmp/metadata.out" 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "mismatched repo-root should exit 2 (got $_rc)"

echo "==> metadata: help documents both owner-type examples and bad usage exits 2"
help="$(isolated_metadata "$metadata" --help 2>&1 || true)"
grep -q 'Personal-account example' <<<"$help" || fail "help needs a personal example"
grep -q 'Organization example' <<<"$help" || fail "help needs an organization example"
[ "$(run_metadata --repo testowner/testrepo --title x --body-file "$valid_body" \
    --owner-type personal --human-authored --label feature)" = 2 ] ||
    fail "missing repo-root should exit 2"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Require explicit authorship' --body-file "$valid_body" \
    --label feature --label area:fixture --inapplicable layer \
    --label domain:fixture)" = 2 ] || fail "omitted author type should exit 2"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" \
    --owner-type personal --title 'Reject conflicting authorship' --body-file "$valid_body" \
    --agent-authored --human-authored --label feature --label area:fixture \
    --label layer:none --label domain:fixture --label ai-generated)" = 2 ] ||
    fail "conflicting author types should exit 2"

echo "==> metadata: delegation guidance preserves the concrete authoring contract"
for checker_path in \
    './ai/skills/universal/track-work/assets/check-issue-metadata.sh:*' \
    './.agents/skills/track-work/assets/check-issue-metadata.sh:*' \
    './.claude/skills/track-work/assets/check-issue-metadata.sh:*'; do
    grep -qF "Bash($checker_path)" ai/skills/universal/track-work/SKILL.md ||
        fail "skill frontmatter must allow the portable checker path $checker_path"
done
for doc in ai/skills/universal/track-work/SKILL.md \
    ai/skills/universal/track-work/references/issue-authoring.md; do
    normalized_doc="$(tr '\n' ' ' <"$doc")"
    grep -qi 'target repository' <<<"$normalized_doc" ||
        fail "$doc must carry the target repository"
    grep -qi 'title and body contract' <<<"$normalized_doc" ||
        fail "$doc must carry the title and body contract"
    grep -qi 'concrete labels or explicit *inapplicability' <<<"$normalized_doc" ||
        fail "$doc must carry concrete labels or explicit inapplicability"
    grep -qi 'created issue number' <<<"$normalized_doc" ||
        fail "$doc must require the created issue number"
    grep -qi 'unable to decide.*metadata' <<<"$normalized_doc" ||
        fail "$doc must define metadata uncertainty"
done

# --- local issue preflight receipts ----------------------------------------
receipt_verifier="$PWD/ai/skills/universal/track-work/assets/verify-issue-receipt.sh"
receipt_dir="$metadata_repo/.git/track-work/receipts"
run_receipt() {
    _rc=0
    GH_REPO="" GH_HOST="github.com" "$receipt_verifier" --repo-root "$metadata_repo" "$@" \
        >"$tmp/receipt.out" 2>&1 || _rc=$?
    echo "$_rc"
}
receipt_create=(gh issue create --repo testowner/testrepo --title '(tests): Receipt contract'
    --body-file "$valid_body" --label 'feature,area:fixture,layer:none,domain:fixture'
    --label ' ai-generated,impact:medium,risk:low,complexity:s,feature ')
assert_receipt_refusal() {
    [ "$(run_receipt "$@")" = 1 ] || fail "receipt must refuse: $(cat "$tmp/receipt.out")"
    grep -qF 'check-issue-metadata.sh' "$tmp/receipt.out" || fail "refusal must name preflight"
    grep -qF -- '--repo testowner/testrepo' "$tmp/receipt.out" || fail "refusal must bind repo"
    grep -qF -- "$receipt_dir" "$tmp/receipt.out" || fail "refusal must name searched receipt directory"
    assert_suggested_preflight "$@"
}
assert_suggested_preflight() {
    python3 - "$tmp/receipt.out" "$@" <<'PY_SUGGESTION' || fail "suggested preflight must preserve the refused draft"
import pathlib, shlex, sys

output = pathlib.Path(sys.argv[1]).read_text()
line = next(line.strip() for line in output.splitlines()
            if line.startswith('  ') and 'check-issue-metadata.sh' in line)
suffix = ' --agent-authored (or --human-authored)'
assert line.endswith(suffix), line
suggestion = shlex.split(line[:-len(suffix)])

def fields(args, split_labels):
    values, labels = {'--title': '<current-title>', '--body-file': '<draft-file>'}, set()
    for index, token in enumerate(args):
        if token in ('--title', '--body-file'):
            values[token] = args[index + 1]
        elif token == '--label':
            value = args[index + 1]
            labels.update(label.strip() for label in (value.split(',') if split_labels else [value])
                          if label.strip())
    return values, labels

expected, labels = fields(sys.argv[2:], True)
actual, suggested_labels = fields(suggestion, False)
assert actual == expected, (actual, expected)
assert suggested_labels == labels, (suggested_labels, labels)
if 'needs-triage' in labels:
    assert ('An --agent-authored preflight omits --label needs-triage (it is derived; '
            'pass --inapplicable <axis> instead), while a --human-authored preflight keeps it.') in output
PY_SUGGESTION
}
echo "==> receipts: missing, failing and partial preflights cannot authorize filing"
rm -rf "$receipt_dir"
assert_receipt_refusal -- "${receipt_create[@]}"
[ "$(run_personal 'Receipt contract' "$perishable_body")" = 1 ] || fail "invalid body must fail"
[ ! -e "$receipt_dir" ] || fail "failed validation must not write a receipt"
[ "$(run_metadata --title-only --title 'Receipt contract')" = 0 ] || fail "title-only must pass"
[ "$(run_metadata --required-axes --repo testowner/testrepo --repo-root "$metadata_repo")" = 0 ] || fail "axis discovery must pass"
isolated_metadata "$metadata" --help >/dev/null
[ ! -e "$receipt_dir" ] || fail "partial and help modes must not write receipts"

echo "==> receipts: persistence failures preserve a passing validation verdict"
non_git_receipt_cwd="$tmp/non-git-receipt-cwd"
readonly_receipt_cwd="$tmp/readonly-receipt-cwd"
mkdir -p "$non_git_receipt_cwd" "$readonly_receipt_cwd"
git -C "$readonly_receipt_cwd" init -q
: >"$readonly_receipt_cwd/.git/track-work"
for receipt_cwd in "$non_git_receipt_cwd" "$readonly_receipt_cwd"; do
    (
        isolated_metadata() (
            cd "$receipt_cwd" || exit 125
            "$@"
        )
        [ "$(run_personal 'Persistence failure' "$valid_body")" = 0 ] || fail "persistence failure must preserve validation success"
        grep -qF 'warning: no local receipt written:' "$tmp/metadata.out" || fail "missing persistence warning"
        grep -qF 'the guard will refuse the create until a writable checkout re-runs the preflight' "$tmp/metadata.out" || fail "missing recovery advice"
        if grep -qF Traceback "$tmp/metadata.out"; then fail "persistence failure must not print a traceback"; fi
        if [ "$receipt_cwd" = "$non_git_receipt_cwd" ]; then
            grep -qiF 'not a git repository' "$tmp/metadata.out" || fail "warning must explain non-git cwd"
        else
            grep -qF 'Not a directory' "$tmp/metadata.out" || fail "warning must explain nondirectory receipt parent"
        fi
    ) || fail "persistence failure regression"
done
[ -f "$readonly_receipt_cwd/.git/track-work" ] || fail "blocked receipt parent must remain a regular file"

echo "==> receipts: unavailable or unstartable Python preserves the preflight verdict"
no_python_bin="$tmp/no-python-bin"
mkdir -p "$no_python_bin"
for receipt_tool in bash jq git dirname tr awk sort paste uniq comm mktemp cp cat rm grep sed wc cut head tail find readlink date basename realpath; do
    receipt_tool_path="$(command -v "$receipt_tool")"
    ln -s "$receipt_tool_path" "$no_python_bin/$receipt_tool"
done
[ ! -e "$no_python_bin/python3" ] || fail "missing-Python fixture must not provide Python"
for receipt_python_mode in missing unstartable; do
    if [ "$receipt_python_mode" = unstartable ]; then
        printf '#!/bin/sh\nexit 126\n' >"$no_python_bin/python3"
        chmod +x "$no_python_bin/python3"
    fi
    [ "$(PATH="$metadata_stub:$no_python_bin" run_personal 'Python unavailable' "$valid_body")" = 0 ] || fail "Python failure must preserve validation success: $(cat "$tmp/metadata.out")"
    grep -qF 'no local receipt written:' "$tmp/metadata.out" || fail "Python failure must warn"
    grep -qF 'receipt interpreter failed' "$tmp/metadata.out" || fail "Python failure must name interpreter failure"
done
[ "$(run_personal $'Receipt invalid UTF-8 \xff' "$valid_body")" = 0 ] || fail "receipt key encoding failure must preserve validation success"
grep -qF 'no local receipt written:' "$tmp/metadata.out" || fail "receipt key encoding failure must warn"
if grep -qF Traceback "$tmp/metadata.out"; then fail "receipt key encoding failure must not traceback"; fi

echo "==> receipts: full agent validation writes the canonical exact-draft key"
[ "$(run_personal 'Receipt contract' "$valid_body")" = 0 ] || fail "agent receipt preflight failed"
receipt_file="$(
    python3 - "$receipt_dir" "$valid_body" <<'PY_RECEIPT'
import hashlib, json, pathlib, sys
value = dict(repo='testowner/testrepo', title='(tests): Receipt contract',
             body_sha256=hashlib.sha256(pathlib.Path(sys.argv[2]).read_bytes()).hexdigest(),
             labels=sorted(['feature', 'area:fixture', 'layer:none', 'domain:fixture',
                            'ai-generated', 'impact:medium', 'risk:low', 'complexity:s']))
key = hashlib.sha256(json.dumps(value, sort_keys=True, ensure_ascii=False,
                               separators=(',', ':')).encode()).hexdigest()
p = pathlib.Path(sys.argv[1]) / (key + '.json')
assert json.loads(p.read_text())['draft'] == value
print(p)
PY_RECEIPT
)" || fail "receipt key must hash canonical draft"
[ "$(run_receipt -- "${receipt_create[@]}")" = 0 ] || fail "matching comma-joined labels must pass"
[ "$(run_receipt -- "${receipt_create[@]}")" = 0 ] || fail "receipt must remain reusable"
receipt_empty_rc=0
GH_REPO="" GH_HOST="" "$receipt_verifier" --repo-root "$metadata_repo" -- "${receipt_create[@]}" \
    >"$tmp/receipt.out" 2>&1 || receipt_empty_rc=$?
[ "$receipt_empty_rc" = 2 ] || fail "empty GH_HOST must be refused"
grep -qF 'GH_HOST must not be empty' "$tmp/receipt.out" || fail "empty GH_HOST refusal must name the cause"
for receipt_op in edit-covered edit-label create-help edit-help; do
    case "$receipt_op" in
    edit-covered)
        receipt_args=(gh issue edit 10 --repo testowner/testrepo --title 'Receipt contract')
        expected_rc=2
        ;;
    edit-label)
        receipt_args=(gh issue edit 10 --repo testowner/testrepo --add-label feature)
        expected_rc=3
        ;;
    create-help)
        receipt_args=(gh issue create --help)
        expected_rc=3
        ;;
    edit-help)
        receipt_args=(gh issue edit --help)
        expected_rc=3
        ;;
    esac
    receipt_empty_rc=0
    GH_REPO="" GH_HOST="" "$receipt_verifier" --repo-root "$metadata_repo" -- "${receipt_args[@]}" \
        >"$tmp/receipt.out" 2>&1 || receipt_empty_rc=$?
    [ "$receipt_empty_rc" = "$expected_rc" ] || fail "empty GH_HOST: $receipt_op returned $receipt_empty_rc, expected $expected_rc"
done

echo "==> receipts: guarded fleet provisioning yields writable report bodies"
fleet_epic="$tmp/fleet-epic.md"
fleet_tracking="$tmp/fleet-tracking.md"
fleet_title='Provision fleet report'
fleet_labels='feature,area:fixture,layer:none,domain:fixture,ai-generated,impact:medium,risk:low,complexity:s'
fleet_create=(gh issue create --repo testowner/testrepo --title "(tests): $fleet_title" --label "$fleet_labels")
[ "$(run_personal "$fleet_title" "$valid_body")" = 0 ] ||
    fail "unmarked epic must pass authoring: $(cat "$tmp/metadata.out")"
[ "$(run_receipt -- "${fleet_create[@]}" --body-file "$valid_body")" = 0 ] ||
    fail "unmarked epic must have a create receipt"
for section in fleet repository; do
    draft="$fleet_epic"
    receipt_command=(gh issue edit 10 --repo testowner/testrepo)
    if [ "$section" = repository ]; then
        draft="$fleet_tracking"
        receipt_command=("${fleet_create[@]}")
    fi
    cp "$valid_body" "$draft"
    printf '\n<!-- fleet-report:testowner/testrepo#10:%s:begin -->\n<!-- fleet-report:testowner/testrepo#10:%s:end -->\n' \
        "$section" "$section" >>"$draft"
    [ "$(run_receipt -- "${receipt_command[@]}" --body-file "$draft")" = 1 ] ||
        fail "$section marker draft must require a new receipt"
    [ "$(run_personal "$fleet_title" "$draft")" = 0 ] ||
        fail "$section marker draft must pass authoring: $(cat "$tmp/metadata.out")"
    [ "$(run_receipt -- "${receipt_command[@]}" --body-file "$draft")" = 0 ] ||
        fail "$section marker draft must have a matching receipt"
done
bash ai/skills/repo/standardize-repo/assets/test-fleet-report.sh "$fleet_epic" "$fleet_tracking" ||
    fail "fleet report must write the receipt-verified bodies"

echo "==> metadata: only reporter-shaped HTML comments are accepted"
fleet_digest="$(printf '%064d' 0)"
fleet_marker='<!-- fleet-report:testowner/testrepo#10:fleet:begin -->'
fleet_suffix="<!-- fleet-human:$fleet_digest -->"
collector="$tmp/fleet-collector.md"
sed "s/The metadata checker accepts this draft/& $fleet_suffix/" "$valid_body" >"$collector"
[ "$(run_personal 'Collector marker' "$collector")" = 0 ] ||
    fail "collector task marker must pass authoring: $(cat "$tmp/metadata.out")"
for invalid in \
    "inline $fleet_marker" "  $fleet_marker" "$fleet_marker extra" \
    '<!-- fleet-report:testowner#10:fleet:begin -->' \
    '<!-- fleet-report:Testowner/testrepo#10:fleet:begin -->' \
    '<!-- fleet-report:x/y --> z <!-- testowner/testrepo#10:fleet:begin -->' \
    '<!-- fleet-report:testowner/testrepo#0:fleet:begin -->' \
    '<!-- fleet-report:testowner/testrepo#10:collector:begin -->' \
    '<!-- fleet-report:testowner/testrepo#10:fleet:open -->' \
    "$fleet_suffix" "Visible prose $fleet_suffix" "- [ ] $fleet_suffix" "- [ ] Text $fleet_suffix extra" \
    "- [ ] Text <!-- fleet-human:${fleet_digest}0 -->" \
    "- [ ] Text <!-- fleet-human:${fleet_digest%0} -->" \
    "- [ ] Text <!-- hidden --> $fleet_suffix"; do
    cp "$valid_body" "$collector"
    printf '\n%s\n' "$invalid" >>"$collector"
    [ "$(run_personal 'Refuse malformed marker' "$collector")" = 1 ] ||
        fail "authoring must refuse $invalid"
    grep -qF 'HTML comment or declaration' "$tmp/metadata.out" ||
        fail "refusal must identify the invalid comment: $(cat "$tmp/metadata.out")"
done

echo "==> metadata: hidden markers cannot supply required visible content"
for empty_content in problem criterion fence; do
    case "$empty_content" in
    problem)
        sed "s|Make issue metadata deterministic before creation\.|$fleet_marker|" "$valid_body" >"$collector"
        diagnostic='problem section is empty'
        ;;
    criterion)
        sed "s/The metadata checker accepts this draft/$fleet_suffix/" "$valid_body" >"$collector"
        diagnostic='every acceptance criterion needs nonempty text'
        ;;
    fence)
        awk '/^Make issue metadata deterministic before creation\.$/ { print "```\n```"; next } { print }' \
            "$valid_body" >"$collector"
        diagnostic='problem section is empty'
        ;;
    esac
    [ "$(run_personal "Refuse empty $empty_content" "$collector")" = 1 ] ||
        fail "hidden or empty $empty_content must not supply required content"
    grep -qF "$diagnostic" "$tmp/metadata.out" ||
        fail "empty $empty_content must be diagnosed: $(cat "$tmp/metadata.out")"
done

assert_receipt_refusal -- "${receipt_create[@]}" --label human
assert_receipt_refusal -- "${receipt_create[@]}" --label needs-triage
cp "$valid_body" "$tmp/receipt-edited.md"
printf '\nEdited bytes.\n' >>"$tmp/receipt-edited.md"
assert_receipt_refusal -- gh issue create --repo testowner/testrepo --title '(tests): Receipt contract' \
    --body-file "$tmp/receipt-edited.md"
assert_receipt_refusal --max-age-seconds 0 -- "${receipt_create[@]}"
grep -qF 'no fresh matching receipt; run the full preflight with the same draft bytes' "$tmp/receipt.out" || fail "zero-age refusal must explain the missing fresh receipt"
python3 - "$receipt_file" <<'PY_RECEIPT'
import json, pathlib, sys, time
p = pathlib.Path(sys.argv[1]); d = json.loads(p.read_text())
d['validated_at'] = time.time() - 3601
p.write_text(json.dumps(d))
PY_RECEIPT
assert_receipt_refusal -- "${receipt_create[@]}"
[ "$(run_personal 'Receipt contract' "$valid_body")" = 0 ] || fail "refresh must pass"

echo "==> receipts: gh globals and aliases are covered"
for prefix in 'gh -R testowner/testrepo issue create' 'gh issue -R testowner/testrepo create' \
    'gh -R=testowner/testrepo issue create' 'gh issue --repo=testowner/testrepo create' \
    'gh issue new --repo testowner/testrepo'; do
    read -r -a invocation <<<"$prefix"
    [ "$(run_receipt -- "${invocation[@]}" "${receipt_create[@]:5}")" = 0 ] ||
        fail "global or alias create must match: $prefix: $(cat "$tmp/receipt.out")"
done
[ "$(run_receipt -- gh issue create --repo testowner/testrepo --title -h --body-file "$valid_body")" = 1 ] ||
    fail "a help token used as a title value must require a receipt"
for operation in list ls view status close reopen comment develop transfer pin unpin lock unlock delete; do
    [ "$(run_receipt -- gh issue "$operation" 12)" = 3 ] || fail "known issue operation must be uncovered: $operation"
done
[ "$(run_receipt -- gh issue edit 12)" = 2 ] || fail "field-less edit must be interactive"
[ "$(run_receipt -- gh issue edit 12 --repo testowner/testrepo)" = 2 ] || fail "repo-only edit must be interactive"
[ "$(run_receipt -- gh issue edit 12 --add-label feature)" = 3 ] || fail "label-only edit must be uncovered"
[ "$(run_receipt -- gh issue create --help)" = 3 ] || fail "help flag must be uncovered"
[ "$(run_receipt -- "${receipt_create[@]}" --recover fixture)" = 2 ] || fail "recovered create must be unclassifiable"
[ "$(run_receipt -- gh issue unknown-write --title x)" = 2 ] || fail "unknown issue operation must fail closed"
[ "$(run_receipt --write --repo-root "$metadata_repo")" = 2 ] || fail "receipt writer must not be a CLI mode"

echo "==> receipts: CSV label values match gh's quoted and comma-joined forms"
write_csv_receipt() {
    python3 - "$receipt_file" "$@" <<'PY_CSV_RECEIPT'
import hashlib, json, pathlib, sys, time
source = pathlib.Path(sys.argv[1])
document = json.loads(source.read_text())
document['draft']['labels'] = sorted(sys.argv[2:])
document['validated_at'] = time.time()
key = hashlib.sha256(json.dumps(document['draft'], sort_keys=True, ensure_ascii=False,
                               separators=(',', ':')).encode()).hexdigest()
(source.parent / (key + '.json')).write_text(json.dumps(document))
PY_CSV_RECEIPT
}
write_csv_receipt 'foo,bar'
[ "$(run_receipt -- gh issue create --repo testowner/testrepo --title '(tests): Receipt contract' \
    --body-file "$valid_body" --label '"foo,bar"')" = 0 ] || fail "quoted CSV must name one comma-bearing label"
[ "$(run_receipt -- gh issue create --repo testowner/testrepo --title '(tests): Receipt contract' \
    --body-file "$valid_body" --label 'foo,bar')" = 1 ] || fail "one comma-bearing label cannot authorize two labels"
write_csv_receipt a b
[ "$(run_receipt -- gh issue create --repo testowner/testrepo --title '(tests): Receipt contract' \
    --body-file "$valid_body" --label a,b)" = 0 ] || fail "ordinary CSV must name two labels"
[ "$(run_receipt -- gh issue create --repo testowner/testrepo --title '(tests): Receipt contract' \
    --body-file "$valid_body" --label '"unterminated')" = 2 ] || fail "malformed CSV must be indeterminate"
grep -qF 'malformed label CSV' "$tmp/receipt.out" || fail "malformed CSV must explain the failure"

echo "==> receipts: attached shorthand values match separated options"
[ "$(run_receipt -- gh issue create -Rtestowner/testrepo '-t(tests): Receipt contract' \
    "-F$valid_body" -lfeature,area:fixture,layer:none,domain:fixture,ai-generated,impact:medium,risk:low,complexity:s \
    -aAlice -mMilestone -pProject)" = 0 ] || fail "attached shorthand create must match"
[ "$(run_receipt -- gh -Rtestowner/testrepo issue create '-t(tests): Receipt contract' \
    "-b$(
        cat "$valid_body"
        printf x
    )" -la,b)" = 1 ] || fail "attached inline body must still bind exact bytes"
[ "$(run_receipt -- gh issue create --repo=testowner/testrepo '--title=(tests): Receipt contract' \
    "--body-file=$valid_body" --label=a,b)" = 0 ] || fail "long equals options must still match"

echo "==> receipts: nonregular body files are refused without blocking"
mkfifo "$tmp/receipt-body.fifo"
for nonregular_body in "$tmp/receipt-body.fifo" /dev/stdin /dev/fd/0; do
    nonregular_rc=0
    timeout 5 "$receipt_verifier" --repo-root "$metadata_repo" -- gh issue create \
        --repo testowner/testrepo --title '(tests): Nonregular body' --body-file "$nonregular_body" \
        >"$tmp/receipt.out" 2>&1 || nonregular_rc=$?
    [ "$nonregular_rc" = 2 ] || fail "nonregular body file must exit 2 without timeout: $nonregular_body ($nonregular_rc)"
    grep -qF 'use a regular body file' "$tmp/receipt.out" || fail "nonregular body refusal must name regular files"
done

echo "==> receipts: a full retitle preflight authorizes the proposed title edit"
[ "$(run_personal 'Refresh receipt contract' "$valid_body" --previous-title '(tests): Receipt contract')" = 0 ] || fail "full proposed-state retitle preflight must pass"
[ "$(run_receipt -- gh issue edit 12 --repo testowner/testrepo --title '(tests): Refresh receipt contract')" = 0 ] || fail "full retitle preflight must authorize title edit"

echo "==> receipts: documented retitle filter admits a triaged issue"
retitle_fixture="$tmp/triaged-retitle"
mkdir -p "$retitle_fixture"
python3 - ai/skills/universal/track-work/references/issue-authoring.md "$retitle_fixture" "$valid_body" <<'PY_RETITLE_FILTER'
import json, pathlib, sys
reference, root, body = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
text = reference.read_text()
start = text.index('label_args=()')
end = text.index('<skill-dir>/assets/check-issue-metadata.sh', start)
(root / 'label-filter.sh').write_text(text[start:end])
authored = ['feature', 'area:fixture', 'layer:none', 'domain:fixture',
            'impact:medium', 'risk:low', 'complexity:s']
runtime = ['tier:standard', 'needs-triage', 'claim:agent', 'model:example',
           'model-family:example', 'model-version:example', 'model-effort:high',
           'foreman:armed', 'rigor:strict', 'strategy:solo', 'method:legacy',
           'agent:worker', 'priority:high', 'effort:large', 'Tier:STANDARD']
(root / 'current-issue.json').write_text(json.dumps(dict(
    title='(tests): Receipt contract', body=body.read_text(),
    labels=[dict(name=label) for label in authored + runtime])))
(root / 'expected-label-args').write_text(''.join('--label\n' + label + '\n' for label in authored))
PY_RETITLE_FILTER
(
    cd "$retitle_fixture"
    # shellcheck source=/dev/null
    source "$retitle_fixture/label-filter.sh"
    printf '%s\n' "${label_args[@]}" >"$retitle_fixture/actual-label-args"
    cmp "$retitle_fixture/expected-label-args" "$retitle_fixture/actual-label-args" || fail "documented filter must retain authored labels and exclude runtime labels"
    jq -rj '.body' current-issue.json >current-body.md
    [ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" --owner-type personal \
        --title 'Refresh triaged receipt contract' --previous-title "$(jq -r '.title' current-issue.json)" \
        --body-file "$retitle_fixture/current-body.md" --human-authored "${label_args[@]}")" = 0 ] || fail "documented triaged retitle preflight must pass: $(cat "$tmp/metadata.out")"
    [ "$(run_receipt -- gh issue edit 12 --repo testowner/testrepo --title '(tests): Refresh triaged receipt contract')" = 0 ] || fail "documented triaged retitle must admit the edit"
) || fail "documented retitle filter regression"

echo "==> receipts: edit matches only the supplied new fields and same repository"
[ "$(run_receipt -- gh issue edit 12 --repo testowner/testrepo --title '(tests): Receipt contract')" = 0 ] || fail "title-only edit must match"
[ "$(run_receipt -- gh issue edit 12 --repo testowner/testrepo --body-file "$valid_body")" = 0 ] || fail "body-only edit must match"
[ "$(run_receipt -- gh issue edit 12 --repo testowner/testrepo --title '(tests): Receipt contract' --body-file "$valid_body")" = 0 ] || fail "combined edit must match"
assert_receipt_refusal -- gh issue edit 12 --repo testowner/testrepo --title '(tests): Different title'
assert_receipt_refusal -- gh issue edit 12 --repo testowner/testrepo --body-file "$tmp/receipt-edited.md"
[ "$(run_receipt -- gh issue edit 12 --repo other/repo --body-file "$valid_body")" = 1 ] || fail "edit cannot borrow another repo receipt"
for args in 'edit 12 --add-label human' 'view 12' 'list'; do
    read -r -a uncovered_args <<<"$args"
    [ "$(run_receipt -- gh issue "${uncovered_args[@]}")" = 3 ] || fail "uncovered operation must return 3: $args"
done

echo "==> receipts: a human inapplicable axis requires needs-triage despite complete ratings"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" --owner-type personal \
    --title 'Human inapplicable receipt' --body-file "$valid_body" --human-authored \
    --label feature --label area:fixture --label domain:fixture --inapplicable layer \
    --label impact:medium --label risk:low --label complexity:s)" = 0 ] || fail "human inapplicable preflight must pass"
grep -qF -- 'create must carry --label needs-triage' "$tmp/metadata.out" || fail "human inapplicable preflight must name needs-triage"
human_inapplicable_create=(gh issue create --repo testowner/testrepo
    --title '(tests): Human inapplicable receipt' --body-file "$valid_body"
    --label feature --label area:fixture --label domain:fixture
    --label impact:medium --label risk:low --label complexity:s)
[ "$(run_receipt -- "${human_inapplicable_create[@]}" --label needs-triage)" = 0 ] || fail "human inapplicable create with needs-triage must pass"
[ "$(run_receipt -- "${human_inapplicable_create[@]}")" = 1 ] || fail "human inapplicable create without needs-triage must be refused"
grep -qF -- 'requires --label needs-triage' "$tmp/receipt.out" || fail "human inapplicable refusal must name needs-triage"

echo "==> receipts: suggested preflights recover human and agent needs-triage creates"
run_suggested_preflight() {
    python3 - "$tmp/receipt.out" "$metadata_repo" "$1" "$2" "${@:3}" <<'PY_RUN_SUGGESTION' >"$tmp/suggested-preflight.out" 2>&1
import pathlib, shlex, subprocess, sys

output, cwd, target, authorship, *extra = sys.argv[1:]
line = next(line.strip() for line in pathlib.Path(output).read_text().splitlines()
            if line.startswith('  ') and 'check-issue-metadata.sh' in line)
suffix = ' --agent-authored (or --human-authored)'
assert line.endswith(suffix)
command = shlex.split(line[:-len(suffix)])
command = [target if value == '<target checkout>' else
           'personal' if value == '<personal|organization>' else value for value in command]
if authorship == '--agent-authored':
    command = [value for index, value in enumerate(command)
               if not (value == '--label' and command[index + 1] == 'needs-triage')
               and not (value == 'needs-triage' and command[index - 1] == '--label')]
sys.exit(subprocess.run(command + [authorship] + extra, cwd=cwd).returncode)
PY_RUN_SUGGESTION
}
human_marker_create=(gh issue create --repo testowner/testrepo
    --title '(tests): Human suggested preflight' --body-file "$valid_body"
    --label feature --label area:fixture --label layer:none --label domain:fixture
    --label impact:medium --label risk:low --label complexity:s --label needs-triage)
assert_receipt_refusal -- "${human_marker_create[@]}"
run_suggested_preflight "$metadata_repo" --human-authored || fail "suggested human preflight must pass: $(cat "$tmp/suggested-preflight.out")"
[ "$(run_receipt -- "${human_marker_create[@]}")" = 0 ] || fail "suggested human preflight must admit the original create"

agent_suggestion_target="$tmp/receipt-agent-suggestion-target"
mkdir -p "$agent_suggestion_target"
git -C "$agent_suggestion_target" init -q
git -C "$agent_suggestion_target" remote add origin https://github.com/testowner/testrepo.git
cp "$metadata_repo/agent-registry.json" "$agent_suggestion_target/agent-registry.json"
jq '(.families[] | select(.family == "layer").values) |= map(select(.value != "none"))' \
    "$metadata_repo/label-registry.json" >"$agent_suggestion_target/label-registry.json"
agent_marker_create=(gh issue create --repo testowner/testrepo
    --title '(tests): Agent suggested preflight' --body-file "$valid_body"
    --label feature --label area:fixture --label domain:fixture --label ai-generated
    --label impact:medium --label risk:low --label complexity:s --label needs-triage)
assert_receipt_refusal -- "${agent_marker_create[@]}"
run_suggested_preflight "$agent_suggestion_target" --agent-authored --inapplicable layer || fail "suggested agent preflight with the marker advice must pass: $(cat "$tmp/suggested-preflight.out")"
[ "$(run_receipt -- "${agent_marker_create[@]}")" = 0 ] || fail "suggested agent preflight must admit the original create"

echo "==> receipts: full human validation, inline UTF-8 and explicit repository"
[ "$(run_metadata --repo testowner/testrepo --repo-root "$metadata_repo" --owner-type personal \
    --title 'Human receipt' --body-file "$valid_body" --human-authored)" = 0 ] || fail "human receipt must pass"
grep -qF -- 'create must carry --label needs-triage' "$tmp/metadata.out" || fail "human preflight must name required create label"
jq -se 'any(.[]; .needs_triage_reason == "incomplete-human-draft")' \
    "$receipt_dir"/*.json >/dev/null || fail "human receipt must record incomplete draft reason"
[ "$(run_receipt -- gh issue create -R TESTOWNER/TESTREPO -t '(tests): Human receipt' -F "$valid_body" --label needs-triage)" = 0 ] || fail "incomplete human receipt should authorize needs-triage create"
[ "$(run_receipt -- gh issue create -R testowner/testrepo -t '(tests): Human receipt' -F "$valid_body")" = 1 ] || fail "incomplete human create needs needs-triage"
grep -qF -- 'requires --label needs-triage' "$tmp/receipt.out" || fail "refusal must break the human draft loop by naming the label"
[ "$(run_receipt -- gh issue edit 12 -R testowner/testrepo -b "$(cat "$valid_body")")" = 1 ] || fail "removing trailing newline must change inline digest"
inline_body="$(
    cat "$valid_body"
    printf x
)"
inline_body="${inline_body%x}"
[ "$(run_receipt -- gh issue edit 12 -R testowner/testrepo -b "$inline_body")" = 0 ] || fail "inline bytes with original newline must match"
git -C "$metadata_repo" remote add origin https://github.com/testowner/testrepo.git
[ "$(run_receipt -- gh issue create --title '(tests): Human receipt' --body-file "$valid_body")" = 1 ] || fail "omitted repo must be refused despite origin"
grep -qF -- 'specify --repo (or GH_REPO) for issue writes' "$tmp/receipt.out" || fail "omitted-repo refusal must name --repo"
[ "$(run_receipt -- gh issue create --web)" = 2 ] || fail "interactive create cannot be authorized"
[ "$(run_receipt -- gh issue edit 12 --repo testowner/testrepo --title x --body-file -)" = 2 ] || fail "stdin is indeterminate"
[ "$(run_receipt -- gh issue create --repo testowner/testrepo --title x --unknown value)" = 2 ] || fail "unknown argv must fail closed"
for verifier_path in \
    './ai/skills/universal/track-work/assets/verify-issue-receipt.sh:*' \
    './.agents/skills/track-work/assets/verify-issue-receipt.sh:*' \
    './.claude/skills/track-work/assets/verify-issue-receipt.sh:*'; do
    grep -qF "Bash($verifier_path)" ai/skills/universal/track-work/SKILL.md || fail "missing verifier tool pin"
done

# --- tick-criteria.sh -------------------------------------------------------
#
# The guarantee under test is narrowness: every path that could turn a tick
# into an arbitrary body rewrite has to refuse. Fixtures double as the write
# destination when $ISSUE_BODY_DIR is set, so the round trip stays offline.

ticks="$fixtures/ticks"
mkdir -p "$ticks"

# write_issue NUM BODY — (re)create a tick fixture.
write_issue() {
    printf '%s' "$2" >"$ticks/${repo//\//_}__$1.md"
}

# issue_is NUM EXPECTED — is the fixture exactly EXPECTED? Both sides go through
# command substitution so a trailing newline cannot decide a test.
issue_is() {
    [ "$(cat "$ticks/${repo//\//_}__$1.md")" = "$(printf '%s' "$2")" ]
}

# run_tick NUM ARGS... -> echoes the exit code.
run_tick() {
    _rc=0
    _num="$1"
    shift
    env ISSUE_BODY_DIR="$ticks" GH_REPO="" \
        "$tick" --repo "$repo" --issue "$_num" "$@" >/dev/null 2>&1 || _rc=$?
    echo "$_rc"
}

body_three='## Acceptance

- [ ] first criterion
- [ ] second criterion
- [x] already done
'

echo "==> a matched criterion is ticked and nothing else moves"
write_issue 20 "$body_three"
[ "$(run_tick 20 --match 'second')" = 0 ] || fail "a unique --match should tick"
issue_is 20 '## Acceptance

- [ ] first criterion
- [x] second criterion
- [x] already done
' || fail "only the matched criterion should have changed"

echo "==> inline raw HTML is outside the ticking profile — refused, nothing written"
write_issue 33 '## Acceptance criteria

- [ ] criterion <pre></pre>
'
[ "$(run_tick 33 --match 'criterion')" = 1 ] ||
    fail "a body carrying inline raw HTML should refuse the mechanized tick"
issue_is 33 '## Acceptance criteria

- [ ] criterion <pre></pre>
' || fail "a profile refusal must not write"
_out="$(env ISSUE_BODY_DIR="$ticks" GH_REPO="" \
    "$tick" --repo "$repo" --issue 33 --match 'criterion' 2>&1 || true)"
grep -q 'outside the mechanized ticking profile' <<<"$_out" ||
    fail "the refusal should say the body is outside the profile"
grep -q 'raw HTML tag' <<<"$_out" ||
    fail "the refusal should name the offending construct and line"

echo "==> --index counts unticked items, not body lines"
write_issue 21 "$body_three"
[ "$(run_tick 21 --index 2)" = 0 ] || fail "--index 2 should tick the second unticked item"
issue_is 21 '## Acceptance

- [ ] first criterion
- [x] second criterion
- [x] already done
' || fail "--index should address unticked items in order"

echo "==> several selectors tick several criteria in one write"
write_issue 22 "$body_three"
[ "$(run_tick 22 --index 1 --match 'second')" = 0 ] || fail "two selectors should both apply"
issue_is 22 '## Acceptance

- [x] first criterion
- [x] second criterion
- [x] already done
' || fail "both selected criteria should be ticked"

echo "==> an ambiguous selector refuses rather than guessing"
write_issue 23 "$body_three"
[ "$(run_tick 23 --match 'criterion')" = 1 ] || fail "a selector matching 2 items should exit 1"
issue_is 23 "$body_three" || fail "an ambiguous selector must not write"

echo "==> a selector matching nothing refuses instead of no-opping"
write_issue 24 "$body_three"
[ "$(run_tick 24 --match 'no such text')" = 1 ] || fail "an unmatched selector should exit 1"
issue_is 24 "$body_three" || fail "an unmatched selector must not write"

echo "==> an already-ticked criterion is not a match"
write_issue 25 "$body_three"
[ "$(run_tick 25 --match 'already done')" = 1 ] || fail "a ticked item should not be selectable"
issue_is 25 "$body_three" || fail "a ticked selector must not write"

echo "==> an issue with nothing left to tick exits 1"
write_issue 26 '- [x] all done
'
[ "$(run_tick 26 --index 1)" = 1 ] || fail "a fully ticked issue should exit 1"

echo "==> --dry-run writes nothing"
write_issue 27 "$body_three"
[ "$(run_tick 27 --match 'first' --dry-run)" = 0 ] || fail "--dry-run should succeed"
issue_is 27 "$body_three" || fail "--dry-run must leave the body untouched"

echo "==> quoted criteria and loose marker spacing are outside the profile"
write_issue 28 '> - [ ] quoted criterion
1. [ ] ordered criterion
*  [ ] loose marker
'
[ "$(run_tick 28 --index 1 --index 2 --index 3)" = 1 ] ||
    fail "quoted tasks and non-canonical spacing should refuse the mechanized tick"
issue_is 28 '> - [ ] quoted criterion
1. [ ] ordered criterion
*  [ ] loose marker
' || fail "a profile refusal must not write"

echo "==> the canonical marker spellings are tickable"
write_issue 30 '- [ ] dash criterion
* [ ] star criterion
+ [ ] plus criterion
'
[ "$(run_tick 30 --index 1 --index 2 --index 3)" = 0 ] || fail "canonical spellings should tick"
issue_is 30 '- [x] dash criterion
* [x] star criterion
+ [x] plus criterion
' || fail "every canonical marker spelling should be ticked in place"

echo "==> a literal [ ] inside the criterion text is left alone"
write_issue 29 '- [ ] the parser accepts [ ] as input
'
[ "$(run_tick 29 --index 1)" = 0 ] || fail "should tick a criterion containing a bare box"
issue_is 29 '- [x] the parser accepts [ ] as input
' || fail "only the leading checkbox should flip"

# The live path, with `gh` stubbed on PATH: $ticks is deliberately unset here so
# the script takes its real read-modify-write branch. The stub serves the body
# from $STUB_BODY_1 on the first `issue view` and $STUB_BODY_2 on the second,
# which is what lets the race between the final read and the write be tested at
# all — and records any `issue edit` body at $STUB_EDIT.
# Its own directory: `$tmp/bin` already holds the closing-keyword stub, and two
# suites writing a `gh` into one directory means whichever ran last decides what
# the other sees.
stub_bin="$tmp/tickbin"
mkdir -p "$stub_bin"
cat >"$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ -n "${STUB_LOG:-}" ] && printf '%s %s\n' "${1:-}" "${2:-}" >>"$STUB_LOG"
[ -z "${STUB_ENV_LOG:-}" ] || env >>"$STUB_ENV_LOG"
if [ "${1:-}" = "api" ] && [ "${2:-}" = "user" ]; then
    [ -n "${STUB_FAIL_META:-}" ] && exit 1
    printf '%s' "${STUB_LOGIN:-tester}"
    exit 0
fi
if [ "${1:-}" = "issue" ] && [ "${2:-}" = "view" ] && grep -q -- '--json state' <<<"$*"; then
    printf '%s:%s' "${STUB_STATE_NAME:-OPEN}" "${STUB_STATE_REASON:-}"
    exit 0
fi
if [ "${1:-}" = "issue" ] && [ "${2:-}" = "view" ] && grep -q -- '--json assignees' <<<"$*"; then
    printf '%s' "${STUB_ASSIGNEES-tester}"
    exit 0
fi
if [ "${1:-}" = "issue" ] && [ "${2:-}" = "view" ]; then
    # Once an edit has been accepted, that is the server's state — which is what
    # makes "the edit applied but the response was lost" testable.
    if [ -f "${STUB_STATE:-/nonexistent}" ]; then cat "$STUB_STATE"; exit 0; fi
    n=0
    [ -f "$STUB_COUNT" ] && n="$(cat "$STUB_COUNT")"
    n=$((n + 1))
    printf '%s' "$n" >"$STUB_COUNT"
    if [ "$n" -eq 1 ]; then cat "$STUB_BODY_1"; else cat "${STUB_BODY_2:-$STUB_BODY_1}"; fi
    exit 0
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "view" ] && [[ "${3:-}" =~ ^[0-9]+$ ]]; then
    # The slate-owner proof's live read: `pr view N --repo R --json number,state,url`.
    # STUB_MERGED_PRS / STUB_CLOSED_PRS list "owner/repo#N" entries (space
    # separated); anything else is OPEN. STUB_PR_URL_REPO makes the answer claim
    # another repository; STUB_PR_FAIL makes the read fail.
    [ -n "${STUB_PR_LOG:-}" ] && printf '%s\n' "$*" >>"$STUB_PR_LOG"
    [ -n "${STUB_PR_FAIL:-}" ] && exit 1
    [ "${4:-}" = "--repo" ] && [ "${6:-}" = "--json" ] && [ "${7:-}" = "number,state,url" ] && [ "$#" -eq 7 ] || exit 97
    key="${5}#${3}"
    pr_state=OPEN
    case " ${STUB_MERGED_PRS:-} " in *" $key "*) pr_state=MERGED ;; esac
    case " ${STUB_CLOSED_PRS:-} " in *" $key "*) pr_state=CLOSED ;; esac
    printf '{"number":%s,"state":"%s","url":"https://github.com/%s/pull/%s"}\n' "$3" "$pr_state" "${STUB_PR_URL_REPO:-$5}" "$3"
    exit 0
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "view" ]; then
    # R1 + C1 require the current-branch form (`gh pr view --json number,state,headRefName,headRefOid,body,title`)
    # with no positional PR number or branch argument.
    if [ "${3:-}" != "--json" ] || [ "${4:-}" != "number,state,headRefName,headRefOid,body,title" ] || [ "$#" -ne 4 ]; then
        exit 97
    fi
    [ -n "${STUB_PR_JSON:-}" ] || exit 1
    printf '%s\n' "$STUB_PR_JSON"
    exit 0
fi
if [ "${1:-}" = "issue" ] && [ "${2:-}" = "edit" ]; then
    while [ "$#" -gt 0 ]; do
        if [ "$1" = "--body-file" ]; then
            cp "$2" "$STUB_EDIT"
            [ -n "${STUB_STATE:-}" ] && cp "$2" "$STUB_STATE"
        fi
        shift
    done
    # STUB_EDIT_LOST: the edit applied, then the response was lost.
    [ -n "${STUB_EDIT_LOST:-}" ] && exit 1
    exit 0
fi
exit 1
STUB
chmod +x "$stub_bin/gh"

# run_tick_live ARGS... -> echoes the exit code, with the stub on PATH.
run_tick_live() {
    _rc=0
    env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
        STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
        STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" \
        "$tick" --repo "$repo" --issue 30 "$@" >/dev/null 2>&1 || _rc=$?
    echo "$_rc"
}

echo "==> an open claimed issue remains tickable through the live path"
printf '%s' "$body_three" >"$tmp/b1"
printf '%s' "$body_three" >"$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
[ "$(run_tick_live --match 'first')" = 0 ] || fail "the live path should tick"
[ "$(cat "$tmp/edited")" = "$(printf '%s' '## Acceptance

- [x] first criterion
- [ ] second criterion
- [x] already done
')" ] || fail "gh issue edit should receive exactly the ticked body"

echo "==> a body that moves between the final read and the write is refused"
printf '%s' "$body_three" >"$tmp/b1"
printf '%s' '## Acceptance

- [ ] first criterion
- [ ] second criterion, reworded by someone else
- [x] already done
' >"$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
[ "$(run_tick_live --match 'first')" = 1 ] || fail "a body that changed under us should exit 1"
[ ! -f "$tmp/edited" ] || fail "a changed body must not be overwritten"

echo "==> the body is written back byte for byte, with no newline added"
# `gh issue view --jq` appends a newline the body does not have; read that way
# and written back, every tick would grow the body by a blank line.
printf '%s' '- [ ] no trailing newline here' >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
[ "$(run_tick_live --index 1)" = 0 ] || fail "should tick a body with no trailing newline"
printf '%s' '- [x] no trailing newline here' >"$tmp/expected"
cmp -s "$tmp/edited" "$tmp/expected" || fail "the written body must differ only by the marker"

echo "==> an edit that applied but reported failure is recognised, not retried"
printf '%s' "$body_three" >"$tmp/b1"
printf '%s' "$body_three" >"$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
    STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_EDIT_LOST=1 \
    "$tick" --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "a lost response over an applied edit should succeed (got $_rc)"

echo "==> an unreadable issue on the live path exits 2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/does-not-exist" \
    STUB_EDIT="$tmp/edited" \
    "$tick" --repo "$repo" --issue 30 --index 1 >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "an unreadable issue should exit 2 (got $_rc)"

echo "==> a tick is refused on an issue that is neither assigned nor referenced by the current branch's open PR"
# The refusal names both sanctioned alternatives: claim the issue, or reference
# it from the current branch's open PR (`Refs #N`).
pr_branch_repo="$tmp/pr-branch-repo"
mkdir -p "$pr_branch_repo"
git -C "$pr_branch_repo" init -q
git -C "$pr_branch_repo" config user.email "test@example.com"
git -C "$pr_branch_repo" config user.name "Tester"
git -C "$pr_branch_repo" checkout -q --orphan orphan-branch
git -C "$pr_branch_repo" commit -q --allow-empty -m "orphan commit"
pr_orphan_oid="$(git -C "$pr_branch_repo" rev-parse HEAD)"
git -C "$pr_branch_repo" checkout -q --orphan feat/partial-work
git -C "$pr_branch_repo" commit -q --allow-empty -m "first commit on feat/partial-work"
pr_ancestor_oid="$(git -C "$pr_branch_repo" rev-parse HEAD)"
git -C "$pr_branch_repo" commit -q --allow-empty -m "second commit on feat/partial-work"
pr_head_oid="$(git -C "$pr_branch_repo" rev-parse HEAD)"

run_tick_pr() {
    _rc=0
    (
        cd "$pr_branch_repo" &&
            env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
                STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
                STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" \
                STUB_ASSIGNEES="${STUB_ASSIGNEES-someone-else}" \
                STUB_PR_JSON="${STUB_PR_JSON-}" \
                "$tick" --repo "$repo" --issue 30 "$@" >"$tmp/tick-pr.out" 2>&1
    ) || _rc=$?
    echo "$_rc"
}

printf '%s' "$body_three" >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
[ "$(STUB_ASSIGNEES="someone-else" STUB_PR_JSON="" run_tick_pr --match 'first')" = 1 ] ||
    fail "an unassigned, unreferenced issue should exit 1"
[ ! -f "$tmp/edited" ] || fail "an unassigned, unreferenced issue must not be written to"
grep -q "neither assigned to tester nor referenced by the current branch's open PR" "$tmp/tick-pr.out" ||
    fail "the refusal should state both missing scoping signals: $(cat "$tmp/tick-pr.out")"
grep -q "claim it or add 'Refs #30' to the current branch's open PR" "$tmp/tick-pr.out" ||
    fail "the refusal should name both sanctioned alternatives: $(cat "$tmp/tick-pr.out")"

echo "==> an unassigned issue referenced by the current branch's open PR ticks (HEAD and HEAD~1 ancestor)"
for pr_json in \
    "{\"number\":42,\"state\":\"OPEN\",\"headRefName\":\"feat/partial-work\",\"headRefOid\":\"$pr_head_oid\",\"title\":\"feat: partial work\",\"body\":\"Delivers part one.\\n\\nRefs #30\"}" \
    "{\"number\":42,\"state\":\"OPEN\",\"headRefName\":\"feat/partial-work\",\"headRefOid\":\"$pr_ancestor_oid\",\"title\":\"fix: finish #30 (Closes #30)\",\"body\":\"Nothing in body.\"}" \
    "{\"number\":42,\"state\":\"OPEN\",\"headRefName\":\"feat/partial-work\",\"headRefOid\":\"$pr_head_oid\",\"title\":\"feat: partial\",\"body\":\"Refs: evanharmon1/harmon-devkit#30\"}" \
    "{\"number\":42,\"state\":\"OPEN\",\"headRefName\":\"feat/partial-work\",\"headRefOid\":\"$pr_head_oid\",\"title\":\"feat: partial\",\"body\":\"Fixes https://github.com/evanharmon1/harmon-devkit/issues/30\"}"; do
    printf '%s' "$body_three" >"$tmp/b1"
    cp "$tmp/b1" "$tmp/b2"
    rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
    [ "$(STUB_ASSIGNEES="" STUB_PR_JSON="$pr_json" run_tick_pr --match 'first')" = 0 ] ||
        fail "an unassigned issue referenced by the current branch's open PR should tick ($pr_json): $(cat "$tmp/tick-pr.out")"
    [ "$(cat "$tmp/edited")" = "$(printf '%s' '## Acceptance

- [x] first criterion
- [ ] second criterion
- [x] already done
')" ] || fail "the referenced unassigned issue should have only the matched criterion ticked"
done

echo "==> an unassigned issue referenced by a PR whose headRefOid is not in local history is refused"
for bad_oid in \
    "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" \
    "$pr_orphan_oid"; do
    printf '%s' "$body_three" >"$tmp/b1"
    cp "$tmp/b1" "$tmp/b2"
    rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
    [ "$(STUB_ASSIGNEES="someone-else" STUB_PR_JSON="{\"number\":42,\"state\":\"OPEN\",\"headRefName\":\"feat/partial-work\",\"headRefOid\":\"$bad_oid\",\"title\":\"feat: foreign repo PR\",\"body\":\"Refs #30\"}" run_tick_pr --match 'first')" = 1 ] ||
        fail "a PR whose headRefOid ($bad_oid) is not in local history must exit 1"
    [ ! -f "$tmp/edited" ] || fail "a PR whose headRefOid ($bad_oid) is not in local history must not write"
    grep -q "neither assigned to tester nor referenced by the current branch's open PR" "$tmp/tick-pr.out" ||
        fail "the refusal for unverified headRefOid ($bad_oid) must match an unreferenced issue: $(cat "$tmp/tick-pr.out")"
    grep -q "claim it or add 'Refs #30' to the current branch's open PR" "$tmp/tick-pr.out" ||
        fail "the refusal for unverified headRefOid ($bad_oid) must name both alternatives: $(cat "$tmp/tick-pr.out")"
done

echo "==> an unassigned issue referenced only by a PR whose head is a different branch is refused"
printf '%s' "$body_three" >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
[ "$(STUB_ASSIGNEES="" STUB_PR_JSON="{\"number\":42,\"state\":\"OPEN\",\"headRefName\":\"feat/other-branch\",\"headRefOid\":\"$pr_head_oid\",\"title\":\"feat: other\",\"body\":\"Refs #30\"}" run_tick_pr --match 'first')" = 1 ] ||
    fail "a PR on a different head branch must not authorise a tick"
[ ! -f "$tmp/edited" ] || fail "a foreign-branch PR must not write"

echo "==> an unassigned issue referenced only in the issue body itself is refused"
printf '%s' '## Context

Refs #30 and Closes #30 in PR #42.

## Acceptance

- [ ] first criterion
- [ ] second criterion
' >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
[ "$(STUB_ASSIGNEES="" STUB_PR_JSON="{\"number\":42,\"state\":\"OPEN\",\"headRefName\":\"feat/partial-work\",\"headRefOid\":\"$pr_head_oid\",\"title\":\"feat: unrelated\",\"body\":\"Refs #99\"}" run_tick_pr --match 'first')" = 1 ] ||
    fail "issue body text must never authorise a tick on its own"
[ ! -f "$tmp/edited" ] || fail "an issue self-reference must not write"

echo "==> an unassigned issue referenced only by a closed or merged PR is refused"
for closed_state in CLOSED MERGED; do
    printf '%s' "$body_three" >"$tmp/b1"
    cp "$tmp/b1" "$tmp/b2"
    rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
    [ "$(STUB_ASSIGNEES="" STUB_PR_JSON="{\"number\":42,\"state\":\"$closed_state\",\"headRefName\":\"feat/partial-work\",\"headRefOid\":\"$pr_head_oid\",\"title\":\"feat: done\",\"body\":\"Refs #30\"}" run_tick_pr --match 'first')" = 1 ] ||
        fail "a $closed_state PR must not authorise a tick"
    [ ! -f "$tmp/edited" ] || fail "a $closed_state PR must not write"
done

echo "==> partial tokens, other-repo references, and keywordless mentions in the open PR are refused"
for non_match_body in \
    'Refs #300' \
    'Refs #3' \
    'Refs other/repo#30' \
    'Refs https://github.com/other/repo/issues/30' \
    'See #30 for background' \
    'prefixes #30'; do
    printf '%s' "$body_three" >"$tmp/b1"
    cp "$tmp/b1" "$tmp/b2"
    rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
    [ "$(STUB_ASSIGNEES="" STUB_PR_JSON="{\"number\":42,\"state\":\"OPEN\",\"headRefName\":\"feat/partial-work\",\"headRefOid\":\"$pr_head_oid\",\"title\":\"feat: partial\",\"body\":\"$non_match_body\"}" run_tick_pr --match 'first')" = 1 ] ||
        fail "PR body '$non_match_body' must not authorise a tick on #30"
    [ ! -f "$tmp/edited" ] || fail "PR body '$non_match_body' must not write"
done

echo "==> an issue claimed alongside others is still tickable"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
    STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_ASSIGNEES="someone-else tester" \
    "$tick" --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "a co-assigned issue should tick (got $_rc)"

echo "==> the allowlisted ticker refuses a closed issue"
printf '%s' "$body_three" >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
    STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_STATE_NAME="CLOSED" \
    STUB_STATE_REASON="COMPLETED" \
    "$tick" --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "the allowlisted ticker on a completed closed issue should exit 1 (got $_rc)"
[ ! -f "$tmp/edited" ] || fail "the allowlisted ticker must not write a closed issue"

echo "==> a closed COMPLETED issue is tickable only through the approved entry point"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
    STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_STATE_NAME="CLOSED" \
    STUB_STATE_REASON="COMPLETED" STUB_ASSIGNEES="" \
    "$completed_tick" --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "a completed closed issue through its entry point should tick (got $_rc)"
[ -f "$tmp/edited" ] || fail "a completed closed issue should be written only through its entry point"

echo "==> the allowlisted ticker refuses a closed issue"
printf '%s' "$body_three" >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
    STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_STATE_NAME="CLOSED" \
    STUB_STATE_REASON="COMPLETED" STUB_ASSIGNEES="" \
    "$tick" --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "the allowlisted ticker on a closed issue should exit 1 (got $_rc)"
[ ! -f "$tmp/edited" ] || fail "the allowlisted ticker on a closed issue must not write"

echo "==> a caller cannot select the completed mode through the allowlisted ticker"
printf '%s' "$body_three" >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
    STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_STATE_NAME="CLOSED" \
    STUB_STATE_REASON="COMPLETED" STUB_ASSIGNEES="" \
    "$tick" --mode closed --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "a caller-supplied completed mode should be usage error 2 (got $_rc)"
[ ! -f "$tmp/edited" ] || fail "a caller-supplied completed mode must not write"

echo "==> the completed entry point refuses an open issue"
printf '%s' "$body_three" >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
    STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_STATE_NAME="OPEN" \
    "$completed_tick" --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "the completed entry point on an open issue should exit 1 (got $_rc)"
[ ! -f "$tmp/edited" ] || fail "the completed entry point on an open issue must not write"

for reason in NOT_PLANNED DUPLICATE; do
    echo "==> a closed $reason issue is refused by the completed entry point"
    printf '%s' "$body_three" >"$tmp/b1"
    cp "$tmp/b1" "$tmp/b2"
    rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
    _rc=0
    env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
        STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
        STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_STATE_NAME="CLOSED" \
        STUB_STATE_REASON="$reason" \
        "$completed_tick" --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
    [ "$_rc" = 1 ] || fail "a $reason issue should exit 1 (got $_rc)"
    [ ! -f "$tmp/edited" ] || fail "a $reason issue must not be written to"
done

echo "==> a closed issue without a completion reason is refused by the completed entry point"
printf '%s' "$body_three" >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
    STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_STATE_NAME="CLOSED" \
    "$completed_tick" --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 1 ] || fail "a closed issue without COMPLETED should exit 1 (got $_rc)"
[ ! -f "$tmp/edited" ] || fail "a closed issue without COMPLETED must not be written to"

echo "==> a multiline selector value cannot smuggle in a second selector"
write_issue 36 "$body_three"
[ "$(run_tick 36 --match "$(printf 'first\nindex:2')")" = 2 ] || fail "a multiline --match should exit 2"
issue_is 36 "$body_three" || fail "a multiline --match must not write"

# --- slate-owner authorization (tick-criteria.sh --slate-owner) --------------
#
# After a plan handoff releases the claim and the delivery PR merges with `Refs`,
# an open slate issue has no assignee and no open PR, so the ordinary open path
# refuses it. The slate owner proves ownership instead: lock + token + plan
# membership + a live MERGED read. Fixture slate state lives in a throwaway git
# repo (the writer resolves its state root from the Git common directory); gh is
# the stub above, and a `node` shim records every argv the proof's child gets.

support_assets="$PWD/ai/skills/universal/dev-flow-support/assets"
slate_session="orch-1936"

# build_slate DIR NAME [KNOB ...] — a fixture slate in a throwaway repository,
# built the way the skills document: the lock is reserved first, then the plan
# is written. Sets $built_token. Issues: 1 and 31 are live (31 never reached a
# handoff, so no PR is bound); 30 and 32 are handed off with delivery PRs 33 and
# 34. Knobs: NO_PLAN_REPO (the plan records no repository at all),
# QUEUE_ONLY (the PRs are bound through merge_queue alone), ORIGIN=URL (the
# checkout's origin remote), VARIANT=dup|conflict (a plan the validator must
# refuse: a doubly queued issue, or two different PRs bound to one issue).
build_slate() {
    _bdir="$1"
    _bname="$2"
    shift 2
    _no_repo=""
    _queue_only=""
    _origin=""
    _variant=""
    for _knob in "$@"; do
        case "$_knob" in
        NO_PLAN_REPO) _no_repo=1 ;;
        QUEUE_ONLY) _queue_only=1 ;;
        ORIGIN=*) _origin="${_knob#*=}" ;;
        VARIANT=*) _variant="${_knob#*=}" ;;
        esac
    done
    git init -q -b main "$_bdir"
    git -C "$_bdir" -c user.name=t -c user.email=t@t.test commit -q --allow-empty -m base
    [ -z "$_origin" ] || git -C "$_bdir" remote add origin "$_origin"
    mkdir -p "$_bdir/.git/dev-flow-v2/slates/$_bname"
    # The one-time reservation prints the token; it stays in this variable.
    built_token="$(cd "$_bdir" && node "$support_assets/run-record.mjs" lock acquire \
        --slate "$_bname" --session "$slate_session" --issues 1,30,31,32)" ||
        fail "could not acquire the fixture slate lock for $_bname"
    [ -n "$built_token" ] || fail "the fixture slate lock for $_bname printed no owner token"
    _base="$(git -C "$_bdir" rev-parse HEAD)"
    export PLAN_REPO="$repo" PLAN_SLATE="$_bname" PLAN_BASE="$_base"
    export PLAN_WRITER="$support_assets/run-record.mjs" PLAN_NO_REPO="$_no_repo" PLAN_QUEUE_ONLY="$_queue_only" PLAN_VARIANT="$_variant"
    node --input-type=module -e '
  const { chainDigest } = await import(process.env.PLAN_WRITER)
  const policy = {
    rigor: "deep", rigor_source: "default",
    caps: { challenge: 1, review: 1, integration: 1, remediation: 1, min_rounds: 1, wall_clock_min: 60 },
    breadth: { max_agent_runs: 5, max_parallel_agents: 2 },
    strategy: "plan", strategy_source: "default",
    role_tiers: { orchestrator: "apex", implementer: "frontier", challenger: "apex", reviewer: "frontier", integrator: "economy" },
    operator_pins: [],
  }
  const queueOnly = process.env.PLAN_QUEUE_ONLY !== ""
  const issue = (number, verdict, files, pr) => ({
    number, title: `Issue ${number}`, url: `https://github.com/${process.env.PLAN_REPO}/issues/${number}`,
    verdict, candidate_files: files, blocked_by: [], ...(pr === undefined || queueOnly ? {} : { pr }),
  })
  const lane = (name, number, fence) => ({
    lane: name, issue: number, wave: 1, branch: `${number}-${name}`, run_id: `run-${number}`,
    fence: fence.map((path) => ({ path })), expansions: [],
  })
  const queue = { dup: [{ issue: 30, pr: 33 }, { issue: 30, pr: 33 }, { issue: 32, pr: 34 }],
    conflict: [{ issue: 30, pr: 35 }, { issue: 32, pr: 34 }] }[process.env.PLAN_VARIANT] ?? [{ issue: 30, pr: 33 }, { issue: 32, pr: 34 }]
  const plan = {
    ...(process.env.PLAN_NO_REPO === "" ? { repo: process.env.PLAN_REPO } : {}), base_sha: process.env.PLAN_BASE, policy,
    lane_profiles: [{ lane: "a", policy }, { lane: "b", policy }],
    dispatcher: { kind: "interactive", parallel_cap: 2, foreman_max_parallel: null },
    issues: [issue(1, "valid", ["a.txt"]), issue(30, "handed-off", [], 33), issue(31, "valid", ["b.txt"]), issue(32, "handed-off", [], 34)],
    overlaps: [],
    merge_queue: queue,
    waves: [{ number: 1, issues: [1, 31] }],
    lanes: [lane("a", 1, ["a.txt"]), lane("b", 31, ["b.txt"])],
  }
  const at = "2026-01-01T00:00:00Z", reason = "initial plan"
  const digest = chainDigest({ seq: 0, plan, at, reason }, "genesis")
  process.stdout.write(JSON.stringify({ schema: 1, slate_id: process.env.PLAN_SLATE, revisions: [{ seq: 0, prev_digest: "genesis", digest, at, reason, plan }] }, null, 2) + "\n")
' >"$_bdir/.git/dev-flow-v2/slates/$_bname/plan.json"
    unset PLAN_REPO PLAN_SLATE PLAN_BASE PLAN_WRITER PLAN_NO_REPO PLAN_QUEUE_ONLY PLAN_VARIANT
    [ -n "$_variant" ] || node "$support_assets/validate-result-schemas.mjs" plan \
        "$_bdir/.git/dev-flow-v2/slates/$_bname/plan.json" >/dev/null ||
        fail "the fixture slate plan for $_bname must validate"
}

slate_repo="$tmp/slate-repo"
slate_name="slate-1936"
build_slate "$slate_repo" "$slate_name"
slate_token="$built_token"

echo "==> track-work: the documented escape command works with explicit fixture lock ownership"
escape_dir="$slate_repo/.git/dev-flow-v2/runs/run-1"
mkdir -p "$escape_dir"
jq '.run_id = "run-1" | .receipts = []' ai/schemas/fixtures/run.schema/valid/fresh-kickoff.json >"$escape_dir/run.json"
printf '%s\n' "$slate_name" >"$escape_dir/owner-slate"
# Compare the literal example to the invocation below. Never execute Markdown.
example="$(sed -n '/^node "\$support\/run-record.mjs" escaped-defect /{p;n;p;n;p;}' ai/skills/universal/track-work/SKILL.md)"
[ "$example" = 'node "$support/run-record.mjs" escaped-defect --slate "$slate" --session "$session" \
  --owner-token "$owner_token" --run-id "$run_id" --introducing-pr 123 \
  --missed-stage challenge --finder bot --class stale-cache' ] || fail "escape recording example drifted"
(
    cd "$slate_repo"
    unset RUN_RECORD_OWNER_TOKEN
    node "$support_assets/run-record.mjs" escaped-defect --slate "$slate_name" --session "$slate_session" \
        --owner-token "$slate_token" --run-id run-1 --introducing-pr 123 \
        --missed-stage challenge --finder bot --class stale-cache
) || fail "escape recording failed"
jq -e '.interventions == [] and (.escaped_defects[0].at | test("[.][0-9]{3}Z$")) and
    (.escaped_defects[0] | del(.at,.seq,.prev_digest,.digest)) ==
    {introducing_pr:123,missed_stage:"challenge",finder:"bot",class:"stale-cache"}' \
    "$escape_dir/run.json" >/dev/null || fail "escape recording changed the documented evidence"

# Further fixtures, one slate each.
queue_repo="$tmp/slate-repo-queue"
build_slate "$queue_repo" slate-queue QUEUE_ONLY
queue_token="$built_token"
norepo_repo="$tmp/slate-repo-norepo"
# The checkout's origin names ANOTHER repository, with the same issue and PR
# numbers; the plan records no repository, so nothing durable says which one.
build_slate "$norepo_repo" slate-norepo NO_PLAN_REPO ORIGIN=https://github.com/other/repo.git
norepo_token="$built_token"
legacy_repo="$tmp/slate-repo-legacy"
build_slate "$legacy_repo" slate-legacy
legacy_token="$built_token"
legacy_lock="$legacy_repo/.git/dev-flow-v2/locks/slate-legacy.json"
# A lock from before owner tokens: the same lock without its digest.
jq 'del(.owner_token_digest)' "$legacy_lock" >"$legacy_lock.new" && mv "$legacy_lock.new" "$legacy_lock"
! jq -e 'has("owner_token_digest")' "$legacy_lock" >/dev/null || fail "the legacy fixture lock must carry no digest"
dup_repo="$tmp/slate-repo-dup"
build_slate "$dup_repo" slate-dup VARIANT=dup
dup_token="$built_token"
conflict_repo="$tmp/slate-repo-conflict"
build_slate "$conflict_repo" slate-conflict VARIANT=conflict
conflict_token="$built_token"

# Shims that record what the ticker's children receive, then run the real tool.
# node logs every argv; every other external either script spawns (the wrapper,
# the core, the proof's git) logs its ENVIRONMENT — "the token never reaches a
# child" is observed, not assumed. node is the one child that is handed the
# token on purpose, so its environment is not logged.
real_node="$(command -v node)"
mkdir -p "$tmp/slatebin"
cat >"$tmp/slatebin/node" <<SHIM
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"\$STUB_NODE_LOG"
exec "$real_node" "\$@"
SHIM
chmod +x "$tmp/slatebin/node"
for shimmed in awk cat cmp diff dirname git grep head jq mktemp mv rm sed tail tr wc; do
    real_tool="$(command -v "$shimmed")" || fail "the env-logging shims need $shimmed"
    cat >"$tmp/slatebin/$shimmed" <<SHIM
#!/usr/bin/env bash
env >>"\${STUB_ENV_LOG:-/dev/null}"
exec "$real_tool" "\$@"
SHIM
    chmod +x "$tmp/slatebin/$shimmed"
done

# slate_tick SECRET [VAR=value ...] -- TICK-ARGS... -> echoes the exit code.
# The ticker runs from a slate repository (the conductor checkout), against an
# issue with no assignee and no open PR — the post-handoff state. It carries the
# three slate-owner flags built from SECRET unless told otherwise: SLATE_OWNER=…
# and SESSION=… override the slate and session, REPO_DIR=… the checkout,
# NO_SLATE_FLAGS=1 sends no flags, ALLOW_LEAK=1 lets a mutant's leak through to
# be inspected. Any other VAR=value is a stub knob. SECRET must appear nowhere
# the proof can write, print or hand to a child.
slate_tick() {
    _secret="$1"
    shift
    _slate="$slate_name"
    _session="$slate_session"
    _dir="$slate_repo"
    _flagged=1
    _allow_leak=""
    _envs=()
    while [ "$1" != -- ]; do
        case "$1" in
        SLATE_OWNER=*) _slate="${1#*=}" ;;
        SESSION=*) _session="${1#*=}" ;;
        REPO_DIR=*) _dir="${1#*=}" ;;
        NO_SLATE_FLAGS=*) _flagged="" ;;
        ALLOW_LEAK=*) _allow_leak=1 ;;
        *) _envs+=("$1") ;;
        esac
        shift
    done
    shift
    _flags=()
    [ -z "$_flagged" ] || _flags=(--slate-owner "$_slate" --session "$_session" --owner-token "$_secret")
    printf '%s' "$body_three" >"$tmp/b1"
    cp "$tmp/b1" "$tmp/b2"
    rm -f "$tmp/count" "$tmp/edited" "$tmp/state" "$tmp/node.log" "$tmp/pr.log" "$tmp/env.log"
    _rc=0
    (cd "$_dir" && env PATH="$tmp/slatebin:$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
        STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" STUB_EDIT="$tmp/edited" \
        STUB_STATE="$tmp/state" STUB_ASSIGNEES="" STUB_NODE_LOG="$tmp/node.log" STUB_PR_LOG="$tmp/pr.log" \
        STUB_ENV_LOG="$tmp/env.log" STUB_MERGED_PRS="$repo#33" ${_envs[@]+"${_envs[@]}"} \
        "$tick" --repo "$repo" --issue 30 "$@" ${_flags[@]+"${_flags[@]}"} >"$tmp/slate.out" 2>"$tmp/slate.err") || _rc=$?
    touch "$tmp/node.log" "$tmp/env.log"
    if [ -z "$_allow_leak" ] && [ -n "$_secret" ] && grep -qF -- "$_secret" "$tmp/slate.out" "$tmp/slate.err" "$tmp/node.log" "$tmp/env.log"; then
        fail "the owner token leaked into the ticker's output, a child's argv or a child's environment"
    fi
    echo "$_rc"
}

ticked_first='## Acceptance

- [x] first criterion
- [ ] second criterion
- [x] already done
'
nothing_written() { [ ! -f "$tmp/edited" ]; }

echo "==> a slate owner ticks an open, unassigned issue whose delivery PR merged"
_rc="$(slate_tick "$slate_token" -- --match first)"
[ "$_rc" = 0 ] || fail "a valid slate-owner proof should tick (got $_rc): $(cat "$tmp/slate.err")"
[ "$(cat "$tmp/edited")" = "$(printf '%s' "$ticked_first")" ] ||
    fail "the slate-owner tick must change only the selected marker"
grep -qF -- "pr view 33 --repo $repo --json number,state,url" "$tmp/pr.log" ||
    fail "the merged read must be the bound PR in the issue's own repository"
grep -q . "$tmp/node.log" || fail "the proof should have run through node"
[ -s "$tmp/env.log" ] || fail "the ticker should have spawned externals (their environment is what the token must be absent from)"

echo "==> the owner token may arrive in the environment instead of argv"
_rc="$(slate_tick "$slate_token" NO_SLATE_FLAGS=1 RUN_RECORD_OWNER_TOKEN="$slate_token" -- --match first --slate-owner "$slate_name" --session "$slate_session")"
[ "$_rc" = 0 ] || fail "an environment token should prove ownership (got $_rc): $(cat "$tmp/slate.err")"
[ -f "$tmp/edited" ] || fail "the environment-token tick should write"

echo "==> --dry-run proves ownership and writes nothing"
_rc="$(slate_tick "$slate_token" -- --match first --dry-run)"
[ "$_rc" = 0 ] || fail "a dry run with a valid proof should succeed (got $_rc)"
nothing_written || fail "--dry-run must not write"

echo "==> without the slate-owner arguments the same issue refuses exactly as before"
_rc="$(slate_tick "$slate_token" NO_SLATE_FLAGS=1 -- --match first)"
[ "$_rc" = 1 ] || fail "an unassigned issue without a PR must refuse on the default path (got $_rc)"
nothing_written || fail "the default path must not write an unassigned issue"

echo "==> an ambient owner token alone does not switch the slate-owner path on"
# Both entry scripts take the variable out of the environment first, so even
# here no external they spawn may see it (the leak check scans their environments).
_rc="$(slate_tick "$slate_token" NO_SLATE_FLAGS=1 RUN_RECORD_OWNER_TOKEN="$slate_token" -- --match first)"
[ "$_rc" = 1 ] || fail "an ambient token alone must not authorise (got $_rc)"
nothing_written || fail "an ambient token alone must not write"

echo "==> a half-specified slate-owner claim is a usage error"
for partial in "--slate-owner $slate_name" "--session $slate_session" "--owner-token $slate_token" "--slate-owner $slate_name --session $slate_session"; do
    # shellcheck disable=SC2086 # the flags are word-split on purpose
    _rc="$(slate_tick "$slate_token" NO_SLATE_FLAGS=1 STUB_ASSIGNEES=tester -- --match first $partial)"
    [ "$_rc" = 2 ] || fail "'${partial%% *} …' alone should be usage error 2 (got $_rc)"
    nothing_written || fail "a half-specified claim must not write"
done

echo "==> a supplied-but-empty slate-owner flag never falls back to ordinary authorization"
# The issue is assigned to the caller here, so ordinary authorization WOULD tick
# it: exit 2 and no write prove the empty flag still meant slate-owner mode.
_rc="$(slate_tick "$slate_token" SLATE_OWNER= STUB_ASSIGNEES=tester -- --match first)"
[ "$_rc" = 2 ] || fail "an empty --slate-owner must be usage error 2, not ordinary authorization (got $_rc)"
nothing_written || fail "an empty --slate-owner must not write"
_rc="$(slate_tick "$slate_token" SESSION= STUB_ASSIGNEES=tester -- --match first)"
[ "$_rc" = 2 ] || fail "an empty --session must be usage error 2, not ordinary authorization (got $_rc)"
nothing_written || fail "an empty --session must not write"
_rc="$(slate_tick "" RUN_RECORD_OWNER_TOKEN="$slate_token" STUB_ASSIGNEES=tester -- --match first)"
[ "$_rc" = 2 ] || fail "an empty --owner-token must not be replaced by the environment (got $_rc)"
nothing_written || fail "an empty --owner-token must not write"
_rc="$(slate_tick "$slate_token" NO_SLATE_FLAGS=1 STUB_ASSIGNEES=tester -- --match first --session "")"
[ "$_rc" = 2 ] || fail "a lone empty --session must be usage error 2 (got $_rc)"
nothing_written || fail "a lone empty --session must not write"
_rc="$(slate_tick "$slate_token" NO_SLATE_FLAGS=1 STUB_ASSIGNEES=tester -- --match first)"
[ "$_rc" = 0 ] || fail "control: the assigned issue ticks on the ordinary path (got $_rc)"

echo "==> the completed (closed) entry point does not accept slate-owner flags"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" \
    STUB_BODY_2="$tmp/b2" STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_STATE_NAME=CLOSED \
    STUB_STATE_REASON=COMPLETED "$completed_tick" --repo "$repo" --issue 30 --match first \
    --slate-owner "$slate_name" --session "$slate_session" --owner-token "$slate_token" >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "the closed path must keep rejecting slate-owner flags as usage (got $_rc)"

echo "==> a wrong owner token refuses and writes nothing"
_rc="$(slate_tick not-the-token -- --match first)"
[ "$_rc" = 1 ] || fail "a wrong token must refuse (got $_rc)"
nothing_written || fail "a wrong token must not write"
grep -q 'owner token does not match' "$tmp/slate.err" || fail "the refusal should say the token does not match"

echo "==> a wrong session refuses and writes nothing"
_rc="$(slate_tick "$slate_token" SESSION=some-other-session -- --match first)"
[ "$_rc" = 1 ] || fail "a wrong session must refuse (got $_rc)"
nothing_written || fail "a wrong session must not write"
grep -qF -- 'locked by session' "$tmp/slate.err" || fail "the refusal should say locked by session"

echo "==> a slate with no lock refuses and writes nothing"
_rc="$(slate_tick "$slate_token" SLATE_OWNER=no-such-slate -- --match first)"
[ "$_rc" = 1 ] || fail "an unlocked slate must refuse (got $_rc)"
nothing_written || fail "an unlocked slate must not write"
grep -qF -- 'is unlocked' "$tmp/slate.err" || fail "the refusal should say is unlocked"

echo "==> an issue that is not in the slate's plan refuses and writes nothing"
_rc="$(slate_tick "$slate_token" -- --match first --issue 99)"
[ "$_rc" = 1 ] || fail "an issue outside the plan must refuse (got $_rc)"
nothing_written || fail "an issue outside the plan must not write"
grep -qF -- 'is not in slate' "$tmp/slate.err" || fail "the refusal should say is not in slate"

echo "==> the same issue number in another repository refuses and writes nothing"
_rc="$(slate_tick "$slate_token" STUB_MERGED_PRS="other/repo#33" -- --match first --repo other/repo)"
[ "$_rc" = 1 ] || fail "a same-numbered issue in another repository must refuse (got $_rc)"
nothing_written || fail "a same-numbered issue in another repository must not write"
grep -qF -- 'is not in slate' "$tmp/slate.err" || fail "the refusal should say is not in slate"
[ ! -s "$tmp/pr.log" ] || fail "no PR read should follow a failed membership proof"

echo "==> a slate issue with no delivery PR bound refuses and writes nothing"
_rc="$(slate_tick "$slate_token" -- --match first --issue 31)"
[ "$_rc" = 1 ] || fail "an issue with no bound PR must refuse (got $_rc)"
nothing_written || fail "an issue with no bound PR must not write"
grep -qF -- 'binds no delivery PR' "$tmp/slate.err" || fail "the refusal should say binds no delivery PR"

echo "==> a delivery PR that is not merged refuses and writes nothing"
_rc="$(slate_tick "$slate_token" -- --match first --issue 32)"
[ "$_rc" = 1 ] || fail "an OPEN delivery PR must refuse (got $_rc)"
nothing_written || fail "an unmerged delivery PR must not write"
grep -qF -- 'not MERGED' "$tmp/slate.err" || fail "the refusal should say not MERGED"
_rc="$(slate_tick "$slate_token" STUB_CLOSED_PRS="$repo#33" -- --match first)"
[ "$_rc" = 1 ] || fail "a CLOSED-unmerged delivery PR must refuse (got $_rc)"
nothing_written || fail "a closed-unmerged delivery PR must not write"
grep -qF -- 'is CLOSED, not MERGED' "$tmp/slate.err" || fail "the refusal should say is CLOSED, not MERGED"

echo "==> a PR merged in a different repository does not count"
_rc="$(slate_tick "$slate_token" STUB_MERGED_PRS="other/repo#33" -- --match first)"
[ "$_rc" = 1 ] || fail "the same PR number merged elsewhere must refuse (got $_rc)"
nothing_written || fail "a PR merged in a different repository must not write"
grep -qF -- 'not MERGED' "$tmp/slate.err" || fail "the refusal should say not MERGED"
_rc="$(slate_tick "$slate_token" STUB_PR_URL_REPO=other/repo -- --match first)"
[ "$_rc" = 1 ] || fail "a merged answer scoped to another repository must refuse (got $_rc)"
nothing_written || fail "a merged answer scoped to another repository must not write"
grep -qF -- 'merged PR the read returned is not' "$tmp/slate.err" || fail "the refusal should say merged PR the read returned is not"

echo "==> an indeterminate PR read refuses and writes nothing"
_rc="$(slate_tick "$slate_token" STUB_PR_FAIL=1 -- --match first)"
[ "$_rc" = 2 ] || fail "an unreadable PR must be indeterminate, exit 2 (got $_rc)"
nothing_written || fail "an indeterminate PR read must not write"
grep -qF -- 'is unproven' "$tmp/slate.err" || fail "the refusal should say is unproven"

echo "==> a lock that was released refuses, and the old token stays dead after re-acquire"
(cd "$slate_repo" && node "$support_assets/run-record.mjs" lock release --slate "$slate_name" \
    --session "$slate_session" --owner-token "$slate_token") >/dev/null || fail "could not release the fixture lock"
_rc="$(slate_tick "$slate_token" -- --match first)"
[ "$_rc" = 1 ] || fail "a released lock must refuse (got $_rc)"
nothing_written || fail "a released lock must not write"
grep -qF -- 'is unlocked' "$tmp/slate.err" || fail "the refusal should say is unlocked"
new_slate_token="$(cd "$slate_repo" && node "$support_assets/run-record.mjs" lock acquire \
    --slate "$slate_name" --session "$slate_session")" || fail "could not re-acquire the fixture lock"
_rc="$(slate_tick "$slate_token" -- --match first)"
[ "$_rc" = 1 ] || fail "the old token must not prove a re-acquired lock (got $_rc)"
nothing_written || fail "a stale token must not write"
_rc="$(slate_tick "$new_slate_token" -- --match first)"
[ "$_rc" = 0 ] || fail "the re-acquired token should prove ownership (got $_rc)"
slate_token="$new_slate_token"

echo "==> a legacy lock (no owner-token digest) authorizes nothing, whatever token is presented"
for legacy_try in "$legacy_token" any-token-at-all; do
    _rc="$(slate_tick "$legacy_try" REPO_DIR="$legacy_repo" SLATE_OWNER=slate-legacy -- --match first)"
    [ "$_rc" = 1 ] || fail "a legacy lock must refuse (got $_rc)"
    nothing_written || fail "a legacy lock must not write"
    grep -qF -- 'predates owner tokens' "$tmp/slate.err" || fail "the refusal should say the lock predates owner tokens"
done

echo "==> a plan that records no repository is refused, whatever the checkout's origin says"
# The checkout's origin names other/repo and the plan's issue URLs name the
# requested repository; neither is evidence. Both repositories refuse.
for norepo_target in "$repo" other/repo; do
    _rc="$(slate_tick "$norepo_token" REPO_DIR="$norepo_repo" SLATE_OWNER=slate-norepo STUB_MERGED_PRS="other/repo#33 $repo#33" -- --match first --repo "$norepo_target")"
    [ "$_rc" = 1 ] || fail "a plan with no repository must refuse $norepo_target (got $_rc)"
    nothing_written || fail "a plan with no repository must not write"
    grep -qF -- 'predates repository binding' "$tmp/slate.err" || fail "the refusal should say the plan predates repository binding"
    [ ! -s "$tmp/pr.log" ] || fail "no PR read should follow a failed membership proof"
done

echo "==> a delivery PR bound only through merge_queue is accepted"
_rc="$(slate_tick "$queue_token" REPO_DIR="$queue_repo" SLATE_OWNER=slate-queue -- --match first)"
[ "$_rc" = 0 ] || fail "a queue-only binding should prove the delivery PR (got $_rc): $(cat "$tmp/slate.err")"
grep -qF -- "pr view 33 --repo $repo" "$tmp/pr.log" || fail "the queued PR number must be the one read"

echo "==> an issue bound by neither its pr nor a queue entry refuses"
_rc="$(slate_tick "$queue_token" REPO_DIR="$queue_repo" SLATE_OWNER=slate-queue -- --match first --issue 31)"
[ "$_rc" = 1 ] || fail "an issue with no binding anywhere must refuse (got $_rc)"
nothing_written || fail "an issue with no binding anywhere must not write"
grep -qF -- 'binds no delivery PR' "$tmp/slate.err" || fail "the refusal should say no PR is bound"

echo "==> a doubly queued issue and two conflicting bindings refuse"
# The plan validator already rejects both shapes, so the refusal arrives as a
# failed validation; the proof's own duplicate/disagreement checks are a second
# line behind it.
_rc="$(slate_tick "$dup_token" REPO_DIR="$dup_repo" SLATE_OWNER=slate-dup -- --match first)"
[ "$_rc" = 1 ] || fail "a doubly queued issue must refuse (got $_rc)"
nothing_written || fail "a doubly queued issue must not write"
grep -qF -- 'validation' "$tmp/slate.err" || fail "the refusal should name the failed plan validation"
_rc="$(slate_tick "$conflict_token" REPO_DIR="$conflict_repo" SLATE_OWNER=slate-conflict -- --match first)"
[ "$_rc" = 1 ] || fail "conflicting bindings must refuse (got $_rc)"
nothing_written || fail "conflicting bindings must not write"
grep -qF -- 'validation' "$tmp/slate.err" || fail "the refusal should name the failed plan validation"

# --- mutation control for the proof ------------------------------------------
# A check nobody can see fail is not a check. Each mutant below removes one
# half of the proof from a copy of the ticker; the case that guards that half
# must then let the write through — and the unmutated ticker must refuse it,
# which the cases above already pinned.
mut="$tmp/mutant/ai/skills/universal"
mkdir -p "$mut/track-work"
cp -R "$PWD/ai/skills/universal/track-work/assets" "$mut/track-work/assets"
ln -s "$PWD/ai/skills/universal/dev-flow-support" "$mut/dev-flow-support"

# mutate NAME OLD NEW — restore both entry scripts, then rewrite the mutant
# core (or the wrapper, when $mutate_target names it) once, asserting OLD was
# present. mutate_more OLD NEW applies a further rewrite to the same mutant.
mutate_target="tick-criteria-core.sh"
mutate_more() {
    MUT_OLD="$1" MUT_NEW="$2" python3 - "$mut/track-work/assets/$mutate_target" <<'PY' ||
import os, sys
path = sys.argv[1]
text = open(path).read()
old, new = os.environ["MUT_OLD"], os.environ["MUT_NEW"]
if text.count(old) != 1:
    sys.exit(1)
open(path, "w").write(text.replace(old, new))
PY
        fail "a mutation rewrite did not apply — the control would be vacuous"
}
mutate() {
    cp "$PWD/ai/skills/universal/track-work/assets/tick-criteria-core.sh" "$mut/track-work/assets/tick-criteria-core.sh"
    cp "$PWD/ai/skills/universal/track-work/assets/tick-criteria.sh" "$mut/track-work/assets/tick-criteria.sh"
    mutate_more "$2" "$3" || fail "mutation '$1' did not apply"
}

# slate_tick_mutant — slate_tick against the mutated copy.
slate_tick_mutant() {
    _saved_tick="$tick"
    tick="$mut/track-work/assets/tick-criteria.sh"
    _mrc="$(slate_tick "$@")"
    tick="$_saved_tick"
    echo "$_mrc"
}

mutate "merged-PR check removed" \
    "    # The live read is scoped to the issue's own repository" \
    "    return 0
    # The live read is scoped to the issue's own repository"
_rc="$(slate_tick_mutant "$slate_token" -- --match first)"
[ "$_rc" = 0 ] || fail "the mutant must still tick a valid proof (got $_rc)"
_rc="$(slate_tick_mutant "$slate_token" -- --match first --issue 32)"
[ "$_rc" = 0 ] || fail "removing the merged-PR check must let an unmerged PR through, or the control is blind (got $_rc)"
echo "==> mutation: removing the merged-PR check is caught by the unmerged-PR case"

# mutate_heredoc NAME NEW — as mutate, with OLD read from the here-document
# that follows (so quotes and backticks need no escaping).
mutate_heredoc() {
    IFS= read -r -d '' _heredoc_old || true
    mutate "$1" "${_heredoc_old%$'\n'}" "$2"
}

mutate_heredoc "plan membership removed" "  const planned = plan.issues.filter((item) => item.pr !== undefined)" <<'EOT'
  const planned = plan.issues.filter((item) => item.number === number && support.itemRepository(plan, item) === repo)
  if (planned.length !== 1) throw new support.Refusal(`${repo}#${number} is not in slate ${slate}'s plan`)
EOT
_rc="$(slate_tick_mutant "$slate_token" -- --match first --issue 99)"
[ "$_rc" = 0 ] || fail "removing plan membership must let an unplanned issue through, or the control is blind (got $_rc)"
echo "==> mutation: removing the plan-membership check is caught by the not-in-plan case"

mutate "repository scoping removed" \
    "item.number === number && support.itemRepository(plan, item) === repo" \
    "item.number === number"
_rc="$(slate_tick_mutant "$slate_token" STUB_MERGED_PRS="other/repo#33 $repo#33" -- --match first --repo other/repo)"
[ "$_rc" = 0 ] || fail "dropping the repository from membership must let a same-numbered foreign issue through, or the control is blind (got $_rc)"
echo "==> mutation: dropping the repository from the membership check is caught by the other-repository case"

mutate "tokenized-lock requirement removed" \
    "if (!/^[0-9a-f]{64}\$/.test(held?.owner_token_digest ?? '')) {" \
    "if (false) {"
_rc="$(slate_tick_mutant any-token-at-all REPO_DIR="$legacy_repo" SLATE_OWNER=slate-legacy -- --match first)"
[ "$_rc" = 0 ] || fail "dropping the tokenized-lock requirement must let a legacy lock through, or the control is blind (got $_rc)"
echo "==> mutation: removing the tokenized-lock requirement is caught by the legacy-lock case"

# The old behaviour, restored in full: no refusal of a repo-less plan, and the
# checkout's origin standing in for the missing repository.
mutate "origin fallback restored" \
    "if (plan.repo === undefined) {" \
    "if (false) {"
mutate_more "support.itemRepository(plan, item) === repo" "(support.itemRepository(plan, item) ?? support.originRepository()) === repo"
mutate_more "support.repository(entry.repo ?? plan.repo) === repo" "support.repository(entry.repo ?? plan.repo ?? support.originRepository()) === repo"
_rc="$(slate_tick_mutant "$norepo_token" REPO_DIR="$norepo_repo" SLATE_OWNER=slate-norepo STUB_MERGED_PRS="other/repo#33" -- --match first --repo other/repo)"
[ "$_rc" = 0 ] || fail "restoring the origin fallback must let the checkout's origin decide, or the control is blind (got $_rc)"
echo "==> mutation: restoring the origin fallback is caught by the origin-only case"

mutate "token left in the environment" "delete process.env.RUN_RECORD_OWNER_TOKEN" ""
_rc="$(slate_tick_mutant "$slate_token" ALLOW_LEAK=1 -- --match first)"
[ "$_rc" = 0 ] || fail "the env mutant must still tick a valid proof (got $_rc)"
grep -qF -- "$slate_token" "$tmp/env.log" ||
    fail "leaving the token in the environment must reach a child's environment, or the control is blind"
echo "==> mutation: leaving the token in the environment is caught by the child-environment check"

mutate "core keeps the token in its environment" "unset RUN_RECORD_OWNER_TOKEN" ":"
# The environment form through the public entry point: no external either script
# spawns may see the token, so a core that stops isolating it is caught.
_rc="$(slate_tick_mutant "$slate_token" ALLOW_LEAK=1 NO_SLATE_FLAGS=1 RUN_RECORD_OWNER_TOKEN="$slate_token" -- --match first --slate-owner "$slate_name" --session "$slate_session")"
[ "$_rc" = 0 ] || fail "the core mutant must still tick a valid proof (got $_rc)"
grep -qF -- "$slate_token" "$tmp/env.log" ||
    fail "a core that keeps the token must show it to an external it spawns, or the control is blind"
echo "==> mutation: a core that does not isolate the token first is caught by the entry-point environment check"

mutate_target="tick-criteria.sh"
mutate "wrapper keeps the token in its environment" "unset RUN_RECORD_OWNER_TOKEN" ":"
mutate_more '*/*) script_dir="${0%/*}" ;;' '*/*) script_dir="$(dirname -- "$0")" ;;'
mutate_target="tick-criteria-core.sh"
_rc="$(slate_tick_mutant "$slate_token" ALLOW_LEAK=1 NO_SLATE_FLAGS=1 RUN_RECORD_OWNER_TOKEN="$slate_token" -- --match first --slate-owner "$slate_name" --session "$slate_session")"
[ "$_rc" = 0 ] || fail "the wrapper mutant must still tick a valid proof (got $_rc)"
grep -qF -- "$slate_token" "$tmp/env.log" ||
    fail "a wrapper that keeps the token must show it to an external it spawns, or the control is blind"
echo "==> mutation: a wrapper that runs an external before isolating the token is caught"

mutate "queue binding removed" \
    "const pr = Number.isInteger(item.pr) ? item.pr : queued[0]?.pr" \
    "const pr = item.pr"
_rc="$(slate_tick_mutant "$queue_token" REPO_DIR="$queue_repo" SLATE_OWNER=slate-queue -- --match first)"
[ "$_rc" = 1 ] || fail "dropping the merge_queue binding must refuse a queue-only plan, or the case is blind (got $_rc)"
echo "==> mutation: removing the merge_queue binding is caught by the queue-only case"

# --- profile refusals --------------------------------------------------------
# Every fixture below is an attack a review round once aimed at the GFM
# emulation this parser no longer attempts: constructs whose rendering depends
# on container state. The profile refuses each whole body, names the offending
# line, and writes nothing — the attack cannot tick the wrong box because
# nothing is ticked at all.

# refused_body NUM BODY — assert the mechanized tick refuses NUM's body
# untouched, for every selector shape.
refused_body() {
    write_issue "$1" "$2"
    [ "$(run_tick "$1" --index 1)" = 1 ] ||
        fail "issue $1 is outside the profile and must refuse --index"
    [ "$(run_tick "$1" --match 'criterion')" = 1 ] ||
        fail "issue $1 is outside the profile and must refuse --match"
    issue_is "$1" "$2" || fail "a profile refusal must not write (issue $1)"
}

echo "==> everything inside a column-0 fence is opaque, quoted delimiters included"
write_issue 37 '````
> ```
> - [ ] quoted example inside an outer fence
> ```
````

- [ ] the real criterion
'
[ "$(run_tick 37 --index 1)" = 0 ] || fail "--index 1 should address the real criterion"
issue_is 37 '````
> ```
> - [ ] quoted example inside an outer fence
> ```
````

- [x] the real criterion
' || fail "an inner quoted fence must not close the outer one"

echo "==> quoted, list-nested, and indented fences are refused"
refused_body 61 '- ```text
  content
- ```text
  - [ ] example inside the sibling fence
  ```

- [ ] the real criterion
'
refused_body 60 '- >   ```text
  >   - [ ] example in an indented quoted fence
  >   ```

- [ ] the real criterion
'
refused_body 54 ' ```
    ```
- [ ] example after the false closer
 ```

- [ ] the real criterion
'
refused_body 55 '- > ```text
  > - [ ] example in a quoted list fence
  > ```

- [ ] the real criterion
'
refused_body 51 '- - ```text
    - [ ] example in a nested list fence
    ```

- [ ] the real criterion
'
refused_body 50 '> ```
- [ ] the real criterion
> ```
> - [ ] example inside the new quoted fence
'

echo "==> non-canonical task spacing and markers are refused"
refused_body 62 'Some ordinary paragraph text.
2. prose that cannot interrupt
3. [ ] example prose

- [ ] the real criterion
'
refused_body 58 'Some ordinary paragraph text.
2. [ ] example prose, still in the paragraph

- [ ] the real criterion
'
refused_body 56 '-     [ ] example indented into a code block

- [ ] the real criterion
'
refused_body 57 '-    [ ] four spaces of padding is not the canonical single space
'
refused_body 52 '1234567890. [ ] example prose, not a list item

- [ ] the real criterion
'
_tabbed="$(printf -- '-\t```text\n\t- [ ] first example\n  ```\n- [ ] example in the outer fence\n  ```\n\n- [ ] the real criterion\n')"
refused_body 63 "$_tabbed"

echo "==> raw script, style and textarea blocks are refused"
for raw in script style textarea; do
    refused_body 64 "$(printf '<%s>\n- [ ] example in raw html\n</%s>\n\n- [ ] the real criterion\n' "$raw" "$raw")"
done

echo "==> an ordered marker continuing a list is still a criterion"
write_issue 59 '1. [ ] first
2. [ ] second continues the list
'
[ "$(run_tick 59 --index 2)" = 0 ] || fail "2. should tick inside a list"
issue_is 59 '1. [ ] first
2. [x] second continues the list
' || fail "an ordered item in list context should tick"

echo "==> a nine-digit ordered marker is still a criterion"
write_issue 53 '123456789. [ ] a real ordered criterion
'
[ "$(run_tick 53 --index 1)" = 0 ] || fail "nine digits is within the GFM limit"
issue_is 53 '123456789. [x] a real ordered criterion
' || fail "a nine-digit ordered item should tick"

echo "==> a thematic break is a leaf block, so an ordered list may start above 1 after it"
write_issue 55 'Some prose before the rule.
***
2. [ ] ordered criterion after a thematic break
'
[ "$(run_tick 55 --index 1)" = 0 ] || fail "a break closes the paragraph, so 2. starts a list"
issue_is 55 'Some prose before the rule.
***
2. [x] ordered criterion after a thematic break
' || fail "the criterion after a thematic break should tick"

echo "==> a backtick line whose info string holds backticks is not an opener"
write_issue 47 '``` `not an opener`
```
- [ ] example inside the real fence
```

- [ ] the real criterion
'
[ "$(run_tick 47 --index 1)" = 0 ] || fail "--index 1 should address the real criterion"
issue_is 47 '``` `not an opener`
```
- [ ] example inside the real fence
```

- [x] the real criterion
' || fail "a non-opener must not shift the fence boundaries"

echo "==> list-item fences and raw <pre> bodies are refused"
refused_body 48 '- ```text
  - [ ] indented example
```
- [ ] example in the new outer fence
```

- [ ] the real criterion
'
refused_body 49 '<pre>
sample text </prevent> more
- [ ] example inside pre
</pre>

- [ ] the real criterion
'
refused_body 45 '- ```text
  - [ ] example inside a list-item fence
  ```

- [ ] the real criterion
'
refused_body 44 '<pre>
- [ ] example rendered verbatim
</pre>

- [ ] the real criterion
'

echo "==> a list marker on a later line does not close a fence"
# Inside a column-0 fence every line is opaque, marker-bearing or not.
write_issue 46 '```
- ``` still inside
- [ ] example
```

- [ ] the real criterion
'
[ "$(run_tick 46 --index 1)" = 0 ] || fail "--index 1 should address the real criterion"
issue_is 46 '```
- ``` still inside
- [ ] example
```

- [x] the real criterion
' || fail "only the real criterion should tick"

echo "==> the closing-keyword guard points at the narrowed ticker"
_out="$(printf '%s' 'Closes #5' |
    env ISSUE_BODY_DIR="$fixtures" GH_REPO="" "$closing" --repo "$repo" 2>&1 || true)"
case "$_out" in
*/assets/tick-criteria.sh*) ;;
*) fail "the guard should print a runnable path, not a bare command name" ;;
esac
case "$_out" in
*"gh issue edit"*) fail "the guard should no longer recommend gh issue edit" ;;
esac

echo "==> the body comparison is the last thing before the write"
# The claim re-check makes three API calls; between the comparison and the edit
# they would widen the window the comparison exists to keep small.
printf '%s' "$body_three" >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state" "$tmp/log"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
    STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_LOG="$tmp/log" \
    "$tick" --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 0 ] || fail "the ordering probe should tick (got $_rc)"
[ "$(grep -c . "$tmp/log")" -gt 2 ] || fail "the probe should have logged calls"
[ "$(tail -2 "$tmp/log" | head -1)" = "issue view" ] || fail "the body read must be second to last"
[ "$(tail -1 "$tmp/log")" = "issue edit" ] || fail "the edit must immediately follow the body read"

echo "==> a fence delimiter indented four spaces does not close a block"
write_issue 43 '```
    ```
- [ ] still inside the code block
```

- [ ] the real criterion
'
[ "$(run_tick 43 --index 1)" = 0 ] || fail "--index 1 should address the real criterion"
issue_is 43 '```
    ```
- [ ] still inside the code block
```

- [x] the real criterion
' || fail "an over-indented delimiter must not close the fence"

echo "==> HTML comments are refused wherever they sit — the round-13 attack included"
# The r13 reproduction: a raw tag hidden inside a comment once made the
# emulation suppress every later rendered criterion. Under the profile the
# comment itself is the refusal, so the criterion can never silently vanish.
refused_body 41 '<!-- <pre> -->
- [ ] the real criterion
'
refused_body 42 '<!--
- [ ] example from the issue template
-->

- [ ] the real criterion
'
refused_body 40 '<!-- guidance --> text

- [ ] the real criterion
'

echo "==> task text GFM does not render is refused, never silently skipped"
# `- [ ]example` has no delimiter after the box, so GitHub renders it as
# prose. Skipping it would shift --index onto the wrong criterion; refusing
# keeps every selector honest.
refused_body 39 '- [ ]example prose, not a checkbox

- [ ] the real criterion
'

echo "==> an empty criterion at end of line is still a criterion"
write_issue 40 '- [ ]
'
[ "$(run_tick 40 --index 1)" = 0 ] || fail "a bare box at end of line should tick"

echo "==> a failed metadata lookup is an environment error, not 'unassigned'"
printf '%s' "$body_three" >"$tmp/b1"
cp "$tmp/b1" "$tmp/b2"
rm -f "$tmp/count" "$tmp/edited" "$tmp/state"
_rc=0
env PATH="$stub_bin:$PATH" ISSUE_BODY_DIR="" GH_REPO="" \
    STUB_COUNT="$tmp/count" STUB_BODY_1="$tmp/b1" STUB_BODY_2="$tmp/b2" \
    STUB_EDIT="$tmp/edited" STUB_STATE="$tmp/state" STUB_FAIL_META=1 \
    "$tick" --repo "$repo" --issue 30 --match 'first' >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "a failed metadata lookup should exit 2 (got $_rc)"
[ ! -f "$tmp/edited" ] || fail "a failed metadata lookup must not write"

echo "==> blockquoted fences are refused at any depth"
refused_body 38 '> ```
> > ```
> > - [ ] example nested deeper
> > ```
> ```

- [ ] the real criterion
'
refused_body 33 '> ```
> - [ ] quoted example
> ```

- [ ] the real criterion
'

echo "==> --match resolves on criterion text, never the line number"
write_issue 34 '








- [ ] alpha
- [ ] beta
'
[ "$(run_tick 34 --match '9')" = 1 ] || fail "a line number must not resolve a --match"

echo "==> an empty --match is a usage error, not a blind tick"
write_issue 35 '- [ ] the only criterion
'
[ "$(run_tick 35 --match '')" = 2 ] || fail "an empty --match should exit 2"
issue_is 35 '- [ ] the only criterion
' || fail "an empty --match must not write"

echo "==> a checkbox inside a fenced code block is not a criterion"
write_issue 31 '## Verify

```sh
grep -n "^- \[ \] example" file.md
```

- [ ] the real criterion
'
[ "$(run_tick 31 --index 1)" = 0 ] || fail "--index 1 should address the real criterion"
issue_is 31 '## Verify

```sh
grep -n "^- \[ \] example" file.md
```

- [x] the real criterion
' || fail "the fenced example must be left alone"

echo "==> a longer or tilde fence is tracked too"
write_issue 32 '~~~
- [ ] tilde-fenced
~~~

````
- [ ] backtick-fenced
````

- [ ] the real criterion
'
[ "$(run_tick 32 --index 1)" = 0 ] || fail "only one item should be selectable"
issue_is 32 '~~~
- [ ] tilde-fenced
~~~

````
- [ ] backtick-fenced
````

- [x] the real criterion
' || fail "checkboxes in either fence style must be left alone"

echo "==> indented task syntax is refused — code block, nesting depth, and lazy continuation alike"
# GitHub renders `    - [ ] x` as code under prose, as a nested item under a
# two-column parent, and as a continuation elsewhere; the profile refuses all
# of them instead of deciding, because a wrong decision ticks the wrong line.
refused_body 63 'Example:

    - [ ] example inside an indented code block

- [ ] the real criterion
'
refused_body 65 '- outer item

      - [ ] example indented into code inside the item

- [ ] the real criterion
'
refused_body 66 'Example:

    - [ ] first example line

    - [ ] second example line

- [ ] the real criterion
'
refused_body 67 '> Example:
>
>     - [ ] example inside a quoted indented code block

- [ ] the real criterion
'
refused_body 75 'Some prose
    - [ ] indented under a paragraph, which GitHub renders as prose

- [ ] the real criterion
'

echo "==> a checkbox nested exactly two spaces under a bullet parent is still a criterion"
write_issue 64 '- outer item
  - [ ] nested criterion
'
[ "$(run_tick 64 --index 1)" = 0 ] || fail "a canonical nested criterion should stay tickable"
issue_is 64 '- outer item
  - [x] nested criterion
' || fail "two spaces under a bullet item is canonical nesting"

echo "==> a wrapped criterion is still a criterion, and its continuation is not"
write_issue 74 '- [ ] a criterion too long for one line, wrapping onto
      a continuation indented four columns past the marker
- [ ] the second criterion
'
[ "$(run_tick 74 --index 2)" = 0 ] || fail "--index 2 should address the second criterion"
issue_is 74 '- [ ] a criterion too long for one line, wrapping onto
      a continuation indented four columns past the marker
- [x] the second criterion
' || fail "a wrapped continuation must not shift the index"

echo "==> quoted fences and raw HTML blocks are refused — div, table, details alike"
refused_body 73 '> ```text
>
> - [ ] example inside the quoted fence
> ```

- [ ] the real criterion
'
refused_body 68 '<div>
- [ ] example inside an html block
</div>

- [ ] the real criterion
'
refused_body 69 '<table>
<tr><td>
- [ ] example inside a table cell
</td></tr>
</table>

- [ ] the real criterion
'
refused_body 70 '<details>
<summary>Acceptance criteria</summary>

- [ ] the real criterion

</details>
'

echo "==> raw HTML in any position, bare markers, and hyphen-only lines are refused"
refused_body 76 '- <div>
  - [ ] example rendered as raw html
</div>

- [ ] the real criterion
'
refused_body 77 'Some prose
    <div>
- [ ] the real criterion
'
refused_body 78 '-     <div>
      - [ ] example indented into code

- [ ] the real criterion
'
refused_body 79 '-
    - [ ] child of an empty parent marker
'
refused_body 80 '- - -

    - [ ] example in an indented code block

- [ ] the real criterion
'

echo "==> quoted raw HTML, lazy nesting, and quoted list structure are all refused"
refused_body 81 '> <div>
> > - [ ] example inside the quoted html block

- [ ] the real criterion
'
refused_body 82 '- <div>
  raw content
- [ ] the real criterion
'
refused_body 83 '<div>
- item inside raw html

    - [ ] example in an indented code block
- [ ] the real criterion
'
refused_body 84 '- outer paragraph
continuation without indent

    - [ ] nested task item
'
refused_body 85 '- outer
  > - quoted

    - [ ] live criterion
'
refused_body 86 '- > <div>
  - [ ] live criterion in the outer item
'
refused_body 87 '> - item
- [ ] outside the quote
'
refused_body 88 '- outer
    > - [ ] quoted criterion nested under the item
'

echo "==> indented fences, deep indentation, and quoted structure keep refusing"
refused_body 89 '- item

```text
x
```

    - [ ] sample in an indented code block

- [ ] the real criterion
'
refused_body 90 '- item

  ```text
  x
  ```

  - [ ] nested criterion after a fence inside the item
'
refused_body 91 '1234567890. text

            - [ ] sample

- [ ] the real criterion
'
refused_body 92 '# Heading
2. parent
    - [ ] child
'
refused_body 93 'Some prose
2. not a list, the paragraph continues
    - [ ] still prose

- [ ] the real criterion
'
refused_body 94 'Example:

    > - [ ] example inside an indented code block

- [ ] the real criterion
'
refused_body 95 '- item
    > - [ ] quoted at two columns past the item content
'

echo "==> raw HTML, comments, tabs, and item-scoped leaf blocks are refused"
refused_body 96 'Some prose
- <div>
  raw content
2. [ ] real criterion
'
refused_body 97 "$(printf -- '-\t\t[ ] example indented into code by tabs\n\n- [ ] the real criterion\n')"
refused_body 98 "$(printf -- '-\t[ ] one tab instead of the canonical space\n')"
refused_body 99 '- # heading
following unindented prose

    - [ ] example

- [ ] the real criterion
'
refused_body 100 'Some prose <!--
hidden
-->
2. [ ] example

- [ ] the real criterion
'
refused_body 101 '<!--
- [ ] commented-out example
-->
2. [ ] real ordered criterion
'
refused_body 102 'Some prose <pre>
- [ ] inline pre content
</pre>
2. [ ] example

- [ ] the real criterion
'
refused_body 103 'Some prose
- ```text
  content
  ```
unindented prose

    - [ ] example

- [ ] the real criterion
'
refused_body 104 'Some prose
- ```text
content
```
unindented prose

- [ ] not a criterion, this is inside a container-dependent fence
'

echo "==> an autolink is not an HTML block opener"
write_issue 71 '<https://example.com/spec>
- [ ] the real criterion
'
[ "$(run_tick 71 --index 1)" = 0 ] || fail "an autolink must not hide what follows it"
issue_is 71 '<https://example.com/spec>
- [x] the real criterion
' || fail "<https://…> is an autolink, not <hr>"

echo "==> a type-6 tag inside a fence does not hide the criteria after it"
write_issue 72 '```html
<div>
```

- [ ] the real criterion
'
[ "$(run_tick 72 --index 1)" = 0 ] || fail "a fenced tag should not open an HTML block"
issue_is 72 '```html
<div>
```

- [x] the real criterion
' || fail "HTML block state must not be tracked inside a fence"

echo "==> usage errors exit 2"
[ "$(run_tick 20)" = 2 ] || fail "no selector should exit 2"
[ "$(run_tick 20 --index 0)" = 2 ] || fail "--index 0 should exit 2"
[ "$(run_tick 20 --index abc)" = 2 ] || fail "a non-numeric --index should exit 2"
_rc=0
env ISSUE_BODY_DIR="$ticks" GH_REPO="" "$tick" --repo "$repo" --issue x --index 1 >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "a non-numeric issue number should exit 2 (got $_rc)"
_rc=0
env ISSUE_BODY_DIR="$ticks" GH_REPO="" "$tick" --issue 20 --index 1 >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "a missing --repo should exit 2 (got $_rc)"
[ "$(run_tick 999 --index 1)" = 2 ] || fail "an unreadable issue should exit 2"

# --- set-issue-status.sh -----------------------------------------------------
# Fully offline: a stubbed `gh` answers the two GraphQL reads and records the
# mutation, so the field/option resolution is tested without a live board.

echo "==> set-issue-status usage errors exit 2"
for args in "--repo evanharmon1/harmon-devkit" "--issue 5 --status Todo" \
    "--repo evanharmon1/harmon-devkit --issue 5" \
    "--repo not-a-slug --issue 5 --status Todo" \
    "--repo evanharmon1/harmon-devkit --issue abc --status Todo" \
    "--repo evanharmon1/harmon-devkit --issue 5 --status"; do
    _rc=0
    # shellcheck disable=SC2086 # deliberate word splitting: each case is an argv
    "$status_sh" $args >/dev/null 2>&1 || _rc=$?
    [ "$_rc" = 2 ] || fail "'$args' should exit 2 (got $_rc)"
done

# board_stub ITEMS_JSON — a `gh` that returns ITEMS_JSON for the projectItems
# query, a fixed field set for the fields query, and logs any mutation.
board_stub() {
    cat >"$stub/gh" <<STUB
#!/bin/sh
case "\$*" in
*projectItems*) echo '$1' ;;
*ProjectV2SingleSelectField*)
    echo '{"data":{"node":{"fields":{"nodes":[{"id":"F_status","name":"Status","options":[{"id":"O_prog","name":"In Progress"},{"id":"O_todo","name":"Todo"}]},{"id":"F_agent","name":"Agent","options":[{"id":"O_cc","name":"Claude Code"}]}]}}}}'
    ;;
*updateProjectV2ItemFieldValue*)
    echo "\$*" >>"$tmp/mutations.log"
    echo '{"data":{"updateProjectV2ItemFieldValue":{"projectV2Item":{"id":"I_1"}}}}'
    ;;
*) exit 1 ;;
esac
STUB
    chmod +x "$stub/gh"
    : >"$tmp/mutations.log"
}

# run_status ARGS… -> echoes the exit code.
run_status() {
    _rc=0
    env PATH="$stub:$PATH" "$status_sh" --repo "$repo" "$@" >/dev/null 2>&1 || _rc=$?
    echo "$_rc"
}

on_board='{"data":{"repository":{"issue":{"projectItems":{"nodes":[{"id":"I_1","project":{"id":"P_1","title":"evanharmon1 Project"}}]}}}}}'

echo "==> --show reports the card's current values without writing"
cat >"$stub/gh" <<STUB
#!/bin/sh
case "\$*" in
*projectItems*) echo '$on_board' ;;
*fieldValues*)
    echo '{"data":{"node":{"fieldValues":{"nodes":[{},{"name":"Ready","field":{"name":"Status"}},{"name":"Codex","field":{"name":"Agent"}}]}}}}'
    ;;
*) echo "\$*" >>"$tmp/mutations.log"; exit 1 ;;
esac
STUB
chmod +x "$stub/gh"
: >"$tmp/mutations.log"
show_out=$(env PATH="$stub:$PATH" "$status_sh" --repo "$repo" --issue 5 --show 2>/dev/null)
grep -qx 'Status=Ready' <<<"$show_out" || fail "--show must report the current Status (got: $show_out)"
grep -qx 'Agent=Codex' <<<"$show_out" || fail "--show must report the current Agent"
[ ! -s "$tmp/mutations.log" ] || fail "--show must not write"

echo "==> --show refuses to be combined with a write"
_rc=0
env PATH="$stub:$PATH" "$status_sh" --repo "$repo" --issue 5 --show --status Todo >/dev/null 2>&1 || _rc=$?
[ "$_rc" = 2 ] || fail "--show with --status should exit 2 (got $_rc)"

echo "==> an issue on no board exits 3, not 1"
board_stub '{"data":{"repository":{"issue":{"projectItems":{"nodes":[]}}}}}'
[ "$(run_status --issue 5 --status "In Progress")" = 3 ] ||
    fail "no board is benign and must exit 3"

echo "==> a resolved field and option is written"
board_stub "$on_board"
[ "$(run_status --issue 5 --status "In Progress")" = 0 ] ||
    fail "a resolvable field should apply"
[ "$(grep -c 'F_status' "$tmp/mutations.log")" = 1 ] || fail "Status should be written once"
# The board_stub still exposes an Agent field, so this proves the script leaves
# the retired field alone even when a legacy board still carries it.
if grep -q 'F_agent' "$tmp/mutations.log"; then fail "the retired Agent field must never be written"; fi

echo "==> option names match case-insensitively (boards differ on 'In progress')"
board_stub "$on_board"
[ "$(run_status --issue 5 --status "in progress")" = 0 ] ||
    fail "option matching must be case-insensitive"

echo "==> an option the board lacks is skipped, not invented"
board_stub "$on_board"
[ "$(run_status --issue 5 --status "Ready to Merge")" = 3 ] ||
    fail "a missing option should exit 3"
[ ! -s "$tmp/mutations.log" ] || fail "a missing option must write nothing"

echo "==> --agent is retired: the removed flag is now an unknown-arg usage error (exit 2)"
board_stub "$on_board"
[ "$(run_status --issue 5 --status "Todo" --agent "Claude Code")" = 2 ] ||
    fail "the removed --agent flag must be rejected as a usage error"
[ ! -s "$tmp/mutations.log" ] || fail "a usage error must write nothing"

echo "==> a write that fails with nothing else applied is exit 1"
cat >"$stub/gh" <<STUB
#!/bin/sh
case "\$*" in
*projectItems*) echo '$on_board' ;;
*ProjectV2SingleSelectField*)
    echo '{"data":{"node":{"fields":{"nodes":[{"id":"F_status","name":"Status","options":[{"id":"O_todo","name":"Todo"}]}]}}}}'
    ;;
*F_status*) exit 1 ;;
*) exit 1 ;;
esac
STUB
chmod +x "$stub/gh"
[ "$(run_status --issue 5 --status "Todo")" = 1 ] ||
    fail "a sole failed write should exit 1"

echo "==> --dry-run resolves without mutating"
board_stub "$on_board"
[ "$(run_status --issue 5 --status "In Progress" --dry-run)" = 0 ] ||
    fail "--dry-run should resolve cleanly"
[ ! -s "$tmp/mutations.log" ] || fail "--dry-run must not write"

echo "==> two boards without --project is ambiguous, not a guess"
board_stub '{"data":{"repository":{"issue":{"projectItems":{"nodes":[{"id":"I_1","project":{"id":"P_1","title":"Board A"}},{"id":"I_2","project":{"id":"P_2","title":"Board B"}}]}}}}}'
[ "$(run_status --issue 5 --status "Todo")" = 2 ] ||
    fail "an ambiguous board must not be guessed"

echo "==> the owner's default board wins when the issue is on several"
board_stub '{"data":{"repository":{"issue":{"projectItems":{"nodes":[{"id":"I_1","project":{"id":"P_1","title":"Board A"}},{"id":"I_2","project":{"id":"P_2","title":"evanharmon1 Project"}}]}}}}}'
[ "$(run_status --issue 5 --status "Todo")" = 0 ] ||
    fail "the '<owner> Project' board should be preferred"
grep -q 'P_2' "$tmp/mutations.log" || fail "the default board's item should be the one written"

echo "==> an unreadable projectItems query is exit 2, never a silent pass"
cat >"$stub/gh" <<'STUB'
#!/bin/sh
exit 1
STUB
chmod +x "$stub/gh"
[ "$(run_status --issue 5 --status "Todo")" = 2 ] ||
    fail "a failed read could not verify and must exit 2"

# --- claim-record contract ---------------------------------------------------

echo "==> claim-record producer and consumers document operational metadata"
claim_skill="./ai/skills/universal/claim/SKILL.md"
claim_lifecycle="./ai/skills/universal/track-work/references/claim-lifecycle.md"
implement_skill="./ai/skills/universal/implement/SKILL.md"
wrap_skill="./ai/skills/universal/wrap/SKILL.md"
integrate_skill="./ai/skills/universal/integrate/SKILL.md"
for field in harness model family 'runtime environment' session 'dispatched to'; do
    grep -Fq -- "  - $field:" "$claim_skill" ||
        fail "/claim must write the $field field"
    grep -Fq -- "  - $field:" "$claim_lifecycle" ||
        fail "claim-lifecycle.md must document the $field field"
done
grep -Fq 'optional `harness`, `model`, `family`, `runtime' "$wrap_skill" ||
    fail "/wrap must accept the optional operational fields"
grep -Fq '`dispatched to`' "$wrap_skill" ||
    fail "/wrap must accept the optional dispatched-to field"
grep -Fq '`dispatched to`' "./ai/skills/universal/retro/SKILL.md" ||
    fail "/retro must surface the dispatched-to field"
grep -Fq -- '<track-work-dir>/assets/release-claim.sh' "$wrap_skill" ||
    fail "/wrap must delegate release writes to the lineage-validating helper"
grep -Fq -- 'docs/dev-loop/label-lifecycle.md' "$integrate_skill" ||
    fail "/integrate must use the canonical label transition table"
for required_handoff in \
    'track-work/assets/lifecycle-labels.sh' \
    'releasing the delivery PR mirrors on the claim branch together with the issue claim and re-reading both' \
    'then promote' \
    'does **not** release'; do
    grep -Fq -- "$required_handoff" "$integrate_skill" ||
        fail "/integrate must release chain-owned claim labels and PR mirrors via assets before promote ($required_handoff)"
done
if grep -Fq -- 'gh issue edit <n> --repo "$repo" --remove-label' "$integrate_skill"; then
    fail "/integrate must not instruct raw gh issue edit --remove-label writes at handoff"
fi
label_table="./docs/dev-loop/label-lifecycle.md"
grep -Fq -- '**release runs before promote**' "$label_table" ||
    fail "the canonical table must state release runs before promote"
grep -Fq -- '`remove`: `park`, `close` via `track-work/assets/release-claim.sh`' "$label_table" ||
    fail "the canonical table claim:* remove events must not include promote"
grep -Fq -- '| `claim/assets/claim-transaction.sh` | `--add-label` | `"$model_label"` | `claim:*` |' "$label_table" ||
    fail "the canonical table must preserve model-refinement ownership"
grep -Fq -- 'Release removes only proven' "$label_table" ||
    fail "the canonical table must retain chain-owned release"
grep -Fq -- '| `track-work/assets/clear-stage-integration.sh` | `--remove-label` | `"$label"` | `stage:integration` |' "$label_table" ||
    fail "the canonical table must inventory paired review-marker removal"
grep -Fq -- '| Label | Adding event | Removing event | Writer skill | GitHub object | Never coexists with | Asset |' "$label_table" ||
    fail "the canonical table must include the Asset column"
grep -Fq -- '| `track-work/assets/lifecycle-labels.sh` | `--add-label` | `"$add_label"` | `parked`, `merge-ready`, `stage:integration`, `blocked` |' "$label_table" ||
    fail "the canonical table must inventory lifecycle-labels.sh add writes"
grep -Fq -- '| `track-work/assets/lifecycle-labels.sh` | `--remove-label` | `"$remove_label"` | `parked`, `merge-ready`, `blocked`, `stage:implement`, `stage:challenge`, `stage:review`, `stage:security`, `stage:integration`, `fixing`, `verifying` |' "$label_table" ||
    fail "the canonical table must inventory lifecycle-labels.sh remove writes"
grep -Fq -- 'a claimed draft in integration is normal' "$label_table" ||
    fail "the canonical table must describe stage retention during pull-back"

echo "==> wrap documents the attributable partial-delivery outcome"
partial_contract="$tmp/wrap-partial-contract.md"
grep -Fq 'Four outcomes:' "$wrap_skill" || fail "/wrap must enumerate four outcomes"
for outcome in \
    '**PR open**' \
    '**Partial delivery / issue open**' \
    '**Merged / issue closed**' \
    '**Neither**'; do
    grep -Fq "$outcome" "$wrap_skill" || fail "/wrap must retain the distinct $outcome outcome"
done
awk '/^  - \*\*Partial delivery \/ issue open\*\*/ { capture = 1 }
     capture && /^  - \*\*Merged \/ issue closed\*\*/ { exit }
     capture { print }' "$wrap_skill" >"$partial_contract"
[ -s "$partial_contract" ] || fail "/wrap must define a fourth partial-delivery outcome"
for required in \
    'issue remains open' \
    'no work is currently in flight' \
    'current trusted claim record' \
    'same repository' \
    'authored by the authenticated account' \
    'head branch exactly matching the branch recorded by the current' \
    'merged after the current claim comment' \
    'no other open PR' \
    'no later trusted' \
    'Immediately before the first cleanup write' \
    'same current claim record' \
    'confirmation based on the earlier snapshot never authorizes cleanup' \
    'fail closed to maintainer confirmation'; do
    grep -Fq "$required" "$partial_contract" ||
        fail "/wrap partial delivery must require: $required"
done
grep -Fq "qualifying delivery PR's own trail" "$wrap_skill" ||
    fail "/wrap must exempt only the attributable delivery PR's newer trail"

echo "==> partial delivery restores open-issue state and explains the release"
for required in \
    'restore the exact displaced' \
    'Remove only claim-owned assignees' \
    'both the inherited chain assignee' \
    'distinct assignment' \
    'what landed' \
    'specific open work' \
    'Claim released — partial delivery landed and the remaining work is not in flight.'; do
    grep -Fq "$required" "$partial_contract" ||
        fail "/wrap partial delivery cleanup must include: $required"
done
if grep -Fq 'set-issue-status.sh' "$claim_skill"; then
    fail "/claim must not write Project status"
fi
if grep -Fq 'set-issue-status.sh' "$integrate_skill"; then
    fail "/integrate must not write Project status"
fi

echo "==> lifecycle reference distinguishes partial delivery from event release"
for required in \
    'triggers no event-driven release' \
    '/wrap` owns the attributable partial-delivery transition' \
    'event automation deliberately does not infer this state'; do
    grep -Fq "$required" "$claim_lifecycle" ||
        fail "claim lifecycle must document partial delivery: $required"
done

echo "==> exceptional takeover guidance stays manual and records exact provenance"
grep -Fq 'does not accept `--displaced-label`' "$claim_skill" ||
    fail "/claim must keep displacement outside the routine transaction helper"
grep -Fq 'Record the exact direct and chain provenance' "$claim_skill" ||
    fail "/claim manual takeover must record the provenance its approved writes established"

echo "==> implement routes every routine refresh through the claim transaction"
for required in \
    'Route every routine branch or' \
    '`assets/claim-transaction.sh`' \
    'explicit target-bound approval' \
    'fresh pre- and post-publication'; do
    grep -Fq "$required" "$implement_skill" ||
        fail "/implement transaction refresh contract is missing: $required"
done
if grep -Fq 'Post a new `Claiming —` comment' "$implement_skill"; then
    fail "/implement must not retain a manual claim-comment refresh path"
fi

echo "==> implement delegates claiming safely when an issue is unclaimed"
for required in \
    'invoke `/claim`' \
    'where the harness does not' \
    'expose the Skill tool, read and follow `/claim`'"'"'s `SKILL.md` directly' \
    'Preserve target provenance: if the target issue was inferred' \
    'confirm the inferred target with the user before'; do
    grep -Fq "$required" "$implement_skill" ||
        fail "/implement unclaimed handoff contract is missing: $required"
done

echo "==> claim lifecycle consumers preserve chain-owned cleanup targets"
retro_skill="./ai/skills/universal/retro/SKILL.md"
grep -Fq 'deduplicated assignee-login set' "$claim_lifecycle" ||
    fail "claim lifecycle must preserve the full proven assignee ownership set"
grep -Fq 'proves every' "$wrap_skill" ||
    fail "/wrap hand-back must prove inherited cleanup targets across the full lineage"
grep -Fq 'Discovery trust is deliberately read-only' "$retro_skill" ||
    fail "/retro must keep stale-claim discovery separate from cleanup trust"

# --- release-claim.sh --------------------------------------------------------
# Fully offline: a stubbed `gh` serves comment/issue JSON from scenario files
# and logs every write, so the claim parsing, trust gate, and provenance
# honouring are tested without touching a live issue.

release_sh="./ai/skills/universal/track-work/assets/release-claim.sh"
rc_bin="$tmp/rcbin"
mkdir -p "$rc_bin"
rc_comments="$tmp/rc-comments.json"
rc_issue="$tmp/rc-issue.json"
rc_timeline="$tmp/rc-timeline.json"
rc_log="$tmp/rc-writes.log"
rc_body="$tmp/rc-body.txt"
cat >"$rc_bin/gh" <<'STUB'
#!/bin/sh
# Scenario knobs via env: RC_COMMENTS_FILE (comment pages JSON), RC_ISSUE_FILE
# (issue JSON), RC_FAIL_MATCH (substring that forces a failure), RC_LOG,
# RC_BODY_OUT (where a posted comment body lands).
if [ -n "${RC_FAIL_MATCH:-}" ]; then
    case "$*" in
    *"$RC_FAIL_MATCH"*)
        echo "stub: forced failure for: $*" >&2
        exit 1
        ;;
    esac
fi
case "$*" in
*--slurp*timeline*)
    [ "${RC_TIMELINE_FAIL:-0}" -eq 0 ] || exit 1
    cat "$RC_TIMELINE_FILE"
    ;;
*--slurp*comments*)
    # Two-phase mode: with RC_COMMENTS_FILE2 set, the first fetch serves
    # RC_COMMENTS_FILE and every later fetch serves RC_COMMENTS_FILE2 —
    # simulating ground that shifts between read and the pre-write re-read.
    if [ -n "${RC_COMMENTS_FILE2:-}" ] && [ -e "${RC_STATE:-/nonexistent}" ]; then
        cat "$RC_COMMENTS_FILE2"
    else
        if [ -n "${RC_STATE:-}" ]; then : >"$RC_STATE"; fi
        cat "$RC_COMMENTS_FILE"
    fi
    ;;
*"issue edit"*)
    echo "$*" >>"$RC_LOG"
    shift 2
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --remove-label)
            jq --arg v "$2" '.labels |= map(select(.name != $v))' "$RC_ISSUE_FILE" >"$RC_ISSUE_FILE.next" &&
                mv "$RC_ISSUE_FILE.next" "$RC_ISSUE_FILE"
            shift 2
            ;;
        --add-label)
            jq --arg v "$2" '.labels = ((.labels + [{name: $v}]) | unique_by(.name))' "$RC_ISSUE_FILE" >"$RC_ISSUE_FILE.next" &&
                mv "$RC_ISSUE_FILE.next" "$RC_ISSUE_FILE"
            shift 2
            ;;
        --remove-assignee)
            jq --arg v "$2" '.assignees |= map(select(.login != $v))' "$RC_ISSUE_FILE" >"$RC_ISSUE_FILE.next" &&
                mv "$RC_ISSUE_FILE.next" "$RC_ISSUE_FILE"
            shift 2
            ;;
        --add-assignee)
            jq --arg v "$2" '.assignees = ((.assignees + [{login: $v}]) | unique_by(.login))' "$RC_ISSUE_FILE" >"$RC_ISSUE_FILE.next" &&
                mv "$RC_ISSUE_FILE.next" "$RC_ISSUE_FILE"
            shift 2
            ;;
        *) shift ;;
        esac
    done
    ;;
*"issue comment"*)
    echo "$*" >>"$RC_LOG"
    cat >"$RC_BODY_OUT"
    ;;
*"issue view"*)
    printf '%s\n' '{"closedByPullRequestsReferences":[]}'
    ;;
*"pr list"*)
    printf '%s\n' '[]'
    ;;
*"api repos/"*)
    # Same two-phase trick for the issue itself (state flips mid-run).
    if [ -n "${RC_ISSUE_FILE2:-}" ] && [ -e "${RC_STATE:-/nonexistent}" ]; then
        cat "$RC_ISSUE_FILE2"
    else
        cat "$RC_ISSUE_FILE"
    fi
    ;;
*)
    echo "stub: unexpected gh $*" >&2
    exit 1
    ;;
esac
STUB
chmod +x "$rc_bin/gh"

# rc_scenario COMMENTS_JSON ISSUE_JSON — reset the logs and lay the fixtures.
rc_state="$tmp/rc-state"
rc_scenario() {
    printf '%s' "$1" >"$rc_comments"
    printf '%s' "$2" >"$rc_issue"
    # Unless a test replaces the fixture, model every Claiming author as
    # assigned at publication. Release lineage now requires that historical
    # trust proof; owner-authored claims also remain valid independently.
    jq '[[.. | objects
        | select((.body? // "") | startswith("Claiming —"))
        | {event:"assigned", created_at:"2025-12-31T23:59:59Z",
           assignee:{login:.user.login}}]]' "$rc_comments" >"$rc_timeline"
    : >"$rc_log"
    : >"$rc_body"
    rm -f "$rc_state"
}

# run_release ARGS… -> echoes the exit code.
run_release() {
    _rc=0
    env PATH="$rc_bin:$PATH" GH_REPO="" \
        RC_COMMENTS_FILE="$rc_comments" RC_ISSUE_FILE="$rc_issue" \
        RC_TIMELINE_FILE="$rc_timeline" RC_TIMELINE_FAIL="${RC_TIMELINE_FAIL:-0}" \
        RC_COMMENTS_FILE2="${RC_COMMENTS_FILE2:-}" \
        RC_ISSUE_FILE2="${RC_ISSUE_FILE2:-}" RC_STATE="$rc_state" \
        RC_FAIL_MATCH="${RC_FAIL_MATCH:-}" RC_LOG="$rc_log" RC_BODY_OUT="$rc_body" \
        "$release_sh" --repo "$repo" --issue 5 "$@" >/dev/null 2>"$tmp/release.err" || _rc=$?
    echo "$_rc"
}

# Comment-page JSON builders (the --slurp shape: an array of pages).
rc_page() { jq -n '[$ARGS.positional]' --jsonargs "$@"; }
# rc_comment LOGIN BODY [ID] [CREATED_AT] [ASSOCIATION] [UPDATED_AT]
rc_comment() {
    _c="${4:-2026-01-01T00:00:00Z}"
    jq -n --arg l "$1" --arg b "$2" --arg i "${3:-1}" \
        --arg c "$_c" --arg a "${5:-OWNER}" --arg u "${6:-$_c}" \
        '{id: ($i | tonumber), created_at: $c, updated_at: $u,
          author_association: $a, user: {login: $l}, body: $b}'
}

body_v1='Claiming — starting implementation on branch b (session s).

Claim record (for `/wrap` — undo only what this claim added):
- assignee added by this claim: yes
- `agent:` label added by this claim: agent:claude-code
- `agent:` label displaced by this claim: none'

issue_closed_full='{"state":"closed","labels":[{"name":"bug"},{"name":"agent:claude-code"}],"assignees":[{"login":"evanharmon1"}]}'

echo "==> release-claim usage errors exit 2"
for args in "--repo $repo" "--repo $repo --issue 5" "--repo bad --issue 5 --reason r" \
    "--repo $repo --issue abc --reason r"; do
    _rc=0
    # shellcheck disable=SC2086 # deliberate word splitting: each case is an argv
    "$release_sh" $args >/dev/null 2>&1 || _rc=$?
    [ "$_rc" = 2 ] || fail "release-claim '$args' should exit 2 (got $_rc)"
done

echo "==> a v1 record releases label, assignee, and posts the supersede comment"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
[ "$(run_release --reason 'issue closed (completed)')" = 0 ] || fail "v1 full release should exit 0"
grep -q -- '--remove-label agent:claude-code' "$rc_log" || fail "v1 release must remove the recorded label"
grep -q -- '--remove-assignee evanharmon1' "$rc_log" || fail "v1 release must remove the claim author's assignment"
grep -q 'issue comment' "$rc_log" || fail "the supersede comment must be posted"

echo "==> the supersede comment's first line is the exact contract literal"
grep -Fxq 'Claim released — issue closed (completed). (Supersedes the claim record above.)' < <(head -1 "$rc_body") ||
    fail "release comment first line must match the contract (got: $(head -1 "$rc_body"))"

echo "==> release requires uninterrupted label ownership after the current leaf"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
printf '%s' '[[{"event":"unlabeled","created_at":"2026-01-02T00:00:00Z","label":{"name":"agent:claude-code"}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 3 ] || fail "a removed and re-added label must fail closed"
[ ! -s "$rc_log" ] || fail "broken label continuity must trigger zero writes"

echo "==> release requires uninterrupted assignee ownership after the current leaf"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
printf '%s' '[[{"event":"unassigned","created_at":"2026-01-02T00:00:00Z","assignee":{"login":"evanharmon1"}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 3 ] || fail "a removed and re-added assignee must fail closed"
[ ! -s "$rc_log" ] || fail "broken assignee continuity must trigger zero writes"

echo "==> release fails closed on unreadable or malformed continuity evidence"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
[ "$(RC_TIMELINE_FAIL=1 run_release --reason r)" = 2 ] || fail "an unreadable timeline must fail closed"
[ ! -s "$rc_log" ] || fail "an unreadable timeline must trigger zero writes"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
printf '%s' '[[{"event":"unlabeled","created_at":"2026-01-02T00:00:00Z","label":{}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 2 ] || fail "a malformed timeline must fail closed"
[ ! -s "$rc_log" ] || fail "a malformed timeline must trigger zero writes"

echo "==> removals before the current leaf do not block an uninterrupted release"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
printf '%s' '[[{"event":"unlabeled","created_at":"2025-12-31T00:00:00Z","label":{"name":"agent:claude-code"}},{"event":"unassigned","created_at":"2025-12-31T00:00:00Z","assignee":{"login":"evanharmon1"}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 0 ] || fail "pre-claim history must not block uninterrupted release"
grep -q -- '--remove-label agent:claude-code' "$rc_log" || fail "uninterrupted release must remove the label"
grep -q -- '--remove-assignee evanharmon1' "$rc_log" || fail "uninterrupted release must remove the assignee"

echo "==> a legacy 'yes' record removes the live agent:* labels"
body_legacy="$(printf '%s' "$body_v1" | sed 's/agent:claude-code$/yes/')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_legacy")")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"},{"name":"agent:codex"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "legacy release should exit 0"
grep -q -- '--remove-label agent:claude-code' "$rc_log" || fail "legacy release must remove live agent labels"
grep -q -- '--remove-label agent:codex' "$rc_log" || fail "legacy release must remove every live agent label"

# --- claim:* vocabulary (the model-centric family replacing agent:*) ----------
# The rolling transition (harmon-init#620) migrates the live-claim label from
# `agent:*` to `claim:<family>[:<model>]`. release-claim.sh must recognize the
# new family exactly as it does the legacy one: a record naming a `claim:*`
# label at family level and with an optional model segment, and the `yes`
# fallback sweeping live `claim:*` labels alongside any legacy `agent:*` ones.
# body_v2 rewrites body_v1's field prefix and value to the new family.
body_v2="$(printf '%s' "$body_v1" | sed 's/`agent:` label/`claim:` label/g; s/agent:claude-code/claim:claude/')"
body_extended="$(printf '%s' "$body_v2" | awk '
    { print }
    /Claim record/ {
        print "- harness: Codex CLI"
        print "- model: gpt-5"
        print "- session: claim-record-fields-450"
        print "- dispatched to: implementer (family gpt, model gpt-5.6-terra)"
    }
')"
issue_closed_claim='{"state":"closed","labels":[{"name":"bug"},{"name":"claim:claude"}],"assignees":[{"login":"evanharmon1"}]}'

echo "==> a legacy claim:* record without operational metadata still releases"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v2")")" "$issue_closed_claim"
[ "$(run_release --reason 'issue closed (completed)')" = 0 ] || fail "a claim:* record release should exit 0"
grep -q -- '--remove-label claim:claude' "$rc_log" || fail "a claim:* record must remove the named claim: label"
grep -q -- '--remove-assignee evanharmon1' "$rc_log" || fail "a claim:* record must still remove the assignment"

echo "==> an extended claim record ignores operational metadata and releases"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_extended")")" "$issue_closed_claim"
[ "$(run_release --reason 'issue closed (completed)')" = 0 ] ||
    fail "an extended claim record release should exit 0"
grep -q -- '--remove-label claim:claude' "$rc_log" ||
    fail "operational metadata must not change the recorded label removal"
grep -q -- '--remove-assignee evanharmon1' "$rc_log" ||
    fail "operational metadata must not change the recorded assignee removal"

echo "==> a family+model claim label (claim:claude:opus) is released verbatim"
body_model="$(printf '%s' "$body_v2" | sed 's/claim:claude/claim:claude:opus/g')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_model")")" \
    '{"state":"closed","labels":[{"name":"claim:claude:opus"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "a model-segmented claim label should release"
grep -q -- '--remove-label claim:claude:opus' "$rc_log" || fail "the optional :model segment must be preserved in the removal"

echo "==> a model refinement releases both chain-owned family and model labels"
body_model_refinement="$(printf '%s' "$body_v2" |
    sed 's/label added by this claim: claim:claude/label added by this claim: no/')
- claim: model label added by this claim: claim:claude:opus
- assignee owned by this claim chain: yes
- assignee logins owned by this claim chain: evanharmon1
- claim: label owned by this claim chain: claim:claude
- claim: model label owned by this claim chain: claim:claude:opus
- claim: label displaced by this claim chain: none"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v2" 1)" \
    "$(rc_comment evanharmon1 "$body_model_refinement" 2)")" \
    '{"state":"closed","labels":[{"name":"claim:claude"},{"name":"claim:claude:opus"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "a family+model refinement should release: $(cat "$tmp/release.err")"
grep -q -- '--remove-label claim:claude' "$rc_log" || fail "the chain-owned family label must be removed"
grep -q -- '--remove-label claim:claude:opus' "$rc_log" || fail "the chain-owned model refinement must be removed"

echo "==> an owned model refinement may coexist with an unowned live family marker"
body_model_only_owned="$(printf '%s' "$body_model_refinement" |
    sed 's/^- claim: label owned by this claim chain: claim:claude$/- claim: label owned by this claim chain: no/')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_model_only_owned")")" \
    '{"state":"closed","labels":[{"name":"claim:claude"},{"name":"claim:claude:opus"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "an owned model over an unowned family should release: $(cat "$tmp/release.err")"
grep -q -- '--remove-label claim:claude:opus' "$rc_log" || fail "the owned model refinement must be removed"
if grep -q -- '--remove-label claim:claude\($\| \)' "$rc_log"; then
    fail "the unowned family marker must remain"
fi

echo "==> model ownership fields accept only a matching model refinement"
for invalid_model_label in claim:claude agent:claude-code claim:gpt:opus; do
    invalid_model_body="$(printf '%s' "$body_model_refinement" |
        sed "s/claim:claude:opus/$invalid_model_label/g")"
    rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$invalid_model_body")")" \
        '{"state":"closed","labels":[{"name":"claim:claude"}],"assignees":[{"login":"evanharmon1"}]}'
    [ "$(run_release --reason r)" = 2 ] ||
        fail "invalid model ownership '$invalid_model_label' must fail closed"
    [ ! -s "$rc_log" ] || fail "invalid model ownership must trigger zero writes"
done

echo "==> legacy family aliases bind model refinements to their finite family"
legacy_family_predecessor="$(printf '%s' "$body_v2" | sed 's/claim:claude/agent:claude-code/g')"
legacy_model_refinement="$(printf '%s' "$body_model_refinement" |
    sed 's/claim: label owned by this claim chain: claim:claude$/claim: label owned by this claim chain: agent:claude-code/')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$legacy_family_predecessor" 1)" \
    "$(rc_comment evanharmon1 "$legacy_model_refinement" 2)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"},{"name":"claim:claude:opus"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "a matching legacy family/model refinement should release"

legacy_model_mismatch="$(printf '%s' "$legacy_model_refinement" | sed 's/claim:claude:opus/claim:gpt:terra/g')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$legacy_family_predecessor" 1)" \
    "$(rc_comment evanharmon1 "$legacy_model_mismatch" 2)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"},{"name":"claim:gpt:terra"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 2 ] || fail "a mismatched legacy family/model refinement must fail closed"
[ ! -s "$rc_log" ] || fail "legacy family/model mismatch must trigger zero writes"

echo "==> a legacy 'yes' record sweeps live claim:* labels too, not only agent:*"
body_yes_claim="$(printf '%s' "$body_v2" | sed 's/claim:claude$/yes/')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_yes_claim")")" \
    '{"state":"closed","labels":[{"name":"claim:claude"},{"name":"agent:codex"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "a 'yes' record over claim:* labels should exit 0"
grep -q -- '--remove-label claim:claude' "$rc_log" || fail "the 'yes' fallback must sweep live claim:* labels"
grep -q -- '--remove-label agent:codex' "$rc_log" || fail "the 'yes' fallback must sweep legacy agent:* labels in the same pass"

echo "==> 'assignee added: no' leaves the assignee in place"
body_noassign="$(printf '%s' "$body_v1" | sed 's/^- assignee added by this claim: yes/- assignee added by this claim: no/')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_noassign")")" "$issue_closed_full"
[ "$(run_release --reason r)" = 0 ] || fail "no-assignee release should exit 0"
if grep -q -- '--remove-assignee' "$rc_log"; then fail "an assignee the claim did not add must stay"; fi

# A v2 leaf carries ownership across a refresh or crash-recovery takeover. Its
# direct fields deliberately say it added nothing: releasing it must use the
# claim-chain fields rather than strand the predecessor's markers (#533/#537).
body_chain_takeover="$(printf '%s' "$body_noassign" | sed 's/agent:claude-code$/no/')
- assignee owned by this claim chain: yes
- assignee login owned by this claim chain: evanharmon1
- agent: label owned by this claim chain: agent:claude-code
- agent: label displaced by this claim chain: none"
echo "==> a refreshed current record releases inherited predecessor ownership"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_takeover" 2)")" "$issue_closed_full"
[ "$(run_release --reason r)" = 0 ] || fail "a chain-owned refreshed claim should release"
grep -q -- '--remove-label agent:claude-code' "$rc_log" ||
    fail "the current chain record must remove the inherited label"
grep -q -- '--remove-assignee evanharmon1' "$rc_log" ||
    fail "the current chain record must remove the inherited assignee"

echo "==> a never-assigned collaborator claim cannot poison trusted lineage"
body_collaborator_poison="$(printf '%s' "$body_v1" | sed 's/agent:claude-code/agent:codex/g')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1)" \
    "$(rc_comment collaborator "$body_collaborator_poison" 2 '2026-01-01T00:01:00Z' COLLABORATOR)" \
    "$(rc_comment evanharmon1 "$body_chain_takeover" 3 '2026-01-01T00:02:00Z')")" \
    "$issue_closed_full"
printf '%s' '[[]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 0 ] || fail "an unassigned collaborator record must be excluded from lineage"
grep -q -- '--remove-label agent:claude-code' "$rc_log" ||
    fail "trusted lineage must retain its family cleanup authority"
if grep -q -- '--remove-label agent:codex' "$rc_log"; then
    fail "an unassigned collaborator must not grant label cleanup authority"
fi

echo "==> a historical body edited after unassignment grants zero cleanup authority"
body_label_only_leaf="$(printf '%s' "$body_chain_takeover" |
    sed 's/assignee owned by this claim chain: yes/assignee owned by this claim chain: no/; s/assignee login owned by this claim chain: evanharmon1/assignee login owned by this claim chain: none/')"
rc_scenario "$(rc_page \
    "$(rc_comment collaborator "$body_v1" 1 '2026-01-01T00:01:00Z' COLLABORATOR '2026-01-01T00:03:00Z')" \
    "$(rc_comment evanharmon1 "$body_label_only_leaf" 2 '2026-01-01T00:04:00Z')")" \
    "$issue_closed_full"
printf '%s' '[[{"event":"assigned","created_at":"2026-01-01T00:00:00Z","assignee":{"login":"collaborator"}},{"event":"unassigned","created_at":"2026-01-01T00:02:00Z","assignee":{"login":"collaborator"}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 2 ] || fail "an edit after unassignment must not prove historical ownership"
[ ! -s "$rc_log" ] || fail "an edit after unassignment must trigger zero writes"

echo "==> same-second assignment and body version are ambiguous"
rc_scenario "$(rc_page \
    "$(rc_comment collaborator "$body_v1" 1 '2026-01-01T00:01:00Z' COLLABORATOR)" \
    "$(rc_comment evanharmon1 "$body_label_only_leaf" 2 '2026-01-01T00:02:00Z')")" \
    "$issue_closed_full"
printf '%s' '[[{"event":"assigned","created_at":"2026-01-01T00:01:00Z","assignee":{"login":"collaborator"}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 2 ] || fail "same-second assignment must not prove historical ownership"
[ ! -s "$rc_log" ] || fail "same-second assignment ambiguity must trigger zero writes"

echo "==> an edit while continuously assigned remains trusted"
rc_scenario "$(rc_page \
    "$(rc_comment collaborator "$body_v1" 1 '2026-01-01T00:01:00Z' COLLABORATOR '2026-01-01T00:03:00Z')" \
    "$(rc_comment evanharmon1 "$body_label_only_leaf" 2 '2026-01-01T00:04:00Z')")" \
    "$issue_closed_full"
printf '%s' '[[{"event":"assigned","created_at":"2026-01-01T00:00:00Z","assignee":{"login":"collaborator"}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 0 ] || fail "a safely ordered edit during continuous assignment should release"
grep -q -- '--remove-label agent:claude-code' "$rc_log" ||
    fail "continuous historical trust must preserve label cleanup authority"

echo "==> a reassignment starts a new trusted body-version interval"
rc_scenario "$(rc_page \
    "$(rc_comment collaborator "$body_v1" 1 '2026-01-01T00:01:00Z' COLLABORATOR '2026-01-01T00:03:00Z')" \
    "$(rc_comment evanharmon1 "$body_label_only_leaf" 2 '2026-01-01T00:04:00Z')")" \
    "$issue_closed_full"
printf '%s' '[[{"event":"assigned","created_at":"2026-01-01T00:00:00Z","assignee":{"login":"collaborator"}},{"event":"unassigned","created_at":"2026-01-01T00:01:00Z","assignee":{"login":"collaborator"}},{"event":"assigned","created_at":"2026-01-01T00:02:00Z","assignee":{"login":"collaborator"}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 0 ] || fail "a safely ordered reassignment should trust the new body version"
grep -q -- '--remove-label agent:claude-code' "$rc_log" ||
    fail "the new trusted assignment interval must preserve label cleanup authority"

echo "==> an edit during an unassigned gap stays untrusted after later reassignment"
rc_scenario "$(rc_page \
    "$(rc_comment collaborator "$body_v1" 1 '2026-01-01T00:00:30Z' COLLABORATOR '2026-01-01T00:02:00Z')" \
    "$(rc_comment evanharmon1 "$body_label_only_leaf" 2 '2026-01-01T00:04:00Z')")" \
    "$issue_closed_full"
printf '%s' '[[{"event":"assigned","created_at":"2026-01-01T00:00:00Z","assignee":{"login":"collaborator"}},{"event":"unassigned","created_at":"2026-01-01T00:01:00Z","assignee":{"login":"collaborator"}},{"event":"assigned","created_at":"2026-01-01T00:03:00Z","assignee":{"login":"collaborator"}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 2 ] || fail "a later reassignment must not trust a body version published during the gap"
[ ! -s "$rc_log" ] || fail "an untrusted gap edit must trigger zero writes"

echo "==> a takeover's direct label displacement is restored by a later open hand-back"
body_displaced_takeover="$(printf '%s' "$body_v1" |
    sed 's/label displaced by this claim: none/label displaced by this claim: agent:codex/')
- assignee owned by this claim chain: yes
- assignee logins owned by this claim chain: evanharmon1
- agent: label owned by this claim chain: agent:claude-code
- agent: label displaced by this claim chain: agent:codex"
predecessor_displaced_takeover="$(printf '%s' "$body_v1" |
    sed 's/agent:claude-code/agent:codex/g')"
rc_scenario "$(rc_page "$(rc_comment collaborator "$predecessor_displaced_takeover" 1)" \
    "$(rc_comment evanharmon1 "$body_displaced_takeover" 2)")" \
    '{"state":"open","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "a directly displaced takeover label should hand back"
grep -q -- '--remove-label agent:claude-code' "$rc_log" ||
    fail "the takeover's chain-owned label must be removed"
grep -q -- '--add-label agent:codex' "$rc_log" ||
    fail "the takeover's directly displaced predecessor label must be restored"

echo "==> a cross-account takeover releases the inherited assignee by recorded login"
body_chain_cross_account="$(printf '%s' "$body_chain_takeover" |
    sed 's/assignee login owned by this claim chain: evanharmon1/assignee login owned by this claim chain: collaborator/')"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_cross_account" 2)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "a cross-account chain claim should release"
grep -q -- '--remove-assignee collaborator' "$rc_log" ||
    fail "the recorded inherited assignee must be removed"
if grep -q -- '--remove-assignee evanharmon1' "$rc_log"; then
    fail "the replacement author must not replace the inherited assignee target"
fi

echo "==> a cross-account takeover releases both directly and inherited owned assignees"
body_chain_cross_both="$(printf '%s' "$body_v1" | sed 's/agent:claude-code$/no/')
- assignee owned by this claim chain: yes
- assignee login owned by this claim chain: collaborator
- agent: label owned by this claim chain: agent:claude-code
- agent: label displaced by this claim chain: none"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" "$(rc_comment evanharmon1 "$body_chain_cross_both" 2)")" '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"},{"login":"evanharmon1"},{"login":"unrelated"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "both owned assignees should release"
grep -q -- '--remove-assignee collaborator' "$rc_log" || fail "inherited assignee must be removed"
grep -q -- '--remove-assignee evanharmon1' "$rc_log" || fail "direct assignee must be removed"
if grep -q -- '--remove-assignee unrelated' "$rc_log"; then fail "unrelated assignee must remain"; fi

echo "==> failed dual-assignee comment does not reassign either owner"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" "$(rc_comment evanharmon1 "$body_chain_cross_both" 2)")" '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"},{"login":"evanharmon1"},{"login":"unrelated"}]}'
[ "$(RC_FAIL_MATCH='issue comment' run_release --reason r)" = 1 ] || fail "failed dual-assignee comment should exit 1"
if grep -q -- '--add-assignee' "$rc_log"; then
    fail "failed dual-assignee comment must not create new assignment intervals"
fi

# The plural v3 companion carries the complete bounded ownership set through
# every takeover. Each leaf adds its own direct assignment to the inherited
# set, so the third leaf can release all three without touching a fourth,
# unrelated assignee.
body_chain_plural_second="$(printf '%s' "$body_v1" | sed 's/agent:claude-code$/no/')
- assignee owned by this claim chain: yes
- assignee logins owned by this claim chain: collaborator evanharmon1
- agent: label owned by this claim chain: agent:claude-code
- agent: label displaced by this claim chain: none"
body_chain_plural_third="$(printf '%s' "$body_v1" | sed 's/agent:claude-code$/no/')
- assignee owned by this claim chain: yes
- assignee logins owned by this claim chain: collaborator evanharmon1 third-owner
- agent: label owned by this claim chain: agent:claude-code
- agent: label displaced by this claim chain: none"
issue_repeated_takeover='{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"},{"login":"evanharmon1"},{"login":"third-owner"},{"login":"unrelated"}]}'

echo "==> repeated takeovers release every proven chain-owned assignee and preserve unrelated assignees"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)" \
    "$(rc_comment third-owner "$body_chain_plural_third" 3)")" "$issue_repeated_takeover"
[ "$(run_release --reason r)" = 0 ] || fail "a repeated takeover should release"
for login in collaborator evanharmon1 third-owner; do
    grep -q -- "--remove-assignee $login" "$rc_log" ||
        fail "repeated takeover must remove proven assignee $login"
done
if grep -q -- '--remove-assignee unrelated' "$rc_log"; then fail "repeated takeover must preserve unrelated assignees"; fi

echo "==> comma-canonical v3 lineage releases A to B to C and rejects a forged target"
body_comma_a="$body_v1
- assignee logins owned by this claim chain: collaborator
- agent: label owned by this claim chain: agent:claude-code
- agent: label displaced by this claim chain: none"
body_comma_b="$(printf '%s' "$body_v1" | sed 's/agent:claude-code$/no/')
- assignee logins owned by this claim chain: collaborator,evanharmon1
- agent: label owned by this claim chain: agent:claude-code
- agent: label displaced by this claim chain: none"
body_comma_c="$(printf '%s' "$body_v1" | sed 's/agent:claude-code$/no/')
- assignee logins owned by this claim chain: collaborator,evanharmon1,third-owner
- agent: label owned by this claim chain: agent:claude-code
- agent: label displaced by this claim chain: none"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_comma_a" 1)" \
    "$(rc_comment evanharmon1 "$body_comma_b" 2)" \
    "$(rc_comment third-owner "$body_comma_c" 3)")" "$issue_repeated_takeover"
[ "$(run_release --reason r)" = 0 ] || fail "comma-canonical A→B→C lineage should release"
for login in collaborator evanharmon1 third-owner; do
    grep -q -- "--remove-assignee $login" "$rc_log" ||
        fail "comma-canonical lineage must remove proven assignee $login"
done
if grep -q -- '--remove-assignee unrelated' "$rc_log"; then fail "comma-canonical lineage must preserve unrelated assignees"; fi

body_comma_forged="$(printf '%s' "$body_comma_c" |
    sed 's/collaborator,evanharmon1,third-owner/collaborator,evanharmon1,mallory,third-owner/')"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_comma_a" 1)" \
    "$(rc_comment evanharmon1 "$body_comma_b" 2)" \
    "$(rc_comment third-owner "$body_comma_forged" 3)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"},{"login":"evanharmon1"},{"login":"mallory"},{"login":"third-owner"}]}'
[ "$(run_release --reason r)" = 2 ] || fail "comma-canonical forged inheritance must fail closed"
[ ! -s "$rc_log" ] || fail "comma-canonical forged inheritance must write nothing"

echo "==> a forged chain-displaced target fails lineage proof"
body_displaced_forged="$(printf '%s' "$body_comma_c" |
    sed 's/label displaced by this claim chain: none/label displaced by this claim chain: agent:codex/')"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_comma_a" 1)" \
    "$(rc_comment evanharmon1 "$body_comma_b" 2)" \
    "$(rc_comment third-owner "$body_displaced_forged" 3)")" \
    '{"state":"open","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"},{"login":"evanharmon1"},{"login":"third-owner"}]}'
[ "$(run_release --reason r)" = 2 ] || fail "a forged displaced-label target must fail closed"
[ ! -s "$rc_log" ] || fail "a forged displaced-label target must trigger zero writes"

echo "==> a forged inherited login absent from the trusted predecessor record fails closed"
body_chain_plural_forged="$(printf '%s' "$body_chain_plural_third" |
    sed 's/collaborator evanharmon1 third-owner/collaborator evanharmon1 mallory third-owner/')"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)" \
    "$(rc_comment third-owner "$body_chain_plural_forged" 3)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"},{"login":"evanharmon1"},{"login":"mallory"},{"login":"third-owner"}]}'
[ "$(run_release --reason r)" = 2 ] || fail "an unproven inherited login must fail closed"
[ ! -s "$rc_log" ] || fail "an unproven inherited login must trigger zero writes"

echo "==> a takeover that drops a live predecessor-owned login fails closed"
body_chain_plural_missing="$(printf '%s' "$body_chain_plural_third" |
    sed 's/collaborator evanharmon1 third-owner/evanharmon1 third-owner/')"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)" \
    "$(rc_comment third-owner "$body_chain_plural_missing" 3)")" "$issue_repeated_takeover"
[ "$(run_release --reason r)" = 2 ] || fail "dropping proven live ownership must fail closed"
[ ! -s "$rc_log" ] || fail "a dropped predecessor-owned login must trigger zero writes"

echo "==> a refresh may omit a predecessor owner already absent before transfer"
body_chain_plural_transfer="$(printf '%s' "$body_chain_plural_third" |
    sed 's/collaborator evanharmon1 third-owner/evanharmon1 third-owner/')"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)" \
    "$(rc_comment third-owner "$body_chain_plural_transfer" 3)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"evanharmon1"},{"login":"third-owner"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "a transfer must accept an already-absent predecessor owner"
for login in evanharmon1 third-owner; do
    grep -q -- "--remove-assignee $login" "$rc_log" ||
        fail "the transferred claim must release remaining owner $login"
done

echo "==> a partial predecessor v2 chain cannot prove inherited ownership"
body_chain_predecessor_partial="$(printf '%s' "$body_chain_plural_second" |
    sed '/agent: label owned by this claim chain:/d; /agent: label displaced by this claim chain:/d')"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_predecessor_partial" 2)" \
    "$(rc_comment third-owner "$body_chain_plural_third" 3)")" "$issue_repeated_takeover"
[ "$(run_release --reason r)" = 2 ] || fail "a partial predecessor chain must fail closed"
[ ! -s "$rc_log" ] || fail "a partial predecessor chain must trigger zero writes"

echo "==> model fields cannot stand in for predecessor base-label provenance"
body_chain_predecessor_model_only="$(printf '%s' "$body_chain_plural_second" |
    sed 's/label added by this claim:/model label added by this claim:/; s/label owned by this claim chain:/model label owned by this claim chain:/')"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_predecessor_model_only" 2)" \
    "$(rc_comment third-owner "$body_chain_plural_third" 3)")" "$issue_repeated_takeover"
[ "$(run_release --reason r)" = 2 ] || fail "model-only predecessor provenance must fail closed"
[ ! -s "$rc_log" ] || fail "model-only predecessor provenance must trigger zero writes"

echo "==> predecessor model provenance must refine its recorded family"
body_chain_predecessor_model_mismatch="$(printf '%s' "$body_chain_plural_second" |
    sed 's/agent:claude-code/claim:claude/g')
- claim: model label added by this claim: claim:gpt:terra
- claim: model label owned by this claim chain: claim:gpt:terra"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_predecessor_model_mismatch" 2)" \
    "$(rc_comment third-owner "$body_chain_plural_third" 3)")" "$issue_repeated_takeover"
[ "$(run_release --reason r)" = 2 ] || fail "mismatched predecessor model provenance must fail closed"
[ ! -s "$rc_log" ] || fail "mismatched predecessor model provenance must trigger zero writes"

echo "==> a claim-chain assignee list is bounded at ten logins"
body_chain_plural_too_many="$(printf '%s' "$body_chain_plural_third" |
    sed 's/collaborator evanharmon1 third-owner/a1 a2 a3 a4 a5 a6 a7 a8 a9 a10 a11/')"
rc_scenario "$(rc_page "$(rc_comment third-owner "$body_chain_plural_too_many" 1)")" "$issue_repeated_takeover"
[ "$(run_release --reason r)" = 2 ] || fail "an oversized claim-chain assignee list must fail closed"
[ ! -s "$rc_log" ] || fail "an oversized claim-chain assignee list must trigger zero writes"

echo "==> failed repeated-takeover comment does not reassign removed owners"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)" \
    "$(rc_comment third-owner "$body_chain_plural_third" 3)")" "$issue_repeated_takeover"
[ "$(RC_FAIL_MATCH='issue comment' run_release --reason r)" = 1 ] ||
    fail "failed repeated-takeover comment should exit 1"
if grep -q -- '--add-assignee' "$rc_log"; then
    fail "comment failure must not create independently owned assignment intervals"
fi

echo "==> partial inherited removal retries from durable predecessor provenance"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "retry must accept already-removed proven inherited owner"

echo "==> a predecessor with neither write association nor an assignment event cannot prove inherited ownership"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1 '2026-01-01T00:00:00Z' NONE)" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"},{"login":"evanharmon1"}]}'
# Override rc_scenario's default (every Claiming author modeled as assigned):
# this predecessor must prove genuinely untrusted — no write-shaped
# author_association AND no assigned event either (#477's alternative-proof
# rule would otherwise trust it via the auto-generated assignment).
printf '%s' '[[]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 2 ] || fail "an untrusted predecessor must not prove inherited ownership"
[ ! -s "$rc_log" ] || fail "an untrusted predecessor must trigger zero writes"

echo "==> inherited owners are removed before the non-owner claimant to preserve retry trust"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"},{"login":"evanharmon1"}]}'
[ "$(RC_FAIL_MATCH='--remove-assignee evanharmon1' run_release --reason r)" = 4 ] || fail "late claimant removal failure should remain retryable"
first_removed="$(grep -- '--remove-assignee' "$rc_log" | head -n 1)"
grep -q -- '--remove-assignee collaborator' <<<"$first_removed" || fail "inherited owner must be removed before claimant"

echo "==> a failed refresh publish leaves the predecessor as the recoverable current record"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1)")" "$issue_closed_full"
[ "$(run_release --reason r)" = 0 ] ||
    fail "without a published replacement, the predecessor must remain releasable"
grep -q -- '--remove-label agent:claude-code' "$rc_log" ||
    fail "a failed refresh must not lose the predecessor's label ownership"

echo "==> independently owned later markers stay protected by an unowned current chain"
body_chain_unowned="$(printf '%s' "$body_noassign" | sed 's/agent:claude-code$/no/')
- assignee owned by this claim chain: no
- assignee login owned by this claim chain: none
- agent: label owned by this claim chain: no
- agent: label displaced by this claim chain: none"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_unowned" 2)")" "$issue_closed_full"
[ "$(run_release --reason r)" = 0 ] || fail "an unowned current chain should still release its comment"
if grep -q -- '--remove-label\|--remove-assignee' "$rc_log"; then
    fail "markers no longer proven claim-owned must remain protected"
fi

echo "==> a partially written v2 ownership trio fails closed"
body_chain_partial="$(printf '%s' "$body_noassign" | sed 's/agent:claude-code$/no/')
- assignee owned by this claim chain: yes"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_chain_partial")")" "$issue_closed_full"
[ "$(run_release --reason r)" = 2 ] || fail "a partial chain-ownership record must fail closed"
[ ! -s "$rc_log" ] || fail "a partial chain-ownership record must trigger zero writes"

echo "==> a lone v2 assignee-login field fails closed"
body_chain_login_only="$(printf '%s' "$body_noassign" | sed 's/agent:claude-code$/no/')
- assignee login owned by this claim chain: collaborator"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_chain_login_only")")" "$issue_closed_full"
[ "$(run_release --reason r)" = 2 ] || fail "a lone chain-login field must fail closed"
[ ! -s "$rc_log" ] || fail "a lone chain-login field must trigger zero writes"

echo "==> 'label added: n/a' touches no label"
body_nolabel="$(printf '%s' "$body_v1" | sed 's/^- `agent:` label added by this claim: agent:claude-code/- `agent:` label added by this claim: n\/a, repo has no such label/')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_nolabel")")" "$issue_closed_full"
[ "$(run_release --reason r)" = 0 ] || fail "n/a-label release should exit 0"
if grep -q -- '--remove-label' "$rc_log"; then fail "n/a label must remove nothing"; fi

echo "==> an already-superseded claim is exit 3 with zero writes"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")" \
    "$(rc_comment evanharmon1 'Claim released — merged. (Supersedes the claim record above.)')")" \
    "$issue_closed_full"
[ "$(run_release --reason r)" = 3 ] || fail "superseded claim should exit 3"
[ ! -s "$rc_log" ] || fail "superseded claim must write nothing"

echo "==> no claim comment at all, and no live markers, is exit 3 (genuinely unclaimed)"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 'just a normal comment')")" \
    '{"state":"closed","labels":[{"name":"bug"}],"assignees":[]}'
[ "$(run_release --reason r)" = 3 ] || fail "no claim and no markers should exit 3"

echo "==> no trusted claim comment, but live claim markers survive, is exit 5 (#477 shape) not 3"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 'just a normal comment')")" "$issue_closed_full"
[ "$(run_release --reason r)" = 5 ] || fail "surviving markers with no trusted claim should exit 5, not 3"

# Challenge round 2: an assignee alone is not claim-protocol evidence —
# ordinary GitHub triage assigns issues constantly with no /claim involved.
# Without a Claiming — comment ever posted (trusted or not) and no
# claim:*/agent:* label, closing a manually assigned issue must stay the
# benign exit 3, not the #477 investigation exit.
echo "==> a manually assigned, never-claimed issue is still exit 3, not 5"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 'just a normal comment')")" \
    '{"state":"closed","labels":[{"name":"bug"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 3 ] || fail "a bare assignee with no Claiming comment must not trip exit 5"

# Review round 1: any_claiming must be scoped to the surviving assignee's OWN
# comment, not any Claiming-—-shaped comment issue-wide — otherwise an
# unrelated public commenter could forge one on someone else's ordinarily
# assigned issue and fail that issue's close.
echo "==> an unrelated commenter's forged Claiming comment does not trip exit 5 for another assignee"
rc_scenario "$(rc_page "$(rc_comment mallory 'Claiming — this is mine now (session x).')")" \
    '{"state":"closed","labels":[{"name":"bug"}],"assignees":[{"login":"evanharmon1"}]}'
# Override rc_scenario's default (every Claiming author modeled as assigned):
# mallory must be neither trusted (so the run reaches the found=false path)
# nor the source of exit-5 evidence for evanharmon1's unrelated assignment.
printf '%s' '[[]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 3 ] || fail "an unrelated forged Claiming comment must not trip exit 5 for a different assignee"
[ ! -s "$rc_log" ] || fail "exit 5 must trigger zero writes"

echo "==> claim -> release -> re-claim acts on the latest claim's record only"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")" \
    "$(rc_comment evanharmon1 'Claim released — done. (Supersedes the claim record above.)')" \
    "$(rc_comment evanharmon1 "$body_noassign")")" \
    "$issue_closed_full"
[ "$(run_release --reason r)" = 0 ] || fail "re-claimed release should exit 0"
if grep -q -- '--remove-assignee' "$rc_log"; then
    fail "the second claim's record (assignee: no) must win over the first's"
fi

echo "==> a displaced label is restored while the issue is open"
body_displaced="$(printf '%s' "$body_v1" | sed 's/^- `agent:` label displaced by this claim: none/- `agent:` label displaced by this claim: agent:codex/')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_displaced")")" \
    '{"state":"open","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason 'PR #9 closed without merging')" = 0 ] || fail "open-issue release should exit 0"
grep -q -- '--add-label agent:codex' "$rc_log" || fail "the displaced label must be restored on an open issue"

echo "==> a displaced label is NOT restored onto a closed issue"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_displaced")")" "$issue_closed_full"
[ "$(run_release --reason r)" = 0 ] || fail "closed-issue release should exit 0"
if grep -q -- '--add-label' "$rc_log"; then fail "restoring a label onto a closed issue recreates the stale state"; fi
grep -q 'skipped restoring' "$rc_body" || fail "the skip must be recorded in the release comment"

echo "==> a claim authored by neither the owner nor an assignee is ignored"
rc_scenario "$(rc_page "$(rc_comment mallory "$body_v1")")" \
    '{"state":"closed","labels":[],"assignees":[]}'
printf '%s' '[[]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 3 ] || fail "an untrusted claim should exit 3"
[ ! -s "$rc_log" ] || fail "an untrusted claim must trigger zero writes"

echo "==> a claim authored by a non-owner assignee IS trusted"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1")")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"}]}'
[ "$(run_release --reason r)" = 0 ] || fail "an assignee's claim should be honoured"
grep -q -- '--remove-assignee collaborator' "$rc_log" || fail "the claim author, not the runner, is unassigned"

echo "==> hostile record values fail closed with zero writes"
body_hostile="$(printf '%s' "$body_v1" | sed 's/^- `agent:` label added by this claim: agent:claude-code/- `agent:` label added by this claim: agent:x;rm -rf ~/')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_hostile")")" "$issue_closed_full"
[ "$(run_release --reason r)" = 2 ] || fail "an implausible label should fail closed with exit 2"
[ ! -s "$rc_log" ] || fail "a hostile record must trigger zero writes"

echo "==> a record with no parsable assignee line fails closed"
body_broken="$(printf '%s' "$body_v1" | sed 's/^- assignee added by this claim: yes/- assignee added by this claim: maybe/')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_broken")")" "$issue_closed_full"
[ "$(run_release --reason r)" = 2 ] || fail "an unreadable record should exit 2"
[ ! -s "$rc_log" ] || fail "an unreadable record must trigger zero writes"

echo "==> a claim with no record at all releases by comment only"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 'Claiming — starting work (session old).')")" "$issue_closed_full"
[ "$(run_release --reason r)" = 0 ] || fail "a recordless claim should release by comment"
[ "$(grep -c 'issue comment' "$rc_log")" = 1 ] || fail "exactly the comment should be written"
if grep -q 'issue edit' "$rc_log"; then fail "no record means no marker may be touched"; fi
grep -q 'no claim record survived' "$rc_body" || fail "the comment must say the markers were left"

echo "==> a structured refresh after a recordless predecessor starts fresh proof"
body_recordless='Claiming — starting legacy work (session old).'
body_after_recordless='Claiming — starting implementation on branch refreshed (session new).

Claim record (for `/wrap` — undo only what this claim added):
- assignee added by this claim: no
- `claim:` label added by this claim: n/a
- `claim:` label displaced by this claim: none
- assignee logins owned by this claim chain: none
- `claim:` label owned by this claim chain: n/a
- `claim:` label displaced by this claim chain: none'
recordless_refresh_comments="$(rc_page \
    "$(rc_comment evanharmon1 "$body_recordless" 1)" \
    "$(rc_comment evanharmon1 "$body_after_recordless" 2)")"
rc_scenario "$recordless_refresh_comments" \
    '{"state":"closed","labels":[],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] ||
    fail "a structured refresh after a recordless predecessor should release: $(cat "$tmp/release.err")"
if grep -q -- '--remove-assignee\|--remove-label' "$rc_log"; then
    fail "a recordless boundary must not confer cleanup ownership"
fi

echo "==> recordless prose mentioning Claim record remains an ownership boundary"
body_recordless_prose='Claiming — starting legacy work (session old).

The Claim record migration will be handled by a later refresh.'
rc_scenario "$(rc_page \
    "$(rc_comment evanharmon1 "$body_recordless_prose" 1)" \
    "$(rc_comment evanharmon1 "$body_after_recordless" 2)")" \
    '{"state":"closed","labels":[],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] ||
    fail "ordinary prose must not masquerade as the canonical record heading: $(cat "$tmp/release.err")"
if grep -q -- '--remove-assignee\|--remove-label' "$rc_log"; then
    fail "recordless prose must still reset inherited cleanup ownership"
fi

body_after_recordless_forged="$(printf '%s' "$body_after_recordless" |
    sed 's/assignee logins owned by this claim chain: none/assignee logins owned by this claim chain: mallory/')"
rc_scenario "$(rc_page \
    "$(rc_comment mallory "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_recordless" 2)" \
    "$(rc_comment evanharmon1 "$body_after_recordless_forged" 3)")" \
    '{"state":"closed","labels":[],"assignees":[{"login":"evanharmon1"},{"login":"mallory"}]}'
[ "$(run_release --reason r)" = 2 ] ||
    fail "a recordless boundary must not allow inheritance from an older structured claim"
[ ! -s "$rc_log" ] || fail "forged inheritance across a recordless boundary must write nothing"

echo "==> a structured refresh treats legacy yes as direct-only label authority"
body_after_legacy_yes="$(printf '%s' "$body_after_recordless" |
    sed 's/assignee logins owned by this claim chain: none/assignee logins owned by this claim chain: evanharmon1/')"
rc_scenario "$(rc_page \
    "$(rc_comment evanharmon1 "$body_legacy" 1)" \
    "$(rc_comment evanharmon1 "$body_after_legacy_yes" 2)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r)" = 0 ] ||
    fail "a structured refresh after legacy yes should release: $(cat "$tmp/release.err")"
grep -q -- '--remove-assignee evanharmon1' "$rc_log" ||
    fail "structured refresh must preserve exact inherited assignee authority"
if grep -q -- '--remove-label agent:claude-code' "$rc_log"; then
    fail "ambiguous legacy yes must not become inherited exact-label authority"
fi

echo "==> a failed marker write withholds the comment AND the assignee removal"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
_rc4="$(RC_FAIL_MATCH='--remove-label' run_release --reason r)"
[ "$_rc4" = 4 ] || fail "a failed label removal should exit 4 (got $_rc4)"
if grep -q -- '--remove-assignee' "$rc_log"; then
    fail "the assignee is the retry's trust anchor — it must be left when an earlier write failed"
fi
if grep -q 'issue comment' "$rc_log"; then
    fail "a partial release must NOT post the supersede comment — a re-run would read it as settled"
fi

echo "==> a failed comment post leaves removed assignees historical, not re-added"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
_rc1="$(RC_FAIL_MATCH='issue comment' run_release --reason r)"
[ "$_rc1" = 1 ] || fail "a failed supersede post should exit 1 (got $_rc1)"
if grep -q -- '--add-assignee' "$rc_log"; then
    fail "comment failure must not manufacture a new assignment interval"
fi

echo "==> a retry trusts the historical body after successful marker removals"
rc_scenario "$(rc_page \
    "$(rc_comment collaborator "$body_v1" 1 '2026-01-01T00:01:00Z' COLLABORATOR)")" \
    '{"state":"closed","labels":[],"assignees":[]}'
printf '%s' '[[{"event":"assigned","created_at":"2026-01-01T00:00:00Z","assignee":{"login":"collaborator"}},{"event":"unassigned","created_at":"2026-01-01T00:02:00Z","assignee":{"login":"collaborator"}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 0 ] ||
    fail "retry after marker removal must trust the historical claim body: $(cat "$tmp/release.err")"
[ "$(grep -c 'issue comment' "$rc_log")" = 1 ] || fail "retry must publish exactly the missing release comment"
if grep -q -- 'issue edit' "$rc_log"; then
    fail "retry after successful marker removal must not repeat destructive writes"
fi

echo "==> a claim EDITED between read and write aborts with exit 3 (same id, new updated_at)"
comments_orig="$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1)")"
printf '%s' "$(rc_page "$(rc_comment evanharmon1 "$body_noassign" 1 '2026-01-01T00:00:00Z' OWNER '2026-07-01T00:00:00Z')")" \
    >"$tmp/rc-comments-edited.json"
rc_scenario "$comments_orig" "$issue_closed_full"
_rce="$(RC_COMMENTS_FILE2="$tmp/rc-comments-edited.json" run_release --reason r)"
[ "$_rce" = 3 ] || fail "an edited claim body must not be acted on from the stale parse (got $_rce)"
[ ! -s "$rc_log" ] || fail "an edited claim must trigger zero writes"

echo "==> a claimant unassigned between read and write aborts with exit 3"
rc_scenario "$(rc_page "$(rc_comment collaborator "$body_v1" 1 '2026-01-01T00:00:00Z' COLLABORATOR)")" \
    '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"}]}'
printf '%s' '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[]}' \
    >"$tmp/rc-issue-unassigned.json"
_rcu="$(RC_ISSUE_FILE2="$tmp/rc-issue-unassigned.json" run_release --reason r)"
[ "$_rcu" = 3 ] || fail "a mid-run unassignment must drop trust before writing (got $_rcu)"
[ ! -s "$rc_log" ] || fail "a mid-run unassignment must trigger zero writes"

echo "==> an issue whose state flips between read and write aborts with exit 3"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
printf '%s' '{"state":"open","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"evanharmon1"}]}' \
    >"$tmp/rc-issue-2.json"
_rcf="$(RC_ISSUE_FILE2="$tmp/rc-issue-2.json" run_release --reason r)"
[ "$_rcf" = 3 ] || fail "a state flip between read and write should exit 3 (got $_rcf)"
[ ! -s "$rc_log" ] || fail "a state flip must trigger zero writes"

echo "==> --dry-run resolves everything and writes nothing"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
[ "$(run_release --reason r --dry-run)" = 0 ] || fail "--dry-run should exit 0"
[ ! -s "$rc_log" ] || fail "--dry-run must not write"

echo "==> a forged 'Claim released —' from an untrusted author does not suppress the release"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1)" \
    "$(rc_comment mallory 'Claim released — lol. (Supersedes the claim record above.)' 2)")" \
    "$issue_closed_full"
[ "$(run_release --reason r)" = 0 ] || fail "an untrusted release comment must be invisible"
grep -q -- '--remove-label agent:claude-code' "$rc_log" || fail "the real claim must still be released"

echo "==> a forged newer 'Claiming —' from an untrusted author does not shadow the real claim"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1)" \
    "$(rc_comment mallory 'Claiming — totally my issue now (session x).' 2)")" \
    "$issue_closed_full"
printf '%s' '[[{"event":"assigned","created_at":"2025-12-31T23:59:59Z","assignee":{"login":"evanharmon1"}}]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 0 ] || fail "an untrusted claim comment must be invisible"
grep -q -- '--remove-assignee evanharmon1' "$rc_log" || fail "the trusted claim of record must be the one released"

echo "==> a claim newer than --not-after is left alone"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1 '2026-06-01T00:00:00Z')")" \
    "$issue_closed_full"
[ "$(run_release --reason r --not-after '2026-05-01T00:00:00Z')" = 3 ] ||
    fail "a claim postdating the event should exit 3"
[ ! -s "$rc_log" ] || fail "a post-event claim must trigger zero writes"

echo "==> a claim older than --not-after is released normally"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1 '2026-04-01T00:00:00Z')")" \
    "$issue_closed_full"
[ "$(run_release --reason r --not-after '2026-05-01T00:00:00Z')" = 0 ] ||
    fail "a pre-event claim should release under --not-after"

echo "==> a claim in the SAME second as --not-after fails safe (timestamps are second-precision)"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1 '2026-05-01T00:00:00Z')")" \
    "$issue_closed_full"
[ "$(run_release --reason r --not-after '2026-05-01T00:00:00Z')" = 3 ] ||
    fail "an equal-timestamp claim could postdate the event — it must be left"

echo "==> --require-closed refuses a stale close event on a reopened issue"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" \
    '{"state":"open","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"evanharmon1"}]}'
[ "$(run_release --reason r --require-closed)" = 3 ] ||
    fail "a reopened issue means the close event is stale — exit 3"
[ ! -s "$rc_log" ] || fail "a stale close event must trigger zero writes"

# #477: author_association is computed relative to the requesting token, so
# an org member with private membership reads NONE even holding write access.
# Only a write-capable account can be made an assignee in the first place, so
# a timeline `assigned` event naming this claimant is an equally sufficient
# trust proof — an alternative to write-shaped author_association, not an
# additional requirement layered on it.
echo "==> #477: author_association NONE with a matching assigned event IS trusted (AC1)"
rc_scenario "$(rc_page "$(rc_comment outsider "$body_v1" 1 '2026-01-01T00:00:00Z' NONE)")" \
    '{"state":"closed","labels":[],"assignees":[{"login":"outsider"}]}'
# rc_scenario's default already models every Claiming author as assigned
# before their comment's version time — this is exactly that default.
[ "$(run_release --reason r)" = 0 ] || fail "an association-degraded but provably-assigned claimant must be trusted"
grep -q -- '--remove-assignee outsider' "$rc_log" || fail "the trusted-by-assignment claim must still be released"

echo "==> #477 AC1: the association-evidence log line reports the values actually seen"
rc_scenario "$(rc_page "$(rc_comment outsider "$body_v1" 1 '2026-01-01T00:00:00Z' NONE)" \
    "$(rc_comment evanharmon1 'unrelated comment' 2 '2026-01-01T00:00:01Z' OWNER)" \
    "$(rc_comment outsider 'another unrelated comment' 3 '2026-01-01T00:00:02Z' NONE)")" \
    '{"state":"closed","labels":[],"assignees":[{"login":"outsider"}]}'
run_release --reason r >/dev/null
grep -Fq 'author_association values seen: ["NONE","OWNER"]' "$tmp/release.err" ||
    fail "the AC1 diagnostic must report every distinct association seen, deduplicated: $(cat "$tmp/release.err")"

echo "==> #477: author_association NONE with NO assignment event is untrusted (AC2)"
rc_scenario "$(rc_page "$(rc_comment outsider "$body_v1" 1 '2026-01-01T00:00:00Z' NONE)")" \
    '{"state":"closed","labels":[],"assignees":[]}'
printf '%s' '[[]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 3 ] || fail "no write association and no assignment event must not be trusted"
[ ! -s "$rc_log" ] || fail "an unauthorized claim must trigger zero writes"

echo "==> #477: live markers survive an unprovable claim — exit 5, not 3 (AC3)"
rc_scenario "$(rc_page "$(rc_comment outsider "$body_v1" 1 '2026-01-01T00:00:00Z' NONE)")" \
    '{"state":"closed","labels":[],"assignees":[{"login":"outsider"}]}'
# outsider is a live assignee (a marker) but has no proof of write access —
# no writeauth, and no assigned event either — so this is the #477 shape
# distinct from a genuinely unclaimed issue.
printf '%s' '[[]]' >"$rc_timeline"
[ "$(run_release --reason r)" = 5 ] || fail "surviving markers with an unprovable claim should exit 5"
[ ! -s "$rc_log" ] || fail "exit 5 must trigger zero writes"

echo "==> --branch releases only the claim the closing PR owns"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
[ "$(run_release --reason r --branch other-branch)" = 3 ] ||
    fail "a claim for a different branch is not this PR's to release"
[ ! -s "$rc_log" ] || fail "a branch mismatch must trigger zero writes"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1")")" "$issue_closed_full"
[ "$(run_release --reason r --branch b)" = 0 ] ||
    fail "the matching branch's claim should release"

echo "==> a record missing a field line fails closed"
body_truncated="$(printf '%s' "$body_v1" | grep -v 'label added by this claim')"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_truncated")")" "$issue_closed_full"
[ "$(run_release --reason r)" = 2 ] || fail "an incomplete record is unreadable provenance — exit 2"
[ ! -s "$rc_log" ] || fail "an incomplete record must trigger zero writes"

echo "==> the workflow's own bot-authored release comment supersedes on re-run"
rc_scenario "$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1)" \
    "$(rc_comment 'github-actions[bot]' 'Claim released — issue closed (completed). (Supersedes the claim record above.)' 2)")" \
    "$issue_closed_full"
_rcb="$(run_release --reason r)"
[ "$_rcb" = 3 ] || fail "a bot-authored release must be seen by the re-run (got $_rcb)"
[ ! -s "$rc_log" ] || fail "an already-released claim must trigger zero writes on re-run"

echo "==> a bot-authored 'Claiming —' comment is still not a trusted claim"
rc_scenario "$(rc_page "$(rc_comment 'github-actions[bot]' "$body_v1" 1)")" \
    '{"state":"closed","labels":[],"assignees":[]}'
[ "$(run_release --reason r)" = 3 ] || fail "bot trust is scoped to release comments only"
[ ! -s "$rc_log" ] || fail "a bot claim must trigger zero writes"

echo "==> a claim that changes between read and write aborts with exit 3"
comments_before="$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1)")"
comments_after="$(rc_page "$(rc_comment evanharmon1 "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_v1" 9 '2026-07-01T00:00:00Z')")"
printf '%s' "$comments_after" >"$tmp/rc-comments-2.json"
rc_scenario "$comments_before" "$issue_closed_full"
_rcs="$(RC_COMMENTS_FILE2="$tmp/rc-comments-2.json" run_release --reason r)"
[ "$_rcs" = 3 ] || fail "a shifted claim of record should exit 3 (got $_rcs)"
[ ! -s "$rc_log" ] || fail "a shifted claim must trigger zero writes"

echo "==> an edited predecessor cannot supply stale release provenance"
comments_before="$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)")"
comments_after="$(rc_page "$(rc_comment collaborator "$body_noassign" 1 '2026-01-01T00:00:00Z' OWNER '2026-07-01T00:00:00Z')" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)")"
printf '%s' "$comments_after" >"$tmp/rc-comments-2.json"
rc_scenario "$comments_before" '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"},{"login":"evanharmon1"}]}'
_rcs="$(RC_COMMENTS_FILE2="$tmp/rc-comments-2.json" run_release --reason r)"
[ "$_rcs" = 3 ] || fail "an edited predecessor must abort before writes (got $_rcs)"
[ ! -s "$rc_log" ] || fail "an edited predecessor must trigger zero writes"

echo "==> an omitted predecessor owner reassigned before write aborts"
comments_before="$(rc_page "$(rc_comment collaborator "$body_v1" 1)" \
    "$(rc_comment evanharmon1 "$body_chain_plural_second" 2)" \
    "$(rc_comment third-owner "$body_chain_plural_transfer" 3)")"
rc_scenario "$comments_before" '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"evanharmon1"},{"login":"third-owner"}]}'
printf '%s' '{"state":"closed","labels":[{"name":"agent:claude-code"}],"assignees":[{"login":"collaborator"},{"login":"evanharmon1"},{"login":"third-owner"}]}' >"$tmp/rc-issue-2.json"
_rcs="$(RC_ISSUE_FILE2="$tmp/rc-issue-2.json" run_release --reason r)"
[ "$_rcs" = 3 ] || fail "a reassigned omitted owner must abort before writes (got $_rcs)"
[ ! -s "$rc_log" ] || fail "a reassigned omitted owner must trigger zero writes"

echo "==> track-work: lifecycle-labels.sh transitions issue and delivery PRs together"
bash ./ai/skills/universal/track-work/assets/test-lifecycle-labels.sh ||
    fail "lifecycle-labels.sh behavior regressed"

echo "==> track-work: label-lifecycle-audit.mjs audits lifecycle labels read-only"
bash ./ai/skills/universal/track-work/assets/test-label-lifecycle-audit.sh ||
    fail "label-lifecycle-audit.mjs behavior regressed"

echo "==> implement: record-implementer.sh writes and checks the implementer record"
bash ./ai/skills/universal/implement/assets/test-record-implementer.sh ||
    fail "record-implementer.sh behavior regressed"

echo "✓ track-work checks behave"
