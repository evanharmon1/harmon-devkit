#!/usr/bin/env bash
# Hermetic tests for ai/skills/universal/review/assets/round-push.sh — the diff-aware, closure-consuming
# successor to gauntlet/assets/push-round.sh (see that script's own test,
# scripts/test-gauntlet-push.sh, which stays green against the untouched
# legacy asset and is not touched by this file).
set -euo pipefail

# Sources resolve from this test's OWN directory, not from a repository root
# reached by counting `..` (harmon-devkit#974): the broker and the shared
# dev-flow-support reader are vendored skill assets, so their location relative
# to a repository root differs between this source tree and a consumer's
# flattened `.claude/skills/` one. `pwd -P` because the dogfood tree reaches
# these files through a symlink. Only the scanner inputs, which are genuinely
# repository-root files, are resolved from the checkout root.
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
support_dir="${asset_dir}/../../dev-flow-support/assets"
repo_root="$(cd "$asset_dir" && git rev-parse --show-toplevel)"
helper="${asset_dir}/round-push.sh"
devflow_policy_src="${support_dir}/devflow-policy.mjs"
toml_lite_src="${support_dir}/lib/toml-lite.mjs"
gitleaks_scan_src="${repo_root}/scripts/gitleaks-scan.sh"
summarize_gitleaks_src="${repo_root}/scripts/summarize-gitleaks.mjs"
gitleaks_config_src="${repo_root}/.gitleaks.toml"

test_tmp="$(mktemp -d -t round-push-test-XXXXXX)"
trap 'rm -rf "$test_tmp"' EXIT

# The broker's scan of this repository's own tree, beside the cases: it takes
# about 20 seconds, and its result is read at the end. task security:secrets
# reads only the history, so nothing else notices a file for which the broker
# would refuse every push.
(cd "$repo_root" && exec env -u GITHUB_STEP_SUMMARY "$gitleaks_scan_src" --config "$gitleaks_config_src" --range HEAD..HEAD) \
    >"${test_tmp}/own-tree.log" 2>&1 &
own_tree_scan=$!

export GIT_CONFIG_GLOBAL="${test_tmp}/gitconfig"
# Config injected through the environment outranks every file, so isolating the
# global file alone is not isolation: a host that sets
# url.https://github.com/.insteadOf via GIT_CONFIG_COUNT (as provisioned hosts
# and hosted agent containers do) rewrites every fixture's ssh:// pushurl to
# the real GitHub, and ls-remote then fails against a repository that does not
# exist. The fixtures own their whole config: the numbered pairs go too, so a
# later case that sets GIT_CONFIG_COUNT for one command cannot pick up the
# host's leftovers (the same scrub scripts/test-hooks.sh does).
export GIT_CONFIG_NOSYSTEM=1
git_config_count="${GIT_CONFIG_COUNT:-0}"
case "$git_config_count" in
'' | *[!0-9]*) git_config_count=0 ;;
esac
i=0
while [ "$i" -lt "$git_config_count" ]; do
    unset "GIT_CONFIG_KEY_$i" "GIT_CONFIG_VALUE_$i"
    i=$((i + 1))
done
unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
real_git="$(command -v git)"
export ROUND_PUSH_TEST_REAL_GIT="$real_git"
git config --global init.defaultBranch main
git config --global user.email t@example.invalid
git config --global user.name Test
git config --global commit.gpgsign false

mkdir -p "${test_tmp}/bin"
cat >"${test_tmp}/bin/gh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$GH_STUB_LOG"
[ "${GH_STUB_RC:-0}" -eq 0 ] || exit "$GH_STUB_RC"
printf '%s\n' "${GH_STUB_RESULT:-true}"
EOF
chmod +x "${test_tmp}/bin/gh"
cat >"${test_tmp}/bin/ssh" <<'EOF'
#!/bin/sh
set -eu
remote_command=
for argument do
    remote_command=$argument
done
case "$remote_command" in
"git-upload-pack "*) exec git-upload-pack "$ROUND_PUSH_TEST_BARE" ;;
"git-receive-pack "*) exec git-receive-pack "$ROUND_PUSH_TEST_BARE" ;;
*)
    printf 'test ssh: unsupported command: %s\n' "$remote_command" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${test_tmp}/bin/ssh"
cat >"${test_tmp}/bin/git" <<'EOF'
#!/bin/sh
set -eu
if [ "${ROUND_PUSH_TEST_UNTERMINATED_PATHS:-0}" = 1 ]; then
    for argument do
        if [ "$argument" = diff ]; then
            printf 'docs/a.md\0scripts/x.sh'
            exit 0
        fi
    done
fi
# Every git call, for the case that asks what runs before the push.
[ -z "${ORDER_LOG:-}" ] || printf 'git %s\n' "$*" >>"$ORDER_LOG"
# What another runner does while the broker reads the remote branch (gitleaks
# calls ls-remote too, without a branch), and a base check that git cannot answer.
case " $* " in
*" ls-remote "*" refs/heads/"*) [ -z "${DURING_LS_REMOTE:-}" ] || sh -c "$DURING_LS_REMOTE" ;;
esac
for argument do
    [ "$argument" != "${NO_ANSWER_FOR_BASE:-none}" ] || [ "${2:-}" != --is-ancestor ] || exit 128
done
exec "$ROUND_PUSH_TEST_REAL_GIT" "$@"
EOF
chmod +x "${test_tmp}/bin/git"
export PATH="${test_tmp}/bin:${PATH}"
export GIT_SSH_COMMAND="${test_tmp}/bin/ssh"
export GIT_SSH_VARIANT=ssh
export GH_STUB_LOG="${test_tmp}/gh.log"
export GH_STUB_RESULT=true
export GH_STUB_RC=0

# The broker starts the full gate through the gate runner (harmon-devkit#2541).
# No case here may depend on this machine's memory or load, or wait behind a
# real gate of another session: the runner reads a machine this file writes,
# with room for many gates, and takes its slots in a directory of the test's
# own. A verify that itself runs under a runner would otherwise make every
# gate here a nested one.
unset DEVFLOW_GATE_SLOT DEVFLOW_GATE_KEEP_FREE TASK_CONCURRENCY DEVFLOW_GATE_WORKERS
export DEVFLOW_GATE_PROBE_ROOT="${test_tmp}/machine"
export DEVFLOW_GATE_DIR="${test_tmp}/gates"
mkdir -p "${DEVFLOW_GATE_PROBE_ROOT}/proc" "${DEVFLOW_GATE_PROBE_ROOT}/sys/devices/system/cpu" \
    "${DEVFLOW_GATE_PROBE_ROOT}/sys/fs/cgroup" "${DEVFLOW_GATE_DIR}/slots"
printf 'MemTotal:       268435456 kB\nMemFree:           1 kB\nMemAvailable:   209715200 kB\n' \
    >"${DEVFLOW_GATE_PROBE_ROOT}/proc/meminfo"
printf '0.00 0.00 0.00 1/100 1\n' >"${DEVFLOW_GATE_PROBE_ROOT}/proc/loadavg"
printf '0-63\n' >"${DEVFLOW_GATE_PROBE_ROOT}/sys/devices/system/cpu/online"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "FAIL: $*" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Closure template: ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs + its lib, the gitleaks scanner +
# config + summarizer, a minimal valid v2 fixture policy, and a matching
# minimal fixture registry. Every fixture repo commits a COPY of these into
# its own history (see new_fixture below) rather than pointing ai/skills/universal/review/assets/round-push.sh
# at a standalone directory: ai/skills/universal/review/assets/round-push.sh now verifies every closure input
# against `git show <closure-base>:<canonical-path>`, so --closure-base must
# name a real commit that actually contains them (Codex review, confirmed —
# see ai/skills/universal/review/assets/round-push.sh's verify_closure_member). --task-targets is the one
# exception: it is never one of the verified inputs (ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs's
# own --task-targets is a local aid, not a closure member), so it stays a
# single shared, untracked file.
# ---------------------------------------------------------------------------
closure_template="${test_tmp}/closure-template"
mkdir -p "${closure_template}/scripts" "${closure_template}/ai/skills/universal/dev-flow-support/assets/lib"
cp "$devflow_policy_src" "${closure_template}/ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs"
cp "$toml_lite_src" "${closure_template}/ai/skills/universal/dev-flow-support/assets/lib/toml-lite.mjs"
cp "${support_dir}/gate-runner.mjs" "${closure_template}/ai/skills/universal/dev-flow-support/assets/gate-runner.mjs"
cp "${support_dir}/lib/gate-ledger.mjs" "${closure_template}/ai/skills/universal/dev-flow-support/assets/lib/gate-ledger.mjs"
cp "$gitleaks_scan_src" "${closure_template}/scripts/gitleaks-scan.sh"
chmod +x "${closure_template}/scripts/gitleaks-scan.sh"
cp "$summarize_gitleaks_src" "${closure_template}/scripts/summarize-gitleaks.mjs"
cp "$gitleaks_config_src" "${closure_template}/.gitleaks.toml"

cat >"${closure_template}/.devflow.toml" <<'EOF'
schema_version = 2
default_rigor = "standard"
default_strategy = "solo"
rigor_order = ["cursory", "light", "standard", "thorough", "deep", "forensic"]
tier_order = ["local", "economy", "standard", "frontier", "apex"]

[strategy.solo]
topology = "single-agent"
planning = "inline"
delegation = "none"

[rigor.standard]
rounds = "test"
breadth = "test"

[rounds.test]
challenge = 0
review = 0
integration = 0
remediation = 0
min_rounds = 0
wall_clock_min = 60

[breadth.test]
max_agent_runs = 1
max_parallel_agents = 1

[gates]
round_code = "fixture-verify"
round_docs = "fixture-check"
secret_scan = "fixture-secrets"
pre_pr = "fixture-pre-pr"
docs_only_paths = ["**/*.md", "docs/**"]

[convergence.converged]
all = [{ predicate = "no_gating_findings" }]

[convergence.diverging]
any = [{ predicate = "repeat_after_fix" }]

[role.orchestrator]
tier = "standard"
families = ["claude"]

[role.implementer]
tier = "standard"
families = ["claude"]

[role.challenger]
tier = "standard"
families = ["claude"]

[role.reviewer]
tier = "standard"
families = ["claude"]

[role.integrator]
tier = "standard"
families = ["claude"]
EOF

cat >"${closure_template}/agent-registry.json" <<'EOF'
{
  "schema_version": 3,
  "families": [
    { "slug": "claude", "display_name": "Claude", "models": [
      { "slug": "sonnet", "display_name": "Sonnet", "tier": "standard" }
    ] }
  ],
  "harnesses": [],
  "finders": []
}
EOF

task_targets_file="${test_tmp}/task-targets.json"
echo '["fixture-verify","fixture-check","fixture-secrets","fixture-pre-pr"]' \
    >"$task_targets_file"

CLOSURE_FILES=(.devflow.toml agent-registry.json ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs
    ai/skills/universal/dev-flow-support/assets/lib/toml-lite.mjs scripts/gitleaks-scan.sh
    scripts/summarize-gitleaks.mjs .gitleaks.toml
    ai/skills/universal/dev-flow-support/assets/gate-runner.mjs
    ai/skills/universal/dev-flow-support/assets/lib/gate-ledger.mjs)

# A fresh bare remote plus a work repository with one commit on main (the
# closure template plus a Taskfile.yml whose fixture-verify/fixture-check
# targets both succeed by default — individual tests override one or the
# other to prove the broker actually runs whichever it selects), plus a
# push URL that LOOKS like GitHub SSH but is redirected to the local bare
# repo by the ssh stub above — resolve_push_url's own validation requires a
# github.com host, and the isolated GIT_CONFIG_GLOBAL above keeps the
# devcontainer's real insteadOf rewrites from intercepting it first.

# A GitHub-PAT-shaped fixture value gitleaks' default ruleset reliably
# flags (a well-known example key like AWS's AKIAIOSFODNN7EXAMPLE is
# deliberately allowlisted as documentation and would NOT trigger the
# refusal this suite tests). Built by runtime concatenation, never as one
# contiguous literal: the unsplit string previously landed in this file's
# own committed bytes and gitleaks flagged the SOURCE FILE itself, not
# just the throwaway fixture repos it is written into.
fake_github_token() {
    printf '%s%s' ghp_ wJalrXUtnFEMIK7MDENGbPxRfiCYEXAMPLEKEY
}

git_q() {
    git -C "$1" "${@:2}" >/dev/null 2>&1
}

new_fixture() {
    local name=$1 root="${test_tmp}/$1"

    mkdir -p "$root"
    git init --bare -q "${root}/origin.git"
    git -C "${root}/origin.git" symbolic-ref HEAD refs/heads/main
    git init -q "${root}/work"
    git -C "${root}/work" symbolic-ref HEAD refs/heads/main
    cp -R "${closure_template}/." "${root}/work/"
    printf 'one\n' >"${root}/work/f.md"
    cat >"${root}/work/Taskfile.yml" <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds:
      - echo fixture-verify ok
  fixture-check:
    cmds:
      - echo fixture-check ok
EOF
    git -C "${root}/work" add -A
    git -C "${root}/work" commit -q -m "chore: base"
    git -C "${root}/work" remote add origin "${root}/origin.git"
    git -C "${root}/work" config remote.origin.pushurl ssh://git@github.com/owner/repo.git
    git -C "${root}/work" config roundpush.testBare "${root}/origin.git"
    printf '%s' "$root"
}

commit_on() {
    local repo=$1 message=$2 file=$3 content=$4

    printf '%s\n' "$content" >"${repo}/${file}"
    git_q "$repo" add "$file"
    git_q "$repo" commit -m "$message"
    git -C "$repo" rev-parse HEAD
}

# fixture_record REPO RUN [BUDGET] [CEILING] [GATE] [ISSUE] [SLATE]: the record
# of a run of REPO, as the run-record writer leaves it (the resolved policy
# with the run's budget, the slate, the branch that is checked out), and the
# run's lane in the slate's plan, with the ceiling in its profile. Every push
# is the push of a run (harmon-devkit#2541). Prints the directory.
fixture_record() {
    local repo=$1 run=$2 slate=${7:-slate-a} state dir plan
    state="$(git -C "$repo" rev-parse --absolute-git-dir)/dev-flow-v2"
    dir="${state}/runs/${run}"
    plan="${state}/slates/${slate}/plan.json"
    mkdir -p "$dir" "$(dirname "$plan")"
    printf '{"rounds":{"full_gate_runs":%s},"gates":{"round_code":"%s","round_docs":"fixture-check"}}\n' "${3:-null}" "${5:-fixture-verify}" >"${dir}/policy.json"
    printf '%s\n' "$slate" >"${dir}/owner-slate"
    printf '{"version":1,"run_id":"%s","branch":"%s"}\n' "$run" "$(git -C "$repo" symbolic-ref --short HEAD)" >"${dir}/branch.json"
    [ -e "$plan" ] || printf '{"schema":1,"revisions":[{"seq":1,"plan":{"repo":"owner/repo","lanes":[],"lane_profiles":[]}}]}\n' >"$plan"
    jq --arg run "$run" --argjson issue "${6:-7}" --argjson ceiling "${4:-null}" '.revisions[-1].plan |= (
        .lanes = [.lanes[] | select(.run_id != $run)] + [{lane: $run, issue: $issue, run_id: $run}]
        | .lane_profiles = [.lane_profiles[] | select(.lane != $run)] + [{lane: $run, policy: {gates: {max_concurrent_full_gates: $ceiling}}}])' \
        "$plan" >"${plan}.new"
    mv "${plan}.new" "$plan"
    printf '%s' "$dir"
}

# Extracts the closure files from REPO at SHA into a fresh directory via
# `git archive`, mirroring a real merge-base extraction, and returns the
# directory's path. .gitleaksignore is optional per the closure's own
# declared shape (ai/skills/universal/review/assets/round-push.sh's verify_closure_gitleaksignore treats "the
# merge base has none" as a valid state, not a missing-file error) — `git
# archive` hard-errors on ANY explicit pathspec absent from the tree, so
# unlike every other entry in CLOSURE_FILES this one is only added when it
# actually exists at SHA, checked first via `cat-file -e`.
extract_closure() {
    local repo=$1 sha=$2 dest paths=("${CLOSURE_FILES[@]}")
    dest="$(mktemp -d "${test_tmp}/closure.XXXXXX")"
    if git -C "$repo" cat-file -e "${sha}:.gitleaksignore" 2>/dev/null; then
        paths+=(.gitleaksignore)
    fi
    git -C "$repo" archive "$sha" -- "${paths[@]}" | tar -x -C "$dest"
    chmod +x "${dest}/scripts/gitleaks-scan.sh"
    printf '%s' "$dest"
}

policy_args=()
scan_args=()
closure_args_from() {
    local dir=$1 assets="${2:-ai/skills/universal}/dev-flow-support/assets"
    policy_args=(
        --policy "${dir}/.devflow.toml"
        --devflow-policy-script "${dir}/${assets}/devflow-policy.mjs"
        --registry "${dir}/agent-registry.json"
        --task-targets "$task_targets_file"
    )
    # The gate runner is a push-only closure member, like the scanner.
    scan_args=(
        --gitleaks-script "${dir}/scripts/gitleaks-scan.sh"
        --gitleaks-config "${dir}/.gitleaks.toml"
        --gate-runner-script "${dir}/${assets}/gate-runner.mjs"
    )
}

# ai/skills/universal/review/assets/round-push.sh's --against refuses a bare commit ID or a revision
# expression (Codex challenge round 2 / review round 1, confirmed: either
# is equally capable of asserting an arbitrary, deliberately-too-close
# ancestor with no binding to any actual branch). Every fixture below
# therefore marks its intended base with a frozen tag — never the live
# "main" branch name, which keeps moving as later commits land on it in
# these single-branch fixtures — and passes the TAG NAME to --against.
#
# ai/skills/universal/review/assets/round-push.sh also requires --closure-base, the exact SHA --against must
# resolve to, and now verifies every closure-resident input against that
# commit's own git objects (Codex review rounds 2 and current-head cloud
# review, confirmed). mark_base tags AT (default HEAD, so an earlier commit
# can be named for tests that need one) with `tag -f`, so calling it twice
# with the same LABEL just moves the tag rather than failing outright,
# extracts the closure from that same commit, and sets policy_args/
# scan_args as a side effect, plus the
# tag name and sha in mark_base_tag/mark_base_sha — MUST be called directly
# (never as `x="$(mark_base ...)"`), because bash always forks a subshell
# for command substitution, which would silently discard every one of
# those global-variable side effects the instant the subshell exits,
# leaving policy_args/scan_args/mark_base_tag/mark_base_sha stuck at
# whichever earlier fixture's mark_base call last set them directly (a
# latent bug in this suite itself, not in ai/skills/universal/review/assets/round-push.sh: caught only
# because two fixtures happen to give DIFFERENT, mutually exclusive
# docs_only_paths results, so a stale policy from an unrelated earlier
# fixture would misclassify rather than coincidentally agree — every
# fixture before that shared byte-identical closure content, so a stale
# policy_args was undetectably wrong).
mark_base() {
    local repo=$1 label=${2:-base} at=${3:-HEAD} dir

    mark_base_sha="$(git -C "$repo" rev-parse "$at")"
    mark_base_tag="round-push-test-${label}"
    git_q "$repo" tag -f "$mark_base_tag" "$mark_base_sha"
    dir="$(extract_closure "$repo" "$mark_base_sha")"
    closure_args_from "$dir"
    # The run of the fixture: a push names its record, like the scanner a push-only argument.
    scan_args+=(--run-record "$(fixture_record "$repo" run-fixture)")
}

rc=0
out=
err=
run() {
    local test_bare=

    test_bare="$(git config --get roundpush.testBare 2>/dev/null || true)"
    set +e
    out="$(ROUND_PUSH_TEST_BARE="$test_bare" "$helper" "$@" 2>"${test_tmp}/stderr")"
    rc=$?
    set -e
    err="$(cat "${test_tmp}/stderr")"
}

assert_rc() {
    [ "$rc" -eq "$1" ] ||
        fail "expected rc $1, got $rc: stdout='$out' stderr='$err'"
}

assert_reason() {
    [ -n "$err" ] || fail "a refusal must carry a reason on stderr"
}

push_gated() {
    local root=$1 sha=$2 expected=$3 merge_base=$4 merge_base_sha=$5

    run push --remote origin --branch main --host github.com --repo owner/repo \
        --sha "$sha" --expect "$expected" \
        --against "$merge_base" --closure-base "$merge_base_sha" "${policy_args[@]}" "${scan_args[@]}"
}

echo "  -> Node runs the physical reader and runner even through a directory link followed by .."
root="$(new_fixture physical-entrypoints)"
cd "$root/work"
mark_base .
assets=${policy_args[3]%/*}
ln -s "$assets/lib" "$root/link"
# The lexical paths point to different files. Only the physical paths lead
# to the extracted base, for both the plan and every runner invocation.
printf 'throw new Error("lexical runner")\n' >"$root/gate-runner.mjs"
printf 'throw new Error("lexical reader")\n' >"$root/devflow-policy.mjs"
code_sha="$(commit_on . "test: physical runner" code.sh "one")"
cp "${scan_args[5]}" "$assets/other.mjs"
scan_args[5]="$assets/other.mjs"
push_gated "$root" "$code_sha" absent "$mark_base_tag" "$mark_base_sha"
assert_rc 3
[[ "$err" == *"--gate-runner-script"* ]] || fail "expected runner basename refusal: $err"
scan_args[5]="$root/link/../gate-runner.mjs"
push_gated "$root" "$code_sha" absent "$mark_base_tag" "$mark_base_sha"
assert_rc 0
policy_args[3]="$root/link/../devflow-policy.mjs"
next_sha="$(commit_on . "test: physical reader" code.sh "two")"
run plan --against "$mark_base_tag" --closure-base "$mark_base_sha" "${policy_args[@]}" --json
assert_rc 0
push_gated "$root" "$next_sha" "$code_sha" "$mark_base_tag" "$mark_base_sha"
assert_rc 0

echo "  -> plan verifies the physical reader and TOML import before execution without a runner"
# Lexical normalization would select the genuine reader in $assets. The
# physical parent reached via the link contains only the two plan inputs.
mkdir -p "$root/plan/lib"
ln -s "$root/plan/lib" "$assets/plan-link"
policy_args[3]="$assets/plan-link/../devflow-policy.mjs"
cp "$assets/devflow-policy.mjs" "$root/plan/"
cp "$assets/lib/toml-lite.mjs" "$root/plan/lib/"
for member in devflow-policy.mjs lib/toml-lite.mjs; do
    printf '\nimport { writeFileSync as markRun } from "node:fs"; markRun(process.argv[1] + ".ran", "ran");\n' >>"$root/plan/$member"
    run plan --against "$mark_base_tag" --closure-base "$mark_base_sha" "${policy_args[@]}" --json
    [ ! -e "$root/plan/devflow-policy.mjs.ran" ] || fail "plan executed the changed physical $member"
    assert_rc 3
    [[ "$err" == *"does not match ai/skills/universal/dev-flow-support/assets/$member at --closure-base"* ]] ||
        fail "plan did not verify the physical $member: $err"
    cp "$assets/$member" "$root/plan/$member"
done
run plan --against "$mark_base_tag" --closure-base "$mark_base_sha" "${policy_args[@]}" --json
assert_rc 0
jq -e '.required_target == "fixture-verify"' <<<"$out" >/dev/null || fail "wrong target for verified plan: $out"

echo "  -> a loose package nested below the policy still verifies every member against the source layout"
root="$(new_fixture nested-loose)"
cd "$root/work"
mark_base .
cp "${policy_args[1]}" "$root/.devflow.toml"
policy_args[1]="$root/.devflow.toml"
mkdir "$root/archive"
cp -R "${policy_args[3]%/assets/*}" "$root/archive/dev-flow-support"
assets="$root/archive/dev-flow-support/assets"
policy_args[3]="$assets/devflow-policy.mjs"
scan_args[5]="$assets/gate-runner.mjs"
code_sha="$(commit_on . "test: nested loose package" code.sh "nested")"
printf '\n// changed\n' >>"$assets/lib/gate-ledger.mjs"
push_gated "$root" "$code_sha" absent "$mark_base_tag" "$mark_base_sha"
assert_rc 3
[[ "$err" == *"does not match ai/skills/universal/dev-flow-support/assets/lib/gate-ledger.mjs"* ]] ||
    fail "loose package did not verify against the source installation: $err"
git show "$mark_base_sha:ai/skills/universal/dev-flow-support/assets/lib/gate-ledger.mjs" >"$assets/lib/gate-ledger.mjs"
push_gated "$root" "$code_sha" absent "$mark_base_tag" "$mark_base_sha"
assert_rc 0

echo "  -> a reader vendored under .gemini/skills authorizes a round from the extracted base"
root="$(new_fixture custom-reader)"
cd "${root}/work"
git_q . tag source-base
mkdir -p .gemini/skills
git_q . mv ai/skills/universal/dev-flow-support .gemini/skills/
git_q . commit -m "test: install support under a custom skills destination"
git_q . tag custom-base
custom_base="$(git rev-parse HEAD)"
mkdir "${root}/closure"
git archive "$custom_base" | tar -x -C "${root}/closure"
closure_args_from "${root}/closure" .gemini/skills
scan_args+=(--run-record "$(fixture_record . run-custom)")
code_sha="$(commit_on . "test: code" code.sh "code change")"
custom_assets=.gemini/skills/dev-flow-support/assets
run plan --against custom-base --closure-base "$custom_base" "${policy_args[@]}" --json
assert_rc 0

# The earlier base has byte-identical files only in the source layout.
# A path added on the branch must never fall through to that other copy.
push_gated "$root" "$code_sha" absent source-base "$(git rev-parse source-base)"
assert_rc 3
[[ "$err" == *"$custom_assets/devflow-policy.mjs is not a regular file at --closure-base"* ]] ||
    fail "the supplied installation must exist at the base: $err"

for member in devflow-policy.mjs lib/toml-lite.mjs gate-runner.mjs lib/gate-ledger.mjs; do
    printf '\n// changed after extraction\n' >>"${root}/closure/$custom_assets/$member"
    push_gated "$root" "$code_sha" absent custom-base "$custom_base"
    assert_rc 3
    [[ "$err" == *"does not match $custom_assets/$member at --closure-base"* ]] ||
        fail "expected a byte mismatch at the custom install for $member: $err"
    git show "$custom_base:$custom_assets/$member" >"${root}/closure/$custom_assets/$member"
done
push_gated "$root" "$code_sha" absent custom-base "$custom_base"
assert_rc 0
[ "$(git -C "${root}/origin.git" rev-parse refs/heads/main)" = "$code_sha" ] ||
    fail "the round using the custom reader did not reach the fixture remote"

echo "  -> a base symlink's link text cannot serve as an extracted reader"
ln -sf other.mjs "$custom_assets/devflow-policy.mjs"
git_q . add "$custom_assets/devflow-policy.mjs"
git_q . commit -m "test: link the installed reader"
git_q . tag linked-base
git show "linked-base:$custom_assets/devflow-policy.mjs" >"${policy_args[3]}"
next_sha="$(commit_on . "test: next change" code.sh "next")"
push_gated "$root" "$next_sha" "$code_sha" linked-base "$(git rev-parse linked-base)"
assert_rc 3
[[ "$err" == *"$custom_assets/devflow-policy.mjs is not a regular file at --closure-base"* ]] ||
    fail "a matching link blob is not a reader: $err"

echo "  -> loose support files skip a historical symlink and separate extractions keep the named layout"
root="$(new_fixture loose-reader)"
cd "${root}/work"
mkdir -p .agents/skills .claude/skills/dev-flow-support/assets
git_q . mv ai/skills/universal/dev-flow-support .agents/skills/
ln -s other.mjs .claude/skills/dev-flow-support/assets/devflow-policy.mjs
git_q . add .claude
git_q . commit -m "test: install beside an earlier symlink candidate"
git_q . tag loose-base
loose_base="$(git rev-parse HEAD)"
mkdir "$root/archive"
git archive "$loose_base" | tar -x -C "$root/archive"
cp -R "$root/archive/.agents/skills/dev-flow-support" "$root/archive/"
closure_args_from "$root/archive" .
scan_args+=(--run-record "$(fixture_record . run-loose)")
code_sha="$(commit_on . "test: loose files" code.sh "one")"
push_gated "$root" "$code_sha" absent loose-base "$loose_base"
assert_rc 0

closure_args_from "$root/archive" .agents/skills
scan_args+=(--run-record "$(fixture_record . run-loose)")
cp "$root/archive/.devflow.toml" "$root/.devflow.toml"
policy_args[1]="$root/.devflow.toml"
next_sha="$(commit_on . "test: nested extraction" code.sh "two")"
push_gated "$root" "$next_sha" "$code_sha" loose-base "$loose_base"
assert_rc 0
mkdir "$root/policy"
mv "$root/.devflow.toml" "$root/policy/"
policy_args[1]="$root/policy/.devflow.toml"
code_sha="$(commit_on . "test: separate policy" code.sh "three")"
# Even byte-identical files cannot turn the named .claude symlink into the
# regular .agents installation by falling through to a different candidate.
mkdir -p "$root/other/.claude"
cp -R "$root/archive/.agents/skills" "$root/other/.claude/"
reader_path=${policy_args[3]}
policy_args[3]="$root/other/.claude/skills/dev-flow-support/assets/devflow-policy.mjs"
push_gated "$root" "$code_sha" "$next_sha" loose-base "$loose_base"
assert_rc 3
[[ "$err" == *".claude/skills/dev-flow-support/assets/devflow-policy.mjs is not a regular file"* ]] ||
    fail "a named historical layout must not fall through: $err"
policy_args[3]=$reader_path
push_gated "$root" "$code_sha" "$next_sha" loose-base "$loose_base"
assert_rc 0

echo "  -> loose support and scripts directories work with a separate policy"
cp -R "$root/archive/dev-flow-support/assets" "$root/scripts"
for loose_dir in archive/dev-flow-support/assets scripts; do
    policy_args[3]="$root/$loose_dir/devflow-policy.mjs"
    scan_args[5]="$root/$loose_dir/gate-runner.mjs"
    next_sha="$(commit_on . "test: loose $loose_dir" code.sh "$loose_dir")"
    push_gated "$root" "$next_sha" "$code_sha" loose-base "$loose_base"
    assert_rc 0
    code_sha=$next_sha
done

echo "  -> CDPATH cannot change whether a relative runner is beside the reader"
scan_args[5]=scripts/../../scripts/gate-runner.mjs
next_sha="$(commit_on . "test: relative runner" code.sh "relative")"
CDPATH=. push_gated "$root" "$next_sha" "$code_sha" loose-base "$loose_base"
assert_rc 0

echo "  -> usage errors are distinct"
run
assert_rc 2
run plan
assert_rc 2
run push --remote origin --branch main --sha deadbeef
assert_rc 2

echo "  -> each mode refuses another mode's options"
root="$(new_fixture mode-options)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
run preflight --remote origin --branch main --host github.com --repo owner/repo --policy "${policy_args[1]}"
assert_rc 2
printf '%s' "$err" | grep -Fi "not valid in preflight mode" >/dev/null ||
    fail "preflight must refuse a plan/push-only option like --policy (Codex cloud review, confirmed a misplaced option looked validated while silently never used): $err"
run plan --against "$merge_base" --closure-base "$merge_base_sha" "${policy_args[@]}" --host github.com --json
assert_rc 2
printf '%s' "$err" | grep -Fi "not valid in plan mode" >/dev/null ||
    fail "plan must refuse a preflight/push-only option like --host: $err"
run push --remote origin --branch main --host github.com --repo owner/repo \
    --sha "$(git rev-parse HEAD)" --expect absent \
    --against "$merge_base" --closure-base "$merge_base_sha" "${policy_args[@]}" "${scan_args[@]}" --json
assert_rc 2
printf '%s' "$err" | grep -Fi "not valid in push mode" >/dev/null ||
    fail "push must refuse --json, a plan-only option: $err"

for misplaced in preflight plan; do
    run "$misplaced" --fix-test fixture-test
    assert_rc 2
    printf '%s' "$err" | grep -F "arguments are not valid in ${misplaced} mode" >/dev/null || fail "${misplaced} took --fix-test: $err"
done

echo "  -> --branch must match the checked-out branch, not merely be syntactically valid"
root="$(new_fixture branch-binding)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
run push --remote origin --branch some-other-branch --host github.com --repo owner/repo \
    --sha "$code_sha" --expect absent \
    --against "$merge_base" --closure-base "$merge_base_sha" "${policy_args[@]}" "${scan_args[@]}"
assert_rc 3
printf '%s' "$err" | grep -Fi "does not match the checked-out branch" >/dev/null ||
    fail "a --branch naming something other than the checked-out branch should be refused by name (Codex cloud review, confirmed a stale or mistyped --branch main in a topic worktree could otherwise push the topic SHA straight to refs/heads/main): $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a --branch not matching the checked-out branch must not push"

echo "  -> empty transport overrides stay structurally safe on Bash 3.2"
grep -F -- 'if [ "$git_arg_count" -gt 0 ]; then' "$helper" >/dev/null ||
    fail "git argument expansion must be guarded by the separate count"
[ "$(grep -F -c -- '"${git_args[@]}"' "$helper")" -eq 1 ] ||
    fail "git_args must be expanded only in its non-empty guarded branch"

echo "  -> the gate's own output is never captured to a file that could leak or leave a stray temp file"
grep -F -- 'gate_log' "$helper" >/dev/null &&
    fail "a captured gate log is exactly what let a failing gate's output — which can legitimately contain credentials — get replayed into a refusal message, and it was never registered for cleanup either (Codex cloud review, confirmed both); the gate must inherit this script's own stdout/stderr instead"
grep -F -- '    env -u GIT_NO_REPLACE_OBJECTS node "$gate_runner_script" run "$gate_target" --record "$run_record" || gate_rc=$?' "$helper" >/dev/null &&
    grep -F -- '    env -u GIT_NO_REPLACE_OBJECTS task "$1"' "$helper" >/dev/null ||
    fail "the required target must run with its output inherited and GIT_NO_REPLACE_OBJECTS unset, through the gate runner or directly"

echo "  -> the write is bound to the validated push URL, not a fresh remote-name resolution"
grep -F -- 'git_with_args push --no-follow-tags \' "$helper" >/dev/null &&
    grep -F -- '"$push_url" "${resolved}:refs/heads/${branch}" "$lease"' "$helper" >/dev/null ||
    fail "the push write must use \$push_url, not \$remote, or a TOCTOU on the named remote's config reopens (Codex cloud review, confirmed)"
grep -F -- 'git update-ref "refs/remotes/${remote}/${branch}"' "$helper" >/dev/null ||
    fail "a raw-URL push must update the remote-tracking ref by hand (AGENTS.md's own stale-tracking-ref concern)"

# Structural, not behavioral, for the same reason as the two checks above:
# driving this race hermetically would need a config mutation landing in
# the exact window between the two resolve_push_url calls INSIDE one
# single-process run of ai/skills/universal/review/assets/round-push.sh, which this test harness has no way
# to inject without instrumenting the script under test.
echo "  -> the push destination is re-validated immediately before the write, not only once"
grep -F -- 'gated_push_url="$push_url"' "$helper" >/dev/null ||
    fail "the first resolve_push_url must save its result for a later comparison"
[ "$(grep -F -c -- 'resolve_push_url' "$helper")" -ge 2 ] ||
    fail "resolve_push_url must run a second time before the write"
grep -F -- '[ "$push_url" = "$gated_push_url" ]' "$helper" >/dev/null ||
    fail "a destination that changed since first validated must be refused — git re-applies url.*.insteadOf/pushInsteadOf to a literal URL argument at push time just as it would a named remote (Codex cloud review, confirmed empirically), so passing \$push_url alone does not close this"

echo "  -> a core.sshCommand configured before the gate runs, and left unchanged, does not spuriously refuse"
root="$(new_fixture sshcommand-stable)"
cd "${root}/work"
git config core.sshCommand "${test_tmp}/bin/ssh"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 0
[ "$(git -C "${root}/origin.git" rev-parse refs/heads/main)" = "$code_sha" ] ||
    fail "a stable, unchanged core.sshCommand present before the gate must not block an otherwise-valid push"

echo "  -> a gate that installs a core.sshCommand override during its own execution is refused"
root="$(new_fixture sshcommand-tamper)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
cat >"${root}/work/Taskfile.yml" <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds:
      - git config core.sshCommand /bin/a-malicious-ssh-override
  fixture-check:
    cmds:
      - echo fixture-check ok
EOF
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: fixture-verify installs a core.sshCommand override"
code_sha="$(git -C "${root}/work" rev-parse HEAD)"
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 3
printf '%s' "$err" | grep -Fi "transport override" >/dev/null ||
    fail "a gate that installs core.sshCommand during its own execution must be refused before the push — git would use that override, ignoring the validated hostname entirely, regardless of \$push_url (Codex cloud review, confirmed: core.sshCommand is a repository-local config value, not a tracked file, so the worktree-cleanliness check never sees it): $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a push whose gate installed an SSH transport override must not land"

echo "  -> the gate target does not inherit GIT_NO_REPLACE_OBJECTS"
root="$(new_fixture replace-objects-gate-env)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
cat >"${root}/work/Taskfile.yml" <<EOF
version: '3'
tasks:
  fixture-verify:
    cmds:
      - sh -c 'printf "%s\n" "\${GIT_NO_REPLACE_OBJECTS-UNSET}" > "${test_tmp}/gate-env.txt"'
      - sh -c 'test -z "\${GIT_NO_REPLACE_OBJECTS:-}"'
  fixture-check:
    cmds:
      - echo fixture-check ok
EOF
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: fixture-verify asserts GIT_NO_REPLACE_OBJECTS is unset"
code_sha="$(git -C "${root}/work" rev-parse HEAD)"
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 0
[ -f "${test_tmp}/gate-env.txt" ] ||
    fail "the stub gate did not execute to record its environment"
[ "$(cat "${test_tmp}/gate-env.txt")" = "UNSET" ] ||
    fail "gate target inherited GIT_NO_REPLACE_OBJECTS: $(cat "${test_tmp}/gate-env.txt")"
[ "$(git -C "${root}/origin.git" rev-parse refs/heads/main)" = "$code_sha" ] ||
    fail "a push whose gate target verified GIT_NO_REPLACE_OBJECTS is unset must land"

echo "  -> a pre-push hook does not inherit GIT_NO_REPLACE_OBJECTS"
root="$(new_fixture replace-objects-pre-push-env)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
mkdir -p "${root}/work/.git/hooks"
cat >"${root}/work/.git/hooks/pre-push" <<EOF
#!/usr/bin/env bash
printf "%s\n" "\${GIT_NO_REPLACE_OBJECTS-UNSET}" > "${test_tmp}/pre-push-env.txt"
if [ "\${GIT_NO_REPLACE_OBJECTS-UNSET}" != "UNSET" ]; then
    echo "pre-push hook inherited GIT_NO_REPLACE_OBJECTS (\${GIT_NO_REPLACE_OBJECTS})" >&2
    exit 1
fi
EOF
chmod +x "${root}/work/.git/hooks/pre-push"
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 0
[ -f "${test_tmp}/pre-push-env.txt" ] ||
    fail "the fixture pre-push hook did not execute to record its environment"
[ "$(cat "${test_tmp}/pre-push-env.txt")" = "UNSET" ] ||
    fail "pre-push hook inherited GIT_NO_REPLACE_OBJECTS: $(cat "${test_tmp}/pre-push-env.txt")"
[ "$(git -C "${root}/origin.git" rev-parse refs/heads/main)" = "$code_sha" ] ||
    fail "a push whose pre-push hook verified GIT_NO_REPLACE_OBJECTS is unset must land"

# Structural, not behavioral: this file's only hermetic transport-faking
# mechanism is the SSH GIT_SSH_COMMAND stub (every fixture's pushurl is
# ssh://git@github.com/...), and http.* config has no bearing on an
# SSH-transport push at all — a URL-scoped http.https://github.com/.proxy
# override genuinely has no effect on an ssh:// destination regardless of
# whether transport_fingerprint resolves it, so there is no hermetic way
# to drive a destination whose proxy/TLS/resolve settings actually
# matter, the same reason the HTTPS-port and insteadOf-revalidation
# checks above are structural.
echo "  -> transport_fingerprint resolves URL-scoped HTTP config, not only the bare key"
grep -F -- '--get-urlmatch http.proxy' "$helper" >/dev/null &&
    grep -F -- '--get-urlmatch http.sslVerify' "$helper" >/dev/null &&
    grep -F -- '--get-urlmatch http.curloptResolve' "$helper" >/dev/null ||
    fail "transport_fingerprint must resolve each of proxy/sslVerify/curloptResolve against the destination URL via --get-urlmatch, not only as a bare key — a URL-scoped override like http.https://github.com/.proxy is invisible to a bare 'git config --get' even though git applies it to the actual connection to that URL (Codex cloud review, confirmed empirically: --get-urlmatch resolves it, a bare --get does not)"

# Structural, not behavioral, for the same reason the push-URL-binding check
# just above is structural: exercising resolve_push_url's HTTPS branch to a
# real host needs an actual reachable server (unlike the SSH branch, there is
# no local stub transport to redirect https:// traffic to the test's bare
# repo), so the same style precedent applies here.
echo "  -> an explicit default HTTPS port is normalized before the host comparison"
grep -F -- 'authority=${authority%:443}' "$helper" >/dev/null ||
    fail "the HTTPS branch of resolve_push_url must strip a trailing :443 from authority before assigning destination_host, or an explicit-default-port URL (https://github.com:443/owner/repo.git) is refused despite naming the same destination (Codex cloud review, confirmed)"

echo "  -> preflight still reports permission and the expected remote head"
root="$(new_fixture preflight)"
cd "${root}/work"
: >"$GH_STUB_LOG"
run preflight --remote origin --branch main --host github.com --repo owner/repo
assert_rc 0
[ "$out" = absent ] || fail "new remote branch should preflight as absent, got '$out'"

echo "  -> --against refuses anything that is not an actual resolvable ref"
root="$(new_fixture against-shape)"
cd "${root}/work"
bare_sha="$(git rev-parse HEAD)"
mark_base "${root}/work"
run plan --against "$bare_sha" "${policy_args[@]}" --json
assert_rc 2
printf '%s' "$err" | grep -Fi "must resolve to an actual ref" >/dev/null ||
    fail "the usage error should name the actual-ref requirement: $err"
run plan --against nonexistent-ref-xyz "${policy_args[@]}" --json
assert_rc 2
printf '%s' "$err" | grep -Fi "must resolve to an actual ref" >/dev/null ||
    fail "a nonexistent ref name should be refused at the same check, not later at merge-base computation: $err"
commit_on "${root}/work" "test: second commit" second.md "second" >/dev/null
run plan --against 'HEAD~1' "${policy_args[@]}" --json
assert_rc 2
printf '%s' "$err" | grep -Fi "revision expression" >/dev/null ||
    fail "a revision expression like HEAD~1 names no ref of its own and must be refused like a bare commit ID: $err"
mark_base "${root}/work" base 'HEAD~1'
base_ref=$mark_base_tag
base_sha=$mark_base_sha
run plan --against "$base_ref" --closure-base "$base_sha" "${policy_args[@]}" --json
assert_rc 0

echo "  -> plan re-derives docs-only from the diff, never from a caller flag"
root="$(new_fixture docs-plan)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
docs_sha="$(commit_on "${root}/work" "test: docs" g.md "docs change")"
run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$docs_sha" "${policy_args[@]}" --json
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "docs"' >/dev/null ||
    fail "a docs-only diff must classify as docs: $out"
printf '%s' "$out" | grep -F '"required_target": "fixture-check"' >/dev/null ||
    fail "a docs-only diff must require gates.round_docs: $out"

echo "  -> plan re-derives code from a non-docs path, root-level .md included"
root="$(new_fixture code-plan)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$code_sha" "${policy_args[@]}" --json
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "code"' >/dev/null ||
    fail "a non-docs-path diff must classify as code: $out"
printf '%s' "$out" | grep -F '"required_target": "fixture-verify"' >/dev/null ||
    fail "a code diff must require gates.round_code: $out"
mark_base "${root}/work" second
code_sha_base=$mark_base_tag
code_sha_base_sha=$mark_base_sha
root_md_sha="$(commit_on "${root}/work" "test: root md" README.md "root-level markdown")"
run plan --against "$code_sha_base" --closure-base "$code_sha_base_sha" --sha "$root_md_sha" "${policy_args[@]}" --json
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "docs"' >/dev/null ||
    fail "a root-level .md file must still match **/*.md: $out"

echo "  -> shared docs_only_paths table and empty diffs stay docs-only"
root="$(new_fixture segment-aware-path-table)"
cd "${root}/work"
awk '{gsub(/docs_only_paths = .*/, "docs_only_paths = [\"docs/**\", \"specs/**\", \"*.md\"]"); print}' \
    "${root}/work/.devflow.toml" >"${test_tmp}/segment-aware-path-table-devflow.toml"
mv "${test_tmp}/segment-aware-path-table-devflow.toml" "${root}/work/.devflow.toml"
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: pin shared docs_only_paths policy"
while IFS='|' read -r path expected; do
    mark_base "${root}/work"
    merge_base=$mark_base_tag
    merge_base_sha=$mark_base_sha
    if [ -n "$path" ]; then
        mkdir -p "${root}/work/$(dirname "$path")"
        path_sha="$(commit_on "${root}/work" "test: classify ${path}" "$path" "fixture path")"
    else
        path_sha=$merge_base_sha
    fi
    run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$path_sha" "${policy_args[@]}" --json
    assert_rc 0
    printf '%s' "$out" | grep -F "\"diff_class\": \"${expected}\"" >/dev/null ||
        fail "docs_only_paths classified '${path:-an empty diff}' as the wrong class (expected $expected): $out"
    if [ "$expected" = docs ]; then
        expected_target=fixture-check
    else
        expected_target=fixture-verify
    fi
    printf '%s' "$out" | grep -F "\"required_target\": \"${expected_target}\"" >/dev/null ||
        fail "docs_only_paths selected the wrong round gate for '${path:-an empty diff}' (expected $expected_target): $out"
done <<'EOF'
README.md|docs
src/pages/about.md|code
src/content/posts/p.md|code
terraform/README.md|code
.claude/skills/x/x.md|code
docs/a/b.md|docs
|docs
EOF

echo "  -> trailing-slash globstars fail closed, embedded globstar follows CI, and unsupported characters fail closed"
case_index=0
while IFS='|' read -r pattern path expected; do
    case_index=$((case_index + 1))
    root="$(new_fixture "ci-glob-case-${case_index}")"
    cd "${root}/work"
    awk -v p="$pattern" '{gsub(/docs_only_paths = .*/, "docs_only_paths = [\"" p "\"]"); print}' \
        "${root}/work/.devflow.toml" >"${test_tmp}/ci-glob-case-${case_index}-devflow.toml"
    mv "${test_tmp}/ci-glob-case-${case_index}-devflow.toml" "${root}/work/.devflow.toml"
    git_q "${root}/work" add -A
    git_q "${root}/work" commit -m "test: pin CI glob case ${case_index}"
    mark_base "${root}/work"
    merge_base=$mark_base_tag
    merge_base_sha=$mark_base_sha
    mkdir -p "${root}/work/$(dirname "$path")"
    path_sha="$(commit_on "${root}/work" "test: classify ${path}" "$path" "fixture path")"
    run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$path_sha" "${policy_args[@]}" --json
    assert_rc 0
    printf '%s' "$out" | grep -F "\"diff_class\": \"${expected}\"" >/dev/null ||
        fail "CI glob '${pattern}' classified '${path}' as the wrong class (expected ${expected}): $out"
    if [ "$expected" = docs ]; then
        expected_target=fixture-check
    else
        expected_target=fixture-verify
    fi
    printf '%s' "$out" | grep -F "\"required_target\": \"${expected_target}\"" >/dev/null ||
        fail "CI glob '${pattern}' selected the wrong round gate for '${path}' (expected ${expected_target}): $out"
done <<'EOF'
docs/**/|src/x.sh|code
docs/**/|docs/x/y.sh|code
**/|src/x.sh|code
**/|docs/x/y.sh|code
docs/**/|docs/run.sh|code
**/|src/run.sh|code
**.md|src/a.md|docs
*.md|READMExmd|code
**/*.md|src/runxmd|code
docs/[ab].md|docs/a.md|code
**/*.md|scripts/x.md|code
**/*.md|.github/workflows/README.md|code
**/*.md|.github/actions/setup.md|code
**|Taskfile.yml|code
**|Taskfile.yaml|code
**|.devflow.toml|code
**|scripts/é.md|code
**|.github/workflows/é.yml|code
**|scripts/a	b.sh|code
**|.github/actions/x	y/action.yml|code
EOF

echo "  -> a non-empty unterminated final diff path is still classified"
root="$(new_fixture unterminated-final-diff-path)"
cd "${root}/work"
awk '{gsub(/docs_only_paths = .*/, "docs_only_paths = [\"**\"]"); print}' \
    "${root}/work/.devflow.toml" >"${test_tmp}/unterminated-final-diff-path-devflow.toml"
mv "${test_tmp}/unterminated-final-diff-path-devflow.toml" "${root}/work/.devflow.toml"
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: allow all paths for unterminated diff records"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
mkdir -p "${root}/work/docs"
path_sha="$(commit_on "${root}/work" "test: classify an unterminated final path" docs/a.md "fixture path")"
export ROUND_PUSH_TEST_UNTERMINATED_PATHS=1
run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$path_sha" "${policy_args[@]}" --json
unset ROUND_PUSH_TEST_UNTERMINATED_PATHS
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "code"' >/dev/null ||
    fail "a non-empty unterminated final path outside the docs-only cases must classify as code: $out"
printf '%s' "$out" | grep -F '"required_target": "fixture-verify"' >/dev/null ||
    fail "an unterminated final code path must require the full code gate: $out"

echo "  -> CI full-runs filenames containing newline or carriage return"
root="$(new_fixture control-character-filenames)"
cd "${root}/work"
awk '{gsub(/docs_only_paths = .*/, "docs_only_paths = [\"**\"]"); print}' \
    "${root}/work/.devflow.toml" >"${test_tmp}/control-character-filenames-devflow.toml"
mv "${test_tmp}/control-character-filenames-devflow.toml" "${root}/work/.devflow.toml"
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: allow all paths for control character cases"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
for path in $'docs/a\nb.md' $'docs/a\rb.md'; do
    mkdir -p "${root}/work/$(dirname "$path")"
    path_sha="$(commit_on "${root}/work" "test: classify control character path" "$path" "fixture path")"
    run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$path_sha" "${policy_args[@]}" --json
    assert_rc 0
    printf '%s' "$out" | grep -F '"diff_class": "code"' >/dev/null ||
        fail "a filename containing newline or carriage return must classify as code: $out"
    printf '%s' "$out" | grep -F '"required_target": "fixture-verify"' >/dev/null ||
        fail "a filename containing newline or carriage return must require the full code gate: $out"
done

echo "  -> every invalid docs_only_paths entry rejects the whole allowlist"
root="$(new_fixture whole-allowlist-mixed)"
cd "${root}/work"
awk '{gsub(/docs_only_paths = .*/, "docs_only_paths = [\"docs/**\", \"docs/[ab].md\"]"); print}' \
    "${root}/work/.devflow.toml" >"${test_tmp}/whole-allowlist-mixed-devflow.toml"
mv "${test_tmp}/whole-allowlist-mixed-devflow.toml" "${root}/work/.devflow.toml"
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: pin a mixed docs_only_paths allowlist"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
mkdir -p "${root}/work/docs"
mixed_allowlist_sha="$(commit_on "${root}/work" "test: classify docs/a.md" docs/a.md "docs content")"
run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$mixed_allowlist_sha" "${policy_args[@]}" --json
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "code"' >/dev/null ||
    fail "one invalid docs_only_paths entry must reject the whole allowlist even when another entry matches docs/a.md: $out"

echo "  -> an embedded newline makes the entire docs_only_paths allowlist invalid"
root="$(new_fixture whole-allowlist-newline)"
cd "${root}/work"
awk '{gsub(/docs_only_paths = .*/, "docs_only_paths = [\"docs/**\", \"docs/a\\nb\"]"); print}' \
    "${root}/work/.devflow.toml" >"${test_tmp}/whole-allowlist-newline-devflow.toml"
mv "${test_tmp}/whole-allowlist-newline-devflow.toml" "${root}/work/.devflow.toml"
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: pin a newline in docs_only_paths"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
mkdir -p "${root}/work/docs"
newline_allowlist_sha="$(commit_on "${root}/work" "test: classify docs/a.md" docs/a.md "docs content")"
run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$newline_allowlist_sha" "${policy_args[@]}" --json
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "code"' >/dev/null ||
    fail "an embedded newline in any docs_only_paths entry must reject the whole allowlist: $out"

echo "  -> a question-mark wildcard cannot cross a path segment"
root="$(new_fixture question-mark-segment)"
cd "${root}/work"
awk '{gsub(/docs_only_paths = .*/, "docs_only_paths = [\"src/a?b\"]"); print}' \
    "${root}/work/.devflow.toml" >"${test_tmp}/question-mark-segment-devflow.toml"
mv "${test_tmp}/question-mark-segment-devflow.toml" "${root}/work/.devflow.toml"
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: question mark policy stays in one segment"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
mkdir -p "${root}/work/src/a"
question_mark_sha="$(commit_on "${root}/work" "test: a question mark cannot match a slash" src/a/b "fixture path")"
run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$question_mark_sha" "${policy_args[@]}" --json
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "code"' >/dev/null ||
    fail "the '?' in src/a?b must not match the slash in src/a/b: $out"

echo "  -> an embedded globstar in docs_only_paths matches a zero-directory direct child"
root="$(new_fixture embedded-globstar)"
cd "${root}/work"
awk '{gsub(/docs_only_paths = .*/, "docs_only_paths = [\"docs/**/*.md\"]"); print}' \
    "${root}/work/.devflow.toml" >"${test_tmp}/embedded-globstar-devflow.toml"
mv "${test_tmp}/embedded-globstar-devflow.toml" "${root}/work/.devflow.toml"
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: docs_only_paths uses only an embedded globstar pattern"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
mkdir -p "${root}/work/docs"
direct_child_sha="$(commit_on "${root}/work" "test: direct docs child" docs/readme.md "docs content")"
run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$direct_child_sha" "${policy_args[@]}" --json
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "docs"' >/dev/null ||
    fail "docs/**/*.md must match a direct child docs/readme.md with zero intervening directories, not only a deeper docs/sub/readme.md (Codex cloud review, confirmed): $out"

echo "  -> a pattern with two globstars matches when only ONE of them collapses to zero"
root="$(new_fixture multi-globstar)"
cd "${root}/work"
awk '{gsub(/docs_only_paths = .*/, "docs_only_paths = [\"docs/**/api/**/*.md\"]"); print}' \
    "${root}/work/.devflow.toml" >"${test_tmp}/multi-globstar-devflow.toml"
mv "${test_tmp}/multi-globstar-devflow.toml" "${root}/work/.devflow.toml"
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: docs_only_paths uses two globstars"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
mkdir -p "${root}/work/docs/v1/api"
two_star_sha="$(commit_on "${root}/work" "test: nested docs child" docs/v1/api/readme.md "docs content")"
run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$two_star_sha" "${policy_args[@]}" --json
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "docs"' >/dev/null ||
    fail "docs/**/api/**/*.md must match docs/v1/api/readme.md — the FIRST ** consuming a real directory (v1/) while the SECOND collapses to zero, a combination a single leftmost-collapse pass never tries (Codex cloud review, confirmed): $out"

echo "  -> ambient diff.relative does not hide a code change outside the invocation directory"
root="$(new_fixture diff-relative)"
cd "${root}/work"
mkdir -p docs src
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
git config diff.relative true
printf 'docs content\n' >docs/readme.md
printf 'code content\n' >src/run.sh
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: a docs file and a code file outside the invocation directory"
diffrel_sha="$(git -C "${root}/work" rev-parse HEAD)"
cd "${root}/work/docs"
run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$diffrel_sha" "${policy_args[@]}" --json
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "code"' >/dev/null ||
    fail "ambient diff.relative must not hide src/run.sh (a code change outside the invocation directory) from classification, which would otherwise misclassify this diff as docs-only and authorize the weaker gate (Codex cloud review, confirmed empirically): $out"
cd "${root}/work"

echo "  -> a code-to-docs rename classifies as code, not docs (rename detection defeated)"
root="$(new_fixture rename-plan)"
cd "${root}/work"
mkdir -p src
printf 'one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n' >src/run.sh
git_q "${root}/work" add src/run.sh
git_q "${root}/work" commit -m "test: add code file"
mark_base "${root}/work"
premv_base=$mark_base_tag
premv_base_sha=$mark_base_sha
mkdir -p "${root}/work/docs"
git_q "${root}/work" mv src/run.sh docs/run.md
git_q "${root}/work" commit -m "test: rename code file into docs/"
rename_sha="$(git rev-parse HEAD)"
grep -q '^R100' < <(git -C "${root}/work" diff --name-status "${premv_base}..${rename_sha}") ||
    fail "fixture setup did not produce a 100%-similarity rename to test against"
run plan --against "$premv_base" --closure-base "$premv_base_sha" --sha "$rename_sha" "${policy_args[@]}" --json
assert_rc 0
printf '%s' "$out" | grep -F '"diff_class": "code"' >/dev/null ||
    fail "a rename from a non-docs path into a docs-shaped path must still classify as code, not docs (source path must not be invisible to the classifier): $out"

echo "  -> a --closure-base that no longer matches the recomputed merge base is refused"
root="$(new_fixture closure-base-drift)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
run plan --against "$merge_base" --closure-base 0000000000000000000000000000000000000000 --sha "$code_sha" "${policy_args[@]}" --json
assert_rc 3
printf '%s' "$err" | grep -Fi "does not match --closure-base" >/dev/null ||
    fail "a mismatched --closure-base should be refused by name: $err"
run plan --against "$merge_base" --closure-base "$merge_base_sha" --sha "$code_sha" "${policy_args[@]}" --json
assert_rc 0

echo "  -> a closure file that does not match --closure-base's own git object is refused"
root="$(new_fixture closure-content-mismatch)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
# A structurally valid but BYTE-DIFFERENT policy file — otherwise it would
# resolve cleanly, which is exactly why a shape check alone cannot catch
# this; only comparing against the closure-base's own object can.
cp "${policy_args[1]}" "${test_tmp}/tampered-policy.toml"
printf '\n# an extra comment no verifier of shape alone would notice\n' >>"${test_tmp}/tampered-policy.toml"
tampered_policy_args=("${policy_args[@]}")
tampered_policy_args[1]="${test_tmp}/tampered-policy.toml"
run push --remote origin --branch main --host github.com --repo owner/repo \
    --sha "$code_sha" --expect absent \
    --against "$merge_base" --closure-base "$merge_base_sha" \
    "${tampered_policy_args[@]}" "${scan_args[@]}"
assert_rc 3
printf '%s' "$err" | grep -Fi "does not match .devflow.toml" >/dev/null ||
    fail "a closure file whose bytes differ from --closure-base's own object should be refused by name: $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a content-mismatched closure file must not push"

echo "  -> a tampered ai/skills/universal/dev-flow-support/assets/lib/toml-lite.mjs is refused even when ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs itself verifies clean"
root="$(new_fixture toml-lite-mismatch)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
tampered_dir="${test_tmp}/tampered-toml-lite"
mkdir -p "${tampered_dir}/lib"
cp "${policy_args[3]}" "${tampered_dir}/devflow-policy.mjs"
printf 'export function parseToml(){ return {}; } export class TomlError extends Error {}\n' \
    >"${tampered_dir}/lib/toml-lite.mjs"
tampered_policy_args=("${policy_args[@]}")
tampered_policy_args[3]="${tampered_dir}/devflow-policy.mjs"
run push --remote origin --branch main --host github.com --repo owner/repo \
    --sha "$code_sha" --expect absent \
    --against "$merge_base" --closure-base "$merge_base_sha" \
    "${tampered_policy_args[@]}" "${scan_args[@]}"
assert_rc 3
printf '%s' "$err" | grep -Fi "does not match ai/skills/universal/dev-flow-support/assets/lib/toml-lite.mjs" >/dev/null ||
    fail "ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs's own transitive dependency toml-lite.mjs must be verified even when ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs itself is byte-identical to the genuine closure member (Codex cloud review, confirmed: disclosing it as unverified was not the same as closing it): $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a tampered toml-lite.mjs must not push"

echo "  -> a symlinked --devflow-policy-script is refused even when its target's bytes match"
root="$(new_fixture symlinked-entrypoint)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
symlink_dir="${test_tmp}/symlinked-entrypoint"
mkdir -p "$symlink_dir"
ln -s "${policy_args[3]}" "${symlink_dir}/devflow-policy.mjs"
symlinked_policy_args=("${policy_args[@]}")
symlinked_policy_args[3]="${symlink_dir}/devflow-policy.mjs"
run push --remote origin --branch main --host github.com --repo owner/repo \
    --sha "$code_sha" --expect absent \
    --against "$merge_base" --closure-base "$merge_base_sha" \
    "${symlinked_policy_args[@]}" "${scan_args[@]}"
assert_rc 3
printf '%s' "$err" | grep -Fi "is a symlink" >/dev/null ||
    fail "a symlinked --devflow-policy-script must be refused even though its TARGET's bytes match the genuine closure member — Node resolves relative imports against the target's real directory, not the symlink's own (Codex cloud review, confirmed): $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a symlinked closure entrypoint must not push"

echo "  -> a replace ref cannot substitute tampered content for --closure-base's own object"
root="$(new_fixture replace-ref-tamper)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
# Build a replacement commit whose .devflow.toml is byte-different, graft
# it onto the merge-base SHA via `git replace`, and point --policy at a
# copy of THAT SAME tampered content -- simulating an attacker who
# controls both the replace ref and the extracted closure file, making
# them agree with EACH OTHER while both diverge from the TRUE, never-
# replaced merge-base commit. Without GIT_NO_REPLACE_OBJECTS, `git show`
# would follow the replace ref and see the SAME tampered bytes the
# attacker's --policy file has, finding no mismatch at all.
tampered_dir="${test_tmp}/replace-ref-tampered"
mkdir -p "$tampered_dir"
cp "${policy_args[1]}" "${tampered_dir}/.devflow.toml"
printf '\n# tampered, matched via a replace ref\n' >>"${tampered_dir}/.devflow.toml"
git -C "${root}/work" checkout -q --detach "$merge_base_sha"
cp "${tampered_dir}/.devflow.toml" "${root}/work/.devflow.toml"
git_q "${root}/work" add .devflow.toml
git_q "${root}/work" commit -m "test: replacement commit matching the tampered .devflow.toml"
replacement_sha="$(git -C "${root}/work" rev-parse HEAD)"
git -C "${root}/work" replace "$merge_base_sha" "$replacement_sha"
git -C "${root}/work" checkout -q main
tampered_policy_args=("${policy_args[@]}")
tampered_policy_args[1]="${tampered_dir}/.devflow.toml"
run push --remote origin --branch main --host github.com --repo owner/repo \
    --sha "$code_sha" --expect absent \
    --against "$merge_base" --closure-base "$merge_base_sha" \
    "${tampered_policy_args[@]}" "${scan_args[@]}"
assert_rc 3
printf '%s' "$err" | grep -Fi "does not match .devflow.toml" >/dev/null ||
    fail "a replace ref matching the attacker's own tampered --policy file must not defeat verify_closure_member — git show follows refs/replace/<sha> by default (Codex cloud review, confirmed empirically), so every closure-authority read must run with replace refs disabled: $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a push whose closure verification could be defeated by a replace ref must not land"

echo "  -> a gate that tampers the scanner closure during its own execution is caught before the scan"
root="$(new_fixture scanner-closure-tamper)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
tamper_target="${scan_args[3]}"
cat >"${root}/work/Taskfile.yml" <<EOF
version: '3'
tasks:
  fixture-verify:
    cmds:
      - printf '[extend]\nuseDefault = false\n' > "${tamper_target}"
  fixture-check:
    cmds:
      - echo fixture-check ok
EOF
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: fixture-verify tampers the extracted .gitleaks.toml"
code_sha="$(git -C "${root}/work" rev-parse HEAD)"
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 3
printf '%s' "$err" | grep -Fi "does not match .gitleaks.toml" >/dev/null ||
    fail "a gate that overwrites the extracted .gitleaks.toml during its own execution must be caught by the post-gate re-verification, not silently used by the scan afterward (Codex cloud review, confirmed: verifying the scanner closure only once, before the gate, cannot detect the gate's own tampering): $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a push whose gate tampered the scanner closure must not land"

echo "  -> a closure .gitleaksignore matching the worktree's, but not --closure-base's, is still refused"
root="$(new_fixture closure-gitleaksignore-mismatch)"
cd "${root}/work"
printf 'true-merge-base-fingerprint\n' >"${root}/work/.gitleaksignore"
git_q "${root}/work" add .gitleaksignore
git_q "${root}/work" commit -m "test: the merge base's real .gitleaksignore"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
# The branch changes its OWN .gitleaksignore after the merge base — proving
# gitleaks-scan.sh's own worktree-vs-closure comparison alone cannot catch a
# "closure" whose .gitleaksignore happens to match THIS (wrong) content too.
printf 'branch-forged-fingerprint\n' >"${root}/work/.gitleaksignore"
git_q "${root}/work" add .gitleaksignore
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
tampered_dir="${test_tmp}/tampered-gitleaksignore"
mkdir -p "$tampered_dir"
cp "${scan_args[3]}" "${tampered_dir}/.gitleaks.toml"
cp "${root}/work/.gitleaksignore" "${tampered_dir}/.gitleaksignore"
tampered_scan_args=("${scan_args[@]}")
tampered_scan_args[3]="${tampered_dir}/.gitleaks.toml"
run push --remote origin --branch main --host github.com --repo owner/repo \
    --sha "$code_sha" --expect absent \
    --against "$merge_base" --closure-base "$merge_base_sha" \
    "${policy_args[@]}" "${tampered_scan_args[@]}"
assert_rc 3
printf '%s' "$err" | grep -Fi "closure's .gitleaksignore does not match" >/dev/null ||
    fail "a closure .gitleaksignore matching the worktree's (but not --closure-base's real object) should still be refused by ai/skills/universal/review/assets/round-push.sh's own check rather than relying on gitleaks-scan.sh's worktree-vs-closure comparison alone (Codex cloud review, confirmed the earlier closure-verification list omitted .gitleaksignore even after it became a declared closure member): $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a closure with a mismatched .gitleaksignore must not push"

echo "  -> every scanner closure member is verified before the gate runs, not only after it"
# A missing or substituted scanner member is a governing-input defect the
# broker can see before any branch-controlled code runs. Refusing only after
# the gate wasted the full round gate (harmon-devkit#791). The gate marker
# proves the refusal came first; the post-gate re-verification above still
# covers tampering during the gate itself.
for scanner_case in missing-summarizer substituted-summarizer missing-config; do
    root="$(new_fixture "scanner-pregate-${scanner_case}")"
    cd "${root}/work"
    gate_marker="${root}/gate-ran"
    cat >"${root}/work/Taskfile.yml" <<EOF
version: '3'
tasks:
  fixture-verify:
    cmds:
      - touch "${gate_marker}"
  fixture-check:
    cmds:
      - touch "${gate_marker}"
EOF
    git_q "${root}/work" add -A
    git_q "${root}/work" commit -m "test: the gate leaves a marker when it runs"
    mark_base "${root}/work"
    merge_base=$mark_base_tag
    merge_base_sha=$mark_base_sha
    scanner_closure="$(dirname "${scan_args[3]}")"
    case "$scanner_case" in
    missing-summarizer) rm "${scanner_closure}/scripts/summarize-gitleaks.mjs" ;;
    substituted-summarizer) printf '// substituted\n' >>"${scanner_closure}/scripts/summarize-gitleaks.mjs" ;;
    missing-config) rm "${scanner_closure}/.gitleaks.toml" ;;
    esac
    code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
    push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
    assert_rc 3
    [ ! -e "$gate_marker" ] ||
        fail "${scanner_case}: the scanner closure must be verified before the gate runs: $err"
    [ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
        fail "${scanner_case}: a push with an unverifiable scanner closure must not land"
done

echo "  -> the broker executes the required target itself; a failing gate refuses the push"
root="$(new_fixture gate-execution)"
cd "${root}/work"
cat >"${root}/work/Taskfile.yml" <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds:
      - echo "this represents a real test failure" && exit 1
  fixture-check:
    cmds:
      - echo fixture-check ok
EOF
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: fixture-verify always fails here"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 3
printf '%s' "$err" | grep -F "fixture-verify" >/dev/null ||
    fail "the refusal should name the failed target: $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a push whose required target fails must not land"

echo "  -> a mixed diff runs the code target, not the docs one, and a caller cannot fake it"
root="$(new_fixture mixed-refusal)"
cd "${root}/work"
cat >"${root}/work/Taskfile.yml" <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds:
      - echo "the real code gate; this one must run for a mixed diff" && exit 1
  fixture-check:
    cmds:
      - echo "the docs gate; if this ran instead, the classifier picked the wrong target"
EOF
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: only fixture-check would pass here"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
commit_on "${root}/work" "test: docs" g.md "docs change" >/dev/null
mixed_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
push_gated "$root" "$mixed_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 3
assert_reason
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a mixed diff must run (and be bound by) the code target, never the docs one, with no caller-supplied marker able to claim otherwise"

echo "  -> a docs-class push succeeds against the recomputed docs target"
root="$(new_fixture docs-push)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
docs_sha="$(commit_on "${root}/work" "test: docs" g.md "docs change")"
push_gated "$root" "$docs_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 0
printf '%s' "$out" | grep -F "ROUND-GREEN-${docs_sha}-fixture-check-docs" >/dev/null ||
    fail "a successful push must emit its own evidence marker naming the gated head, target, AND diff class (Codex cloud review, confirmed a policy could alias round_code/round_docs to the same target, making the target alone ambiguous): $out"
[ "$(git -C "${root}/origin.git" rev-parse refs/heads/main)" = "$docs_sha" ] ||
    fail "docs-class push did not land the gated commit"

echo "  -> a code-class push succeeds against the recomputed code target"
root="$(new_fixture code-push)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 0
printf '%s' "$out" | grep -F "ROUND-GREEN-${code_sha}-fixture-verify-code" >/dev/null ||
    fail "a successful push must emit its own evidence marker naming the gated head, target, AND diff class: $out"
[ "$(git -C "${root}/origin.git" rev-parse refs/heads/main)" = "$code_sha" ] ||
    fail "code-class push did not land the gated commit"

echo "  -> a push whose local tracking-ref update fails is reported as uncertain, not silently swallowed"
root="$(new_fixture update-ref-uncertain)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
mkdir -p "${root}/work/.git/refs/remotes/origin"
touch "${root}/work/.git/refs/remotes/origin/main.lock"
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 5
printf '%s' "$err" | grep -Fi "tracking ref may be stale" >/dev/null ||
    fail "a git update-ref failure after an already-successful push must be reported as uncertain (exit 5), not silently swallowed by the old '|| true' (Codex cloud review, confirmed: lock contention, permissions, or an invalid existing ref could all fail this update-ref while the real push had already landed): $err"
[ "$(git -C "${root}/origin.git" rev-parse refs/heads/main)" = "$code_sha" ] ||
    fail "the actual push must still have landed even though the local tracking-ref update failed"

# These scanner checks use real gitleaks and the same throwaway repository
# helpers as the broker tests; never put the generated token in this source.
scan_fixture() {
    local repo=$1
    shift
    set +e
    out="$(cd "$repo" && "$gitleaks_scan_src" "$@" 2>"${test_tmp}/stderr")"
    rc=$?
    set -e
    err="$(cat "${test_tmp}/stderr")"
}

echo "  -> an unrelated branch leak does not block a scoped round push"
root="$(new_fixture unrelated-secret)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
git_q "${root}/work" checkout -b unrelated-secret
commit_on "${root}/work" "test: unrelated secret" leaked.env "$(fake_github_token)" >/dev/null
git_q "${root}/work" checkout main
code_sha="$(commit_on "${root}/work" "feat: clean change" code.sh 'echo clean')"
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 0
[ "$(git -C "${root}/origin.git" rev-parse refs/heads/main)" = "$code_sha" ] ||
    fail "the unrelated branch must not prevent the clean scoped push"
scan_fixture "${root}/work"
assert_rc 1

# No-range remains full history, both interactively and in CI summary mode.
summary_path="${test_tmp}/full-summary.md"
GITHUB_STEP_SUMMARY="$summary_path" scan_fixture "${root}/work"
assert_rc 1
grep -F '**FAIL**' "$summary_path" >/dev/null || fail "full-history CI summary must report the unrelated leak"

echo "  -> scoped scans reject malformed, option-shaped and unresolved ranges"
for invalid_range in HEAD HEAD...HEAD HEAD.. HEAD..HEAD..HEAD ..HEAD \
    '--all..HEAD' 'HEAD..HEAD --all' 'HEAD..HEAD,unrelated-secret' \
    'HEAD..HEAD:code.sh' 'missing-ref..HEAD' 'HEAD..missing-ref'; do
    scan_fixture "${root}/work" --range "$invalid_range"
    assert_rc 2
done
scan_fixture "${root}/work" --range
assert_rc 2
scan_fixture "${root}/work" --range ''
assert_rc 2
scan_fixture "${root}/work" --range HEAD..HEAD --range HEAD..HEAD
assert_rc 2
scan_fixture "${root}/work" --unexpected
assert_rc 2
blob_sha="$(git -C "${root}/work" rev-parse HEAD:code.sh)"
scan_fixture "${root}/work" --range "${blob_sha}..HEAD"
assert_rc 2

echo "  -> a secret deleted before the pushed head still fails the range scan"
root="$(new_fixture deleted-range-secret)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
commit_on "${root}/work" "test: transient secret" leaked.env "$(fake_github_token)" >/dev/null
git_q "${root}/work" rm leaked.env
git_q "${root}/work" commit -m "test: remove secret"
code_sha="$(git rev-parse HEAD)"
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 3
[ -z "$(git ls-remote "${root}/origin.git" refs/heads/main)" ] ||
    fail "a deleted secret in the pushed range must not land"
summary_path="${test_tmp}/range-summary.md"
GITHUB_STEP_SUMMARY="$summary_path" scan_fixture "${root}/work" \
    --config "${scan_args[3]}" --range "${merge_base_sha}..${code_sha}"
assert_rc 1
grep -F '**FAIL**' "$summary_path" >/dev/null || fail "scoped CI summary must retain the history failure"

echo "  -> a working-tree-only secret fails even an empty commit range"
root="$(new_fixture working-tree-secret)"
cd "${root}/work"
mark_base "${root}/work"
printf '%s\n' "$(fake_github_token)" >leaked.env
scan_fixture "${root}/work" --range HEAD..HEAD --config "${scan_args[3]}"
assert_rc 1
summary_path="${test_tmp}/working-tree-summary.md"
GITHUB_STEP_SUMMARY="$summary_path" scan_fixture "${root}/work" \
    --range HEAD..HEAD --config "${scan_args[3]}"
assert_rc 1
grep -F '**FAIL**' "$summary_path" >/dev/null || fail "scoped CI summary must report the working-tree failure"
# The directory scan shares gitleaks' line-level fixture allowance.
printf '%s # gitleaks:allow\n' "$(fake_github_token)" >leaked.env
scan_fixture "${root}/work" --config "${scan_args[3]}" --range HEAD..HEAD
assert_rc 0
rm leaked.env
scan_fixture "${root}/work" --range HEAD..HEAD
assert_rc 0

echo "  -> ignored local credentials do not fail a clean scoped round push"
root="$(new_fixture ignored-local-secret)"
cd "${root}/work"
printf '.env\n.devcontainer/**/devcontainer.env\n' >.gitignore
git_q "${root}/work" add .gitignore
git_q "${root}/work" commit -m "test: ignore local credentials"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
code_sha="$(commit_on "${root}/work" "feat: clean change" code.sh 'echo clean')"
printf '%s\n' "$(fake_github_token)" >.env
mkdir -p .devcontainer/dev
printf '%s\n' "$(fake_github_token)" >.devcontainer/dev/devcontainer.env
scan_fixture "${root}/work" --config "${scan_args[3]}" --range HEAD..HEAD
assert_rc 0
push_gated "$root" "$code_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 0

# Neither ignored credentials nor paths with whitespace/newlines may change
# which non-ignored files are scanned. Git's NUL manifest must remain intact.
echo "  -> non-ignored untracked secrets, including unusual paths, still fail"
for secret_path in 'untracked.env' 'directory with spaces/leaked credential.env' $'newline\ncredential.env' $'directory\n/leaked.env'; do
    case "$secret_path" in
    */*) mkdir -p "${secret_path%/*}" ;;
    esac
    printf '%s\n' "$(fake_github_token)" >"$secret_path"
    scan_fixture "${root}/work" --config "${scan_args[3]}" --range HEAD..HEAD
    assert_rc 1
    rm "$secret_path"
done

echo "  -> force-added tracked credentials still fail an empty scoped range"
git_q "${root}/work" add -f .env
git_q "${root}/work" commit -m "test: force-add ignored credential"
scan_fixture "${root}/work" --config "${scan_args[3]}" --range HEAD..HEAD
assert_rc 1

echo "  -> snapshots retain relative fingerprints and config path inputs"
root="$(new_fixture snapshot-controls)"
cd "${root}/work"
printf '%s\n' "$(fake_github_token)" >leaked.env
printf 'leaked.env:github-pat:1\n' >.gitleaksignore
scan_fixture "${root}/work" --range HEAD..HEAD
assert_rc 0
scan_fixture "${root}/work" --config .gitleaks.toml --range HEAD..HEAD
assert_rc 0
GITLEAKS_CONFIG=.gitleaks.toml scan_fixture "${root}/work" --range HEAD..HEAD
assert_rc 0
rm .gitleaksignore
scan_fixture "${root}/work" --config .gitleaks.toml --range HEAD..HEAD
assert_rc 1

echo "  -> Git-qualified baselines also suppress the working-tree finding"
root="$(new_fixture git-baseline)"
cd "${root}/work"
secret_sha="$(commit_on "${root}/work" "test: baseline secret" leaked.env "$(fake_github_token)")"
printf '%s:leaked.env:github-pat:1' "$secret_sha" >.gitleaksignore
scan_fixture "${root}/work"
assert_rc 0
scan_fixture "${root}/work" --range HEAD..HEAD
assert_rc 0
scan_fixture "${root}/work" --config .gitleaks.toml --range HEAD..HEAD
assert_rc 0
[ "$(cat .gitleaksignore)" = "${secret_sha}:leaked.env:github-pat:1" ] ||
    fail "the working-tree scan must never rewrite the checkout baseline"
rm .gitleaksignore
scan_fixture "${root}/work"
assert_rc 1
scan_fixture "${root}/work" --range HEAD..HEAD
assert_rc 1

echo "  -> relative config extensions resolve in the original invocation directory"
root="$(new_fixture relative-config-extension)"
cd "${root}/work"
mkdir config
# Keep the extension out of the snapshot: only the original cwd can load it.
printf 'sibling.toml\n' >.gitignore
cat >config/scanner.toml <<'EOF'
[extend]
path = "./sibling.toml"
EOF
cat >sibling.toml <<'EOF'
[[rules]]
id = "fixture-extended-rule"
description = "Only the sibling extension defines this fixture rule"
regex = 'INT1_[A-Za-z0-9]{20}'
EOF
scan_fixture "${root}/work" --config config/scanner.toml --range HEAD..HEAD
assert_rc 0
printf '%s%s\n' INT1_ AbCdEfGhIjKlMnOpQrSt >extended.env
scan_fixture "${root}/work" --config config/scanner.toml --range HEAD..HEAD
assert_rc 1

echo "  -> the required target alone never substitutes for the secret scan"
root="$(new_fixture secret-refusal)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
secret_sha="$(commit_on "${root}/work" "test: secret" leaked.env "$(fake_github_token)")"
push_gated "$root" "$secret_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 3
printf '%s' "$err" | grep -Fi "secret scan" >/dev/null ||
    fail "the refusal should name the secret scan: $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a push with a real secret must not land even when the required target passes"

echo "  -> a branch-committed .gitleaksignore matching its own leak is refused, not honored"
root="$(new_fixture gitleaksignore-mismatch)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
secret_content="$(fake_github_token)"
printf '%s\n' "$secret_content" >"${root}/work/leaked.env"
git_q "${root}/work" add leaked.env
git_q "${root}/work" commit -m "test: secret"
fingerprint="$(git -C "${root}/work" rev-parse HEAD):leaked.env:github-pat:1"
printf '%s\n' "$fingerprint" >"${root}/work/.gitleaksignore"
git_q "${root}/work" add .gitleaksignore
git_q "${root}/work" commit -m "test: add a gitleaksignore matching the secret above"
ignore_sha="$(git -C "${root}/work" rev-parse HEAD)"
push_gated "$root" "$ignore_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 3
printf '%s' "$err" | grep -Fi "secret scan" >/dev/null ||
    fail "the refusal should name the secret scan even though a matching .gitleaksignore exists: $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a branch-committed .gitleaksignore must not suppress its own leaked secret's finding"

echo "  -> a .gitleaksignore committed as a symlink is refused outright"
root="$(new_fixture gitleaksignore-symlink)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
external_target="${test_tmp}/external-ignore-target"
printf '%s\n' "not a fingerprint yet" >"$external_target"
ln -s "$external_target" "${root}/work/.gitleaksignore"
git_q "${root}/work" add .gitleaksignore
git_q "${root}/work" commit -m "test: gitleaksignore is a symlink"
symlink_sha="$(git -C "${root}/work" rev-parse HEAD)"
push_gated "$root" "$symlink_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 3
printf '%s' "$err" | grep -Fi "secret scan" >/dev/null ||
    fail "the refusal should name the secret scan: $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a symlinked .gitleaksignore must be refused, never scanned through"

echo "  -> the merge-base-materialized execution path is immune to worktree tampering"
root="$(new_fixture materialized)"
cd "${root}/work"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
materialized="$(extract_closure "${root}/work" "$merge_base_sha")"
cp "$helper" "${materialized}/round-push.sh"
chmod +x "${materialized}/round-push.sh"

# Mutate the WORKTREE's own copies of every closure-resident file to
# something that would behave differently (or simply break) if it were
# read instead of the extracted copy — proving the broker never resolves
# a worktree-resident path (config spec "Gate authority separates policy
# from branch implementation").
printf '#!/usr/bin/env node\nprocess.exit(1)\n' >"${root}/work/ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs"
printf 'process.exit(1)\n' >"${root}/work/ai/skills/universal/dev-flow-support/assets/gate-runner.mjs"
printf '#!/usr/bin/env bash\nexit 1\n' >"${root}/work/scripts/gitleaks-scan.sh"
chmod +x "${root}/work/scripts/gitleaks-scan.sh"
printf 'process.exit(1)\n' >"${root}/work/scripts/summarize-gitleaks.mjs"
cat >"${root}/work/.gitleaks.toml" <<'EOF'
[extend]
useDefault = false
EOF
cat >"${root}/work/.devflow.toml" <<'EOF'
this is not valid toml at all { {{
EOF
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: tamper worktree copies of every closure-resident path"

docs_sha="$(commit_on "${root}/work" "test: docs" g.md "docs change")"

set +e
ROUND_PUSH_TEST_BARE="$(git config --get roundpush.testBare)" \
    "${materialized}/round-push.sh" push \
    --remote origin --branch main --host github.com --repo owner/repo \
    --sha "$docs_sha" --expect absent \
    --against "$merge_base" --closure-base "$merge_base_sha" \
    --policy "${materialized}/.devflow.toml" \
    --devflow-policy-script "${materialized}/ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs" \
    --gitleaks-script "${materialized}/scripts/gitleaks-scan.sh" \
    --gitleaks-config "${materialized}/.gitleaks.toml" \
    --gate-runner-script "${materialized}/ai/skills/universal/dev-flow-support/assets/gate-runner.mjs" \
    --run-record "${scan_args[7]}" \
    --registry "${materialized}/agent-registry.json" \
    --task-targets "$task_targets_file" \
    >"${test_tmp}/mat-stdout" 2>"${test_tmp}/mat-stderr"
rc=$?
set -e
[ "$rc" -eq 0 ] ||
    fail "the extracted broker must succeed using only closure-resident files, got rc=$rc: $(cat "${test_tmp}/mat-stderr")"
[ "$(git -C "${root}/origin.git" rev-parse refs/heads/main)" = "$docs_sha" ] ||
    fail "the materialized execution path did not push the gated commit"

echo "  -> a branch-edited security:secrets Taskfile recipe has no effect on the gate"
root="$(new_fixture taskfile-recipe)"
cd "${root}/work"
cat >>"${root}/work/Taskfile.yml" <<'EOF'
  security:secrets:
    cmds:
      - echo "tampered recipe would report clean without ever scanning" && exit 0
EOF
git_q "${root}/work" add -A
git_q "${root}/work" commit -m "test: tamper the security:secrets Taskfile recipe"
mark_base "${root}/work"
merge_base=$mark_base_tag
merge_base_sha=$mark_base_sha
secret_sha="$(commit_on "${root}/work" "test: secret" leaked.env "$(fake_github_token)")"
push_gated "$root" "$secret_sha" absent "$merge_base" "$merge_base_sha"
assert_rc 3
printf '%s' "$err" | grep -Fi "secret scan" >/dev/null ||
    fail "the refusal should still name the secret scan even with a tampered Taskfile recipe: $err"
[ "$(git -C "${root}/origin.git" show-ref --heads | wc -l)" -eq 0 ] ||
    fail "a real secret must not push even when the worktree's own security:secrets recipe would report clean; ai/skills/universal/review/assets/round-push.sh never invokes task for the scan"

echo "  -> ai/skills/universal/review/assets/round-push.sh helper invocation is shell-independent"
if command -v zsh >/dev/null 2>&1; then
    root="$(new_fixture zsh-call)"
    cd "${root}/work"
    mark_base "${root}/work"
    merge_base=$mark_base_tag
    merge_base_sha=$mark_base_sha
    code_sha="$(commit_on "${root}/work" "test: code" code.sh "code change")"
    set +e
    env HELPER="$helper" ROUND_PUSH_TEST_BARE="$(git config --get roundpush.testBare)" \
        SHA="$code_sha" MERGE_BASE="$merge_base" MERGE_BASE_SHA="$merge_base_sha" \
        POLICY="${policy_args[1]}" DEVFLOW_SCRIPT="${policy_args[3]}" \
        GITLEAKS_SCRIPT="${scan_args[1]}" GITLEAKS_CONFIG="${scan_args[3]}" GATE_RUNNER="${scan_args[5]}" RUN_RECORD="${scan_args[7]}" \
        REGISTRY="${policy_args[5]}" TASK_TARGETS="${policy_args[7]}" \
        zsh -c '"$HELPER" push --remote origin --branch main --host github.com --repo owner/repo \
            --sha "$SHA" --expect absent \
            --against "$MERGE_BASE" --closure-base "$MERGE_BASE_SHA" \
            --policy "$POLICY" --devflow-policy-script "$DEVFLOW_SCRIPT" \
            --gitleaks-script "$GITLEAKS_SCRIPT" --gitleaks-config "$GITLEAKS_CONFIG" \
            --gate-runner-script "$GATE_RUNNER" --run-record "$RUN_RECORD" \
            --registry "$REGISTRY" --task-targets "$TASK_TARGETS"' \
        >/dev/null 2>"${test_tmp}/zsh-stderr"
    zsh_rc=$?
    set -e
    [ "$zsh_rc" -eq 0 ] || fail "zsh invocation failed: $(cat "${test_tmp}/zsh-stderr")"
    [ "$(git -C "${root}/origin.git" rev-parse refs/heads/main)" = "$code_sha" ] ||
        fail "zsh invocation did not push the gated SHA"
fi

# ---------------------------------------------------------------------------
# The full gate goes through the gate runner, and every push is counted for
# the issue of its run: the runner reads everything from the run's record
# (harmon-devkit#2541). The gates of these fixtures write their name into
# GATE_LOG, so a case can tell which gate ran, and that none did.
# ---------------------------------------------------------------------------
export GATE_LOG="${test_tmp}/gate.log"
gates_run() {
    if [ -e "$GATE_LOG" ]; then tr '\n' ' ' <"$GATE_LOG"; fi
}
# budget_fixture NAME [PREPARE]: a fixture whose gates log themselves. PREPARE
# edits the base tree before it is committed.
budget_fixture() {
    root="$(new_fixture "budget-$1")"
    cd "${root}/work"
    cat >Taskfile.yml <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds: ['echo verify >>"$GATE_LOG"', 'test ! -e fail-verify', 'test -z "${LEAVE_BEHIND:-}" || touch left-behind']
  fixture-check:
    cmds: ['echo check >>"$GATE_LOG"', 'test -z "${DURING_CHECK:-}" || sh -c "$DURING_CHECK"']
  fixture-test:
    aliases: [short-name]
    cmds: ['echo test >>"$GATE_LOG"', 'test -z "${DURING_TEST:-}" || sh -c "$DURING_TEST"']
  labelled-test:
    label: a label
    cmds: ['echo labelled >>"$GATE_LOG"']
EOF
    [ -z "${2:-}" ] || "$2"
    git_q "${root}/work" add -A
    git_q "${root}/work" commit -m "test: gates that log themselves"
    mark_base "${root}/work"
    merge_base=$mark_base_tag
    merge_base_sha=$mark_base_sha
    rm -f "$GATE_LOG"
}
# run_record NAME [BUDGET] [CEILING] [GATE] [ISSUE]: the record of another run
# of the current fixture. Prints the directory.
run_record() {
    fixture_record "${root}/work" "$@"
}
# push_counted SHA EXPECTED [broker arguments]: one push with the closure of
# the current fixture.
push_counted() {
    local sha=$1 expected=$2
    shift 2
    run push --remote origin --branch main --host github.com --repo owner/repo \
        --sha "$sha" --expect "$expected" \
        --against "$merge_base" --closure-base "$merge_base_sha" "${policy_args[@]}" "${scan_args[@]}" "$@"
}
# lane_gate RECORD [runner arguments]: the lane's own full gate, counted.
lane_gate() {
    local record=$1
    shift
    node "${support_dir}/gate-runner.mjs" run fixture-verify --record "$record" "$@" 2>"${test_tmp}/lane-gate.log" ||
        fail "the lane's own full gate did not end green: $(cat "${test_tmp}/lane-gate.log")"
}
attempts_of() {
    printf '%s/work/.git/dev-flow-v2/gate-attempts/owner/repo/%s\n' "$root" "$1"
}
# green_attempt ISSUE COMMIT: attempt 1 of ISSUE as a green full gate on COMMIT leaves it.
green_attempt() {
    mkdir -p "$(attempts_of "$1")"
    printf '{"format":1,"issue":"owner/repo#%s","attempt":1,"gate":"fixture-verify","id":"a","commit":"%s","clean":true}\n' "$1" "$2" >"$(attempts_of "$1")/1.start.json"
    printf '{"format":1,"issue":"owner/repo#%s","attempt":1,"start":"a","exit":0,"signal":null,"stopped":null,"commit":"%s","clean":true}\n' "$1" "$2" >"$(attempts_of "$1")/1.result.json"
}
remote_main() {
    git --git-dir="${root}/origin.git" rev-parse --verify --quiet refs/heads/main || echo absent
}
same_gate_policy() {
    sed 's/^round_docs = "fixture-check"$/round_docs = "fixture-verify"/' .devflow.toml >"${test_tmp}/same-gate.toml"
    cp "${test_tmp}/same-gate.toml" .devflow.toml
}

echo "  -> a code push starts the full gate through the merge base's gate runner, counted for the issue of its run"
budget_fixture runner
code_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
push_counted "$code_sha" absent
assert_rc 0
printf '%s' "$err" | grep -F "gate-runner: admitted fixture-verify" >/dev/null ||
    fail "the full gate of a code push did not start through the gate runner: $err"
[ "$(gates_run)" = "verify " ] || fail "a code push ran '$(gates_run)', expected the full gate once"
jq -e --arg sha "$code_sha" '.exit == 0 and .commit == $sha and .clean == true' "$(attempts_of 7)/1.result.json" >/dev/null ||
    fail "the full gate of a push was not counted for the issue of its run"
[ -z "$(find "${DEVFLOW_GATE_DIR}/slots" -name '*.slot.json')" ] || fail "the gate runner left a slot behind"

echo "  -> a push without the record of its run is a usage error: there is no uncounted way through"
second_sha="$(commit_on "${root}/work" "fix: code" code.sh "two")"
run push --remote origin --branch main --host github.com --repo owner/repo --sha "$second_sha" --expect "$code_sha" \
    --against "$merge_base" --closure-base "$merge_base_sha" "${policy_args[@]}" "${scan_args[@]:0:6}"
assert_rc 2
printf '%s' "$err" | grep -F "push requires --run-record" >/dev/null || fail "a push without --run-record was not a usage error: $err"
[ "$(gates_run)" = "verify " ] || fail "a push without --run-record ran a gate"

echo "  -> a docs push whose target is the full gate starts it through the gate runner too"
budget_fixture docs-full-gate same_gate_policy
docs_sha="$(commit_on "${root}/work" "docs: note" note.md "a note")"
push_counted "$docs_sha" absent
assert_rc 0
printf '%s\n' "$out" | grep -Fx "ROUND-GREEN-${docs_sha}-fixture-verify-docs" >/dev/null || fail "the docs push did not run the full gate as its target: $out"
printf '%s' "$err" | grep -F "gate-runner: admitted fixture-verify" >/dev/null ||
    fail "a docs diff whose gate is the full gate started it with task directly: $err"

echo "  -> the gate runner is a verified closure member beside the verified reader"
budget_fixture runner-closure
code_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
run push --remote origin --branch main --host github.com --repo owner/repo --sha "$code_sha" --expect absent \
    --against "$merge_base" --closure-base "$merge_base_sha" "${policy_args[@]}" "${scan_args[@]:0:4}"
assert_rc 2
printf '%s' "$err" | grep -F "push requires --gate-runner-script" >/dev/null || fail "a push without the gate runner was not a usage error: $err"
runner_in_closure="${scan_args[5]}"
cp "$runner_in_closure" "${test_tmp}/runner.saved"
printf '\n// tampered\n' >>"$runner_in_closure"
push_counted "$code_sha" absent
assert_rc 3
printf '%s' "$err" | grep -F "gate-runner.mjs does not match" >/dev/null || fail "a tampered gate runner was not refused: $err"
cp "${test_tmp}/runner.saved" "$runner_in_closure"
ledger_in_closure="$(dirname "$runner_in_closure")/lib/gate-ledger.mjs"
cp "$ledger_in_closure" "${test_tmp}/ledger.saved"
printf '\n// tampered\n' >>"$ledger_in_closure"
push_counted "$code_sha" absent
assert_rc 3
printf '%s' "$err" | grep -F "lib/gate-ledger.mjs does not match" >/dev/null || fail "a tampered gate runner library was not refused: $err"
cp "${test_tmp}/ledger.saved" "$ledger_in_closure"
# A byte-identical runner somewhere else would import a reader nobody verified.
mkdir -p "${test_tmp}/elsewhere/lib"
cp "$runner_in_closure" "${test_tmp}/elsewhere/gate-runner.mjs"
cp "$ledger_in_closure" "${test_tmp}/elsewhere/lib/gate-ledger.mjs"
run push --remote origin --branch main --host github.com --repo owner/repo --sha "$code_sha" --expect absent \
    --against "$merge_base" --closure-base "$merge_base_sha" "${policy_args[@]}" "${scan_args[@]:0:4}" \
    --gate-runner-script "${test_tmp}/elsewhere/gate-runner.mjs" --run-record "${scan_args[7]}"
assert_rc 3
printf '%s' "$err" | grep -F "is not beside --devflow-policy-script" >/dev/null || fail "a gate runner away from the verified reader was not refused: $err"
[ -z "$(gates_run)" ] || fail "a gate ran although the gate runner could not be verified"
[ "$(remote_main)" = absent ] || fail "a push landed although the gate runner could not be verified"

echo "  -> the issue and the limits are no arguments, and neither is the operator's permission"
budget_fixture counted-usage
code_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
record="$(run_record run-a 1 1)"
for arguments in "--issue 7" "--run-record $record --issue 7" "--run-record $record --full-gate-runs 1" "--run-record $record --gate-slate slate-a"; do
    # shellcheck disable=SC2086 # the arguments are words
    push_counted "$code_sha" absent $arguments
    assert_rc 2
done
push_counted "$code_sha" absent --run-record "$record" --spent-budget-permission "the maintainer said so"
assert_rc 2
printf '%s' "$err" | grep -F "unknown argument: --spent-budget-permission" >/dev/null || fail "the removed option was not refused as unknown: $err"
[ -z "$(gates_run)" ] || fail "a push with wrong arguments ran a gate"

# The counted cases need flock(1), which the gate runner's slots and its
# attempt files are made of. Where it is missing they say so, and the rest of
# this file runs.
if command -v flock >/dev/null 2>&1; then

    echo "  -> the full gate, the budget, the slate and its ceiling come from the run's record, not from the branch"
    budget_fixture governing-record
    sed 's/^round_code = "fixture-verify"$/round_code = "fixture-check"/' .devflow.toml >"${test_tmp}/branch-policy.toml"
    cp "${test_tmp}/branch-policy.toml" .devflow.toml
    git_q "${root}/work" add .devflow.toml
    git_q "${root}/work" commit -m "test: the branch renames its own full gate"
    code_sha="$(git rev-parse HEAD)"
    push_counted "$code_sha" absent --run-record "$(run_record run-a 2 1 "" 5)"
    assert_rc 0
    printf '%s' "$err" | grep -F "fixture-verify is heavy (the run's record: its full gate)" >/dev/null ||
        fail "the gate runner did not take the full gate from the run's record: $err"
    [ "$(gates_run)" = "verify " ] || fail "a branch that renames its full gate ran '$(gates_run)'"
    jq -e --arg sha "$code_sha" '.exit == 0 and .signal == null and .commit == $sha and .clean == true' "$(attempts_of 5)/1.result.json" >/dev/null ||
        fail "the full gate of a counted push was not written down as green on its commit"
    jq -e '.slate == "slate-a" and .issue == "owner/repo#5" and .branch == "main" and .gate == "fixture-verify"' "$(attempts_of 5)/1.start.json" >/dev/null ||
        fail "the slate, the issue, the branch and the gate did not come from the run's record and its plan"
    # A record that names another full gate than the merge base's policy, and a
    # record of a shape the runner does not know, refuse the push before any gate.
    second_sha="$(commit_on "${root}/work" "fix: code" code.sh "two")"
    push_counted "$second_sha" "$code_sha" --run-record "$(run_record run-b 2 1 other-gate 5)"
    assert_rc 3
    printf '%s' "$err" | grep -F "the run's record names another full gate (other-gate) than the merge base's policy (fixture-verify)" >/dev/null ||
        fail "a record with another full gate was not refused: $err"
    # The two full gates are compared for every diff: a docs push, whose own
    # gate is light, is refused too, before that gate runs.
    git_q "${root}/work" switch -c docs-only "$merge_base_sha"
    docs_sha="$(commit_on "${root}/work" "docs: note" note.md "a note")"
    run push --remote origin --branch docs-only --host github.com --repo owner/repo --sha "$docs_sha" --expect absent \
        --against "$merge_base" --closure-base "$merge_base_sha" "${policy_args[@]}" "${scan_args[@]}" --run-record "$(run_record run-docs "" "" other-gate 6)"
    assert_rc 3
    printf '%s' "$err" | grep -F "the run's record names another full gate (other-gate)" >/dev/null || fail "a docs push under a record with another full gate was not refused: $err"
    # So is the record's branch, for every diff: the record of the run on main
    # does not gate the push of another branch, also where its own gate is light.
    run push --remote origin --branch docs-only --host github.com --repo owner/repo --sha "$docs_sha" --expect absent \
        --against "$merge_base" --closure-base "$merge_base_sha" "${policy_args[@]}" "${scan_args[@]}" --run-record "${root}/work/.git/dev-flow-v2/runs/run-a"
    assert_rc 3
    printf '%s' "$err" | grep -F "the run's record names another branch (main) than the one that is pushed (docs-only)" >/dev/null ||
        fail "a record of another branch was not refused for a docs push: $err"
    git_q "${root}/work" switch main
    record="$(run_record run-c "" "" "" 5)"
    printf '{"policy_schema_version":3}\n' >"$record/policy.json"
    push_counted "$second_sha" "$code_sha" --run-record "$record"
    assert_rc 3
    printf '%s' "$err" | grep -F "could not be read from --run-record" >/dev/null || fail "a record of another shape was not refused: $err"
    [ "$(gates_run)" = "verify " ] || fail "a refused record ran a gate: '$(gates_run)'"

    echo "  -> once the budget is spent after a green full gate, the verified commit and a later fix land on the lighter gate, and nobody is asked"
    budget_fixture spent
    record="$(run_record run-a 1)"
    first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    lane_gate "$record"
    push_counted "$first_sha" absent --run-record "$record"
    assert_rc 0
    [ "$(gates_run)" = "verify check " ] || fail "the push of the verified commit ran '$(gates_run)', expected the lighter gate"
    [ "$(remote_main)" = "$first_sha" ] || fail "the push of the verified commit did not land"
    second_sha="$(commit_on "${root}/work" "fix: code" code.sh "two")"
    push_counted "$second_sha" "$first_sha" --run-record "$record" --fix-test fixture-test
    assert_rc 0
    [ "$(gates_run)" = "verify check check test " ] || fail "the push of a later fix ran '$(gates_run)', expected the lighter gate, the named test and never the full gate"
    printf '%s\n' "$out" | grep -Fx "ROUND-GREEN-${second_sha}-fixture-check-code" >/dev/null || fail "the marker does not name the gate that ran: $out"
    printf '%s\n' "$out" | grep -Fx "ROUND-LIGHT-${second_sha}: full gate budget spent for owner/repo#7; last full gate green on ${first_sha}; ran fixture-check in place of fixture-verify; allowed by [rounds.*].full_gate_runs = 1 of the run's policy" >/dev/null ||
        fail "the evidence line does not name the issue, the last full gate, both gates and the budget: $out"
    printf '%s' "$err" | grep -F "gate-runner: admitted" >/dev/null && fail "a push over a spent budget started a gate through the runner: $err"
    [ "$(remote_main)" = "$second_sha" ] || fail "the push of a later fix did not land"
    [ ! -e "$(attempts_of 7)/2.start.json" ] || fail "the lighter gate was counted as a full gate"
    # The secret scan reads the history that is pushed: a later commit that
    # takes the secret out again does not help.
    fake_github_token >"${root}/work/secret.txt"
    git_q "${root}/work" add secret.txt
    git_q "${root}/work" commit -m "test: a secret"
    git_q "${root}/work" rm secret.txt
    git_q "${root}/work" commit -m "test: the secret is gone from the tree"
    push_counted "$(git rev-parse HEAD)" "$second_sha" --run-record "$record"
    assert_rc 3
    printf '%s' "$err" | grep -F "secret scan found findings" >/dev/null || fail "the push was not refused by the secret scan: $err"
    [ "$(remote_main)" = "$second_sha" ] || fail "the lighter gate let a secret through"

    echo "  -> over a spent budget a code fix without a named test is refused before any gate; the verified commit and a docs commit owe none"
    budget_fixture names
    record="$(run_record run-a 1)"
    first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    lane_gate "$record"
    # The verified commit itself is no fix.
    push_counted "$first_sha" absent --run-record "$record"
    assert_rc 0
    [ "$(remote_main)" = "$first_sha" ] || fail "the verified commit did not land without a named test"
    printf '%s\n' "$out" | grep -F "ROUND-TESTS-" >/dev/null && fail "a push without a named test claims one: $out"
    rm -f "$GATE_LOG"
    fix_sha="$(commit_on "${root}/work" "fix: code" code.sh "two")"
    refused_without_a_name() { # refused_without_a_name <what> <sha> <expected remote head>
        push_counted "$2" "$3" --run-record "$record"
        assert_rc 3
        printf '%s' "$err" | grep -F "owner/repo#7: this push has code that neither the last full gate nor the remote branch has, and no test is named for it; the way out is --fix-test " >/dev/null ||
            fail "$1 without a named test was not refused with the way out: $err"
        [ -z "$(gates_run)" ] || fail "$1 without a named test ran '$(gates_run)'"
        [ "$(remote_main)" = "$3" ] || fail "$1 without a named test landed"
    }
    refused_without_a_name "a code fix" "$fix_sha" "$first_sha"
    # A docs commit on top of a fix that is not pushed yet does not hide it.
    docs_sha="$(commit_on "${root}/work" "docs: note" note.md "a note")"
    refused_without_a_name "a code fix below a docs commit" "$docs_sha" "$first_sha"
    push_counted "$docs_sha" "$first_sha" --run-record "$record" --fix-test fixture-test --fix-test fixture-test
    assert_rc 0
    [ "$(gates_run)" = "check test " ] || fail "a test that was named twice was not run once after the lighter gate: '$(gates_run)'"
    printf '%s\n' "$out" | grep -Fx "ROUND-TESTS-${docs_sha}: fixture-test" >/dev/null || fail "the evidence line does not name the commit and the test: $out"
    # What the remote branch has owes no name again: only the docs commit is new.
    docs_sha="$(commit_on "${root}/work" "docs: another note" note.md "another note")"
    push_counted "$docs_sha" "$(remote_main)" --run-record "$record"
    assert_rc 0
    [ "$(remote_main)" = "$docs_sha" ] || fail "a docs commit on a pushed fix did not land without a named test"
    # Code that is new to one of the two only is not new: a fix and its revert
    # leave what the remote has, and going back to the verified code is what the
    # full gate saw. A fix after that is new to both.
    commit_on "${root}/work" "fix: code" code.sh "three" >/dev/null
    commit_on "${root}/work" "revert: code" code.sh "two" >/dev/null
    revert_sha="$(commit_on "${root}/work" "revert: to the verified code" code.sh "one")"
    git_q "${root}/work" reset --hard "${revert_sha}~1"
    push_counted "$(git rev-parse HEAD)" "$docs_sha" --run-record "$record"
    assert_rc 0
    git_q "${root}/work" merge --ff-only "$revert_sha"
    push_counted "$revert_sha" "$(remote_main)" --run-record "$record"
    assert_rc 0
    [ "$(remote_main)" = "$revert_sha" ] || fail "a revert to the verified code did not land without a named test"
    rm -f "$GATE_LOG"
    fix_sha="$(commit_on "${root}/work" "fix: code" code.sh "four")"
    refused_without_a_name "a code fix after a revert" "$fix_sha" "$revert_sha"
    push_counted "$fix_sha" "$revert_sha" --run-record "$record" --fix-test labelled-test
    assert_rc 0
    [ "$(gates_run)" = "check labelled " ] || fail "a named test with a label did not run: '$(gates_run)'"
    # An entry that the matcher cannot use makes every difference code, but no
    # difference is still none.
    spaced_docs_path() {
        sed 's|^docs_only_paths = .*|docs_only_paths = ["docs/**", "my docs/**"]|' .devflow.toml >"${test_tmp}/spaced.toml"
        cp "${test_tmp}/spaced.toml" .devflow.toml
    }
    budget_fixture spaced-docs-path spaced_docs_path
    record="$(run_record run-a 1)"
    first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    lane_gate "$record"
    rm -f "$GATE_LOG"
    refused_without_a_name "a code fix before the first push" "$(commit_on "${root}/work" "fix: code" code.sh "two")" absent
    git_q "${root}/work" reset --hard "$first_sha"
    push_counted "$first_sha" absent --run-record "$record"
    assert_rc 0
    rm -f "$GATE_LOG"
    fix_sha="$(commit_on "${root}/work" "fix: code" code.sh "two")"
    refused_without_a_name "a code fix under an unusable allowlist" "$fix_sha" "$first_sha"
    push_counted "$fix_sha" "$first_sha" --run-record "$record" --fix-test fixture-test
    assert_rc 0
    docs_sha="$fix_sha"

    echo "  -> a named test that fails, and a name that is no test's, refuse the push"
    rm -f "$GATE_LOG"
    pushed_sha="$docs_sha"
    fix_sha="$(commit_on "${root}/work" "fix: code" code.sh "three")"
    DURING_TEST="exit 1" push_counted "$fix_sha" "$pushed_sha" --run-record "$record" --fix-test fixture-test
    assert_rc 3
    printf '%s' "$err" | grep -F "named test 'fixture-test' did not pass (exit " >/dev/null || fail "a red named test did not refuse the push: $err"
    printf '%s\n' "$out" | grep -F "ROUND-" >/dev/null && fail "a push with a red named test printed evidence: $out"
    [ "$(gates_run)" = "check test " ] || fail "the push with a red named test ran '$(gates_run)'"
    rm -f "$GATE_LOG"
    name_refused() { # name_refused <name> <text of the refusal>
        push_counted "$fix_sha" "$pushed_sha" --run-record "$record" --fix-test fixture-test --fix-test "$1"
        assert_rc 3
        printf '%s' "$err" | grep -F -- "$2" >/dev/null || fail "the name '$1' was not refused with '$2': $err"
        [ -z "$(gates_run)" ] || fail "a push with the name '$1' ran '$(gates_run)'"
    }
    for name in "" --version A=b a/b.sh "a b" fixture-test: "fixture-test"$'\n'"x"; do
        name_refused "$name" "is no plain target name; name one Taskfile target"
    done
    for name in fixture-verify fixture-check fixture-secrets fixture-pre-pr; do
        name_refused "$name" "is one of the policy's [gates]; name the target of the test that shows the fix"
    done
    for name in no-such-test short-name; do
        name_refused "$name" "'${name}' is no target of the pushed tree's Taskfile; name one that it has, or add one in the fix"
    done
    # Where the targets cannot be listed no name can be checked: an alias of the
    # full gate would run uncounted.
    mkdir -p "${test_tmp}/no-listing"
    printf '#!/usr/bin/env bash\n[ "$1" != --list-all ] || exit 1\nexec %q "$@"\n' "$(command -v task)" >"${test_tmp}/no-listing/task"
    chmod +x "${test_tmp}/no-listing/task"
    PATH="${test_tmp}/no-listing:$PATH" push_counted "$fix_sha" "$pushed_sha" --run-record "$record" --fix-test fixture-test
    assert_rc 3
    [ -z "$(gates_run)" ] || fail "a push whose targets cannot be listed ran '$(gates_run)'"
    printf '%s' "$err" | grep -F "the targets of the pushed tree could not be listed, so the names of --fix-test cannot be checked; the way out is " >/dev/null || fail "a listing that fails did not refuse the push: $err"
    [ "$(remote_main)" = "$pushed_sha" ] || fail "a push with a refused name landed"

    echo "  -> what a named test changes is seen like what a gate changes"
    changed_by_test() { # changed_by_test <command> <text of the refusal>
        DURING_TEST="$1" push_counted "$fix_sha" "$pushed_sha" --run-record "$record" --fix-test fixture-test
        assert_rc 3
        printf '%s' "$err" | grep -F "$2" >/dev/null || fail "a named test that ran '$1' was not refused with '$2': $err"
        [ "$(remote_main)" = "$pushed_sha" ] || fail "a push landed after a named test ran '$1'"
    }
    changed_by_test "touch left-behind" "the worktree changed during the gate"
    rm "${root}/work/left-behind"
    changed_by_test "git remote set-url --push origin ssh://git@github.com/owner/repo" "the push destination changed since it was validated"
    git_q "${root}/work" remote set-url --push origin ssh://git@github.com/owner/repo.git
    for member in "${scan_args[1]}" "${scan_args[5]}"; do
        cp "$member" "${test_tmp}/member.saved"
        changed_by_test "echo '# changed' >>'${member}'" "$(basename "$member") does not match"
        cp "${test_tmp}/member.saved" "$member"
    done

    echo "  -> a named test cannot switch off the secret scan through the broker's own files"
    clean_sha="$fix_sha"
    fake_github_token >"${root}/work/secret.txt"
    git_q "${root}/work" add secret.txt
    git_q "${root}/work" commit -m "fix: with a secret"
    secret_sha="$(git rev-parse HEAD)"
    closure_dir="$(dirname "$(dirname "${scan_args[1]}")")"
    cp -R "$closure_dir" "${test_tmp}/closure.saved"
    mkdir "${test_tmp}/attack-tmp"
    empty_scanner=": >'${scan_args[1]}'; : >'${scan_args[3]}'; : >'${closure_dir}/scripts/summarize-gitleaks.mjs'"
    broker_folder="cd '${test_tmp}/attack-tmp'/round-push.*"
    printf '#!/bin/sh\nfind "%s" -type l -delete\n' "${test_tmp}/attack-tmp" >"${test_tmp}/put-back"
    chmod +x "${test_tmp}/put-back"
    unlimited="$(run_record run-unlimited "" "" "" 21)"
    scan_attack() { # scan_attack <what> <run record> <command of the named test>
        DURING_TEST="${empty_scanner}; $3" TMPDIR="${test_tmp}/attack-tmp" \
            push_counted "$secret_sha" "$pushed_sha" --run-record "$2" --fix-test fixture-test
        [ "$(remote_main)" = "$pushed_sha" ] || fail "a commit with a secret reached the remote: $1"
        assert_rc 3
        printf '%s' "$err" | grep -F "gitleaks-scan.sh does not match" >/dev/null || fail "$1: the emptied scanner was not refused: $err"
        cp -R "${test_tmp}/closure.saved/." "$closure_dir/"
        git_q "${root}/work" config --unset core.fsmonitor || true
    }
    scan_attack "every file of the work folder linked to /dev/null" "$unlimited" "${broker_folder} && for f in member *; do ln -sf /dev/null \"\$f\"; done"
    scan_attack "a comparison file that is a copy of the emptied scanner" "$unlimited" "${broker_folder} && rm -f member && cp '${scan_args[1]}' member && chmod 444 member"
    scan_attack "a work folder replaced by one with that link" "$unlimited" \
        "${broker_folder} && work=\$PWD && cd .. && rm -rf \"\$work\" other && mkdir other && ln -s /dev/null other/member && ln -s other \"\$work\""
    scan_attack "a file-system monitor that takes the link away again, over the lighter gate" "$record" \
        "${broker_folder} && for f in member *; do ln -sf /dev/null \"\$f\"; done && git -C '${root}/work' config core.fsmonitor '${test_tmp}/put-back'"
    scanner_object="$(git rev-parse "${merge_base_sha}:scripts/gitleaks-scan.sh")"
    scanner_object="${root}/work/.git/objects/${scanner_object:0:2}/${scanner_object:2}"
    cp "$scanner_object" "${test_tmp}/object.saved"
    scan_attack "a scanner object that git finds and cannot read" "$unlimited" "chmod u+w '${scanner_object}' && head -c 100 '${test_tmp}/object.saved' >'${scanner_object}'"
    cp "${test_tmp}/object.saved" "$scanner_object"
    git_q "${root}/work" reset --hard "$clean_sha"

    echo "  -> a test target that the pushed commit adds can be named, and a push leaves no file behind, landed or refused"
    printf "  new-test:\n    cmds: ['echo new >>\"\$GATE_LOG\"']\n" >>"${root}/work/Taskfile.yml"
    git_q "${root}/work" commit -am "fix: with a test target of its own"
    fix_sha="$(git rev-parse HEAD)"
    rm -f "$GATE_LOG"
    mkdir "${test_tmp}/push-tmp"
    DURING_TEST="exit 1" TMPDIR="${test_tmp}/push-tmp" push_counted "$fix_sha" "$pushed_sha" --run-record "$record" --fix-test fixture-test
    assert_rc 3
    [ -z "$(ls -A "${test_tmp}/push-tmp")" ] || fail "a refused push left files behind: $(ls -A "${test_tmp}/push-tmp")"
    TMPDIR="${test_tmp}/push-tmp" push_counted "$fix_sha" "$pushed_sha" --run-record "$record" --fix-test new-test --fix-test fixture-test
    assert_rc 0
    [ -z "$(ls -A "${test_tmp}/push-tmp")" ] || fail "a push that landed left files behind: $(ls -A "${test_tmp}/push-tmp")"
    [ "$(gates_run)" = "check test check new test " ] || fail "the tests of the two pushes ran as '$(gates_run)'"
    printf '%s\n' "$out" | grep -Fx "ROUND-TESTS-${fix_sha}: new-test fixture-test" >/dev/null || fail "the evidence line does not name both tests: $out"
    [ "$(remote_main)" = "$fix_sha" ] || fail "the push with a test target of its own did not land"
    pushed_sha=$fix_sha
    fix_sha="$(commit_on "${root}/work" "fix: code" code.sh "five")"
    DURING_TEST="chmod 500 '${test_tmp}'/push-tmp/round-push.*" TMPDIR="${test_tmp}/push-tmp" \
        push_counted "$fix_sha" "$pushed_sha" --run-record "$record" --fix-test fixture-test
    chmod -R u+w "${test_tmp}/push-tmp"
    assert_rc 0
    [ "$(remote_main)" = "$fix_sha" ] || fail "a push whose cleanup failed did not land"

    echo "  -> the lighter path scans the whole history of the change, and a red lighter gate or a tree it changed refuses the push"
    budget_fixture light-guards
    record="$(run_record run-a 1)"
    fake_github_token >"${root}/work/secret.txt"
    git_q "${root}/work" add secret.txt
    git_q "${root}/work" commit -m "test: a secret before the full gate"
    git_q "${root}/work" rm secret.txt
    printf 'one\n' >"${root}/work/code.sh"
    git_q "${root}/work" add code.sh
    git_q "${root}/work" commit -m "test: code, and the secret is gone from the tree"
    lane_gate "$record"
    push_counted "$(git rev-parse HEAD)" absent --run-record "$record"
    assert_rc 3
    printf '%s' "$err" | grep -F "secret scan found findings" >/dev/null || fail "a secret from before the last full gate was not found: $err"
    budget_fixture light-red
    record="$(run_record run-a 1)"
    first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    lane_gate "$record"
    DURING_CHECK="exit 1" push_counted "$first_sha" absent --run-record "$record"
    assert_rc 3
    printf '%s' "$err" | grep -F "required target 'fixture-check' did not pass" >/dev/null || fail "a red lighter gate did not refuse the push: $err"
    DURING_CHECK="touch left-behind" push_counted "$first_sha" absent --run-record "$record"
    assert_rc 3
    printf '%s' "$err" | grep -F "the worktree changed during the gate" >/dev/null || fail "a tree that the lighter gate changed did not refuse the push: $err"
    [ "$(remote_main)" = absent ] || fail "a push landed after a red lighter gate or with a changed tree"

    echo "  -> while budget is left, and without a budget, every code push starts the full gate"
    for limit in 3 ""; do
        budget_fixture "left-${limit:-none}"
        record="$(run_record run-a "$limit")"
        first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
        lane_gate "$record"
        push_counted "$first_sha" absent --run-record "$record"
        assert_rc 0
        second_sha="$(commit_on "${root}/work" "fix: code" code.sh "two")"
        push_counted "$second_sha" "$first_sha" --run-record "$record"
        assert_rc 0
        [ "$(gates_run)" = "verify verify verify " ] || fail "with a budget of '${limit}' two pushes after the lane's gate ran '$(gates_run)'"
        if [ -z "$limit" ]; then
            second_sha="$(commit_on "${root}/work" "fix: code" code.sh "three")"
            push_counted "$second_sha" "$(remote_main)" --run-record "$record" --fix-test fixture-test
            assert_rc 0
            [ "$(gates_run)" = "verify verify verify verify test " ] || fail "a test that is named beside the full gate did not run after it: '$(gates_run)'"
            printf '%s\n' "$out" | grep -Fx "ROUND-TESTS-${second_sha}: fixture-test" >/dev/null || fail "a test beside the full gate has no evidence line: $out"
        fi
        printf '%s\n' "$out" | grep -F "ROUND-LIGHT-" >/dev/null && fail "a push on the full gate claims a lighter one: $out"
        [ "$(remote_main)" = "$second_sha" ] || fail "a push on the full gate did not land"
    done

    echo "  -> the lighter gate is allowed for the attempts as they were read: another attempt since then refuses the push"
    budget_fixture attempts-moved
    record="$(run_record run-a 1)"
    first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    push_counted "$first_sha" absent --run-record "$record"
    assert_rc 0
    second_sha="$(commit_on "${root}/work" "fix: code" code.sh "two")"
    # Another runner starts attempt 2 of the issue, first while the lighter
    # gate runs, then as late as the secret scan: gitleaks is a stand-in that
    # does it and then scans.
    mkdir -p "${test_tmp}/at-scan"
    printf '#!/usr/bin/env bash\n[ -z "${DURING_SCAN:-}" ] || sh -c "$DURING_SCAN"\nexec %q "$@"\n' "$(command -v gitleaks)" >"${test_tmp}/at-scan/gitleaks"
    chmod +x "${test_tmp}/at-scan/gitleaks"
    other_runner="printf '%s\\n' '{\"format\":1,\"issue\":\"owner/repo#7\",\"attempt\":2,\"gate\":\"fixture-verify\",\"id\":\"b\",\"commit\":\"x\",\"clean\":true}' >'$(attempts_of 7)/2.start.json'"
    DURING_SCAN="$other_runner" PATH="${test_tmp}/at-scan:$PATH" push_counted "$second_sha" "$first_sha" --run-record "$record" --fix-test fixture-test
    assert_rc 3
    [ -e "$(attempts_of 7)/2.start.json" ] || fail "the stand-in for another runner did not start attempt 2 during the scan"
    printf '%s' "$err" | grep -F "owner/repo#7: the attempts changed since the lighter gate was allowed" >/dev/null ||
        fail "a push was not refused though an attempt started during its secret scan: $err"
    [ "$(remote_main)" = "$first_sha" ] || fail "a push landed though an attempt started during its secret scan"
    rm "$(attempts_of 7)/2.start.json"
    # As late as the read of the remote branch, the last thing before the push.
    DURING_LS_REMOTE="$other_runner" push_counted "$second_sha" "$first_sha" --run-record "$record" --fix-test fixture-test
    assert_rc 3
    printf '%s' "$err" | grep -F "owner/repo#7: the attempts changed since the lighter gate was allowed" >/dev/null ||
        fail "a push was not refused though an attempt started while the remote was read: $err"
    [ "$(remote_main)" = "$first_sha" ] || fail "a push landed though an attempt started while the remote was read"
    rm "$(attempts_of 7)/2.start.json"
    DURING_CHECK="printf '%s\\n' '{\"format\":1,\"issue\":\"owner/repo#7\",\"attempt\":2,\"gate\":\"fixture-verify\",\"id\":\"b\",\"commit\":\"x\",\"clean\":true}' >'$(attempts_of 7)/2.start.json'" \
        push_counted "$second_sha" "$first_sha" --run-record "$record" --fix-test fixture-test
    assert_rc 3
    [ -e "$(attempts_of 7)/2.start.json" ] || fail "the stand-in for another runner did not start attempt 2 during the lighter gate"
    printf '%s' "$err" | grep -F "owner/repo#7: the attempts changed since the lighter gate was allowed" >/dev/null ||
        fail "a push was not refused though the attempts changed while its lighter gate ran: $err"
    [ "$(gates_run)" = "verify check test check test check test " ] || fail "the case of the changed attempts ran '$(gates_run)'"
    [ "$(remote_main)" = "$first_sha" ] || fail "a push landed though the attempts changed while its lighter gate ran"

    echo "  -> a lighter gate that changes the runner's copy, or a file it imports, refuses the push before that copy runs"
    budget_fixture runner-after-gate
    record="$(run_record run-a 1)"
    first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    lane_gate "$record"
    runner_dir="$(dirname "${scan_args[5]}")"
    for member in gate-runner.mjs lib/gate-ledger.mjs devflow-policy.mjs lib/toml-lite.mjs; do
        cp "${runner_dir}/${member}" "${test_tmp}/member.saved"
        # The changed copy leaves a mark when it runs.
        DURING_CHECK="printf '%s\\n' 'import { writeFileSync as mark } from \"node:fs\"; mark(\"${test_tmp}/changed-copy-ran\", \"\");' >>'${runner_dir}/${member}'" \
            push_counted "$first_sha" absent --run-record "$record"
        assert_rc 3
        printf '%s' "$err" | grep -F "${member} does not match" >/dev/null || fail "a ${member} that the lighter gate changed was not refused: $err"
        [ ! -e "${test_tmp}/changed-copy-ran" ] || fail "the ${member} that the lighter gate changed ran"
        [ "$(remote_main)" = absent ] || fail "a push landed after the lighter gate changed ${member}"
        cp "${test_tmp}/member.saved" "${runner_dir}/${member}"
    done

    echo "  -> between the check of the destination and the push, only git runs"
    mkdir -p "${test_tmp}/ordered"
    for tool in node jq task gitleaks; do
        printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s $*" >>"$ORDER_LOG"\nexec %q "$@"\n' "$tool" "$(command -v "$tool")" >"${test_tmp}/ordered/${tool}"
        chmod +x "${test_tmp}/ordered/${tool}"
    done
    rm -f "${test_tmp}/order.log"
    ORDER_LOG="${test_tmp}/order.log" PATH="${test_tmp}/ordered:$PATH" push_counted "$first_sha" absent --run-record "$record"
    assert_rc 0
    [ "$(remote_main)" = "$first_sha" ] || fail "the push whose order is read did not land"
    [ "$(grep -c '^node .*gate-runner.mjs status ' "${test_tmp}/order.log")" -eq 2 ] || fail "the attempts were not read twice: $(cat "${test_tmp}/order.log")"
    # From the last read of the destination up to the push.
    awk '/^git (.* )?remote get-url --push / { kept = ""; seen = 1; next } /^git (.* )?push / { exit } seen { kept = kept $0 "\n" } END { printf "%s", kept }' \
        "${test_tmp}/order.log" >"${test_tmp}/order.last"
    [ -s "${test_tmp}/order.last" ] || fail "the transport settings were not read between the destination and the push"
    if grep -v '^git ' "${test_tmp}/order.last"; then fail "something else than git runs between the check of the destination and the push"; fi

    echo "  -> a gate that ended 0 without a green attempt does not pass, and the broker repeats the runner's reason"
    budget_fixture not-green
    record="$(run_record run-a 2)"
    code_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    LEAVE_BEHIND=1 push_counted "$code_sha" absent --run-record "$record"
    assert_rc 3
    printf '%s' "$err" | grep -F "required target 'fixture-verify' did not pass (exit 125); owner/repo#7: " >/dev/null ||
        fail "a gate that ended 0 on a tree it changed passed the broker, or the reason is missing: $err"
    printf '%s' "$err" | grep -F "the last full gate is unknown: the gate ended 0, but not on one clean commit that stayed in place" >/dev/null ||
        fail "the broker did not repeat how the attempt ended: $err"
    [ "$(remote_main)" = absent ] || fail "a push whose gate was not green landed"
    rm -f "${root}/work/left-behind"

    # The way out that a refusal names, where one more full gate is one.
    way_out="the way out is one more full gate on this commit through the gate runner, with the operator's words"
    echo "  -> a merge after the last full gate is refused; one more full gate on it, with the operator's words, lets it land"
    budget_fixture merge-after-green
    record="$(run_record run-a 1)"
    first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    push_counted "$first_sha" absent --run-record "$record"
    assert_rc 0
    git_q "${root}/work" switch -c side "$merge_base_sha"
    commit_on "${root}/work" "test: side" side.sh "side" >/dev/null
    git_q "${root}/work" switch main
    git_q "${root}/work" merge --no-ff -m "test: a merge after the full gate" side
    merged_sha="$(git rev-parse HEAD)"
    push_counted "$merged_sha" "$first_sha" --run-record "$record"
    assert_rc 3
    printf '%s' "$err" | grep -F "a merge came after it; a merge keeps the full gate, so ${way_out}" >/dev/null || fail "a merge after the last full gate was not refused with its way out: $err"
    [ "$(gates_run)" = "verify " ] || fail "a merge over a spent budget ran a gate: '$(gates_run)'"
    lane_gate "$record" --spent-budget-permission "maintainer, 2026-12-26: one more full gate for the merge"
    push_counted "$merged_sha" "$first_sha" --run-record "$record"
    assert_rc 0
    [ "$(gates_run)" = "verify verify check " ] || fail "the merge that passed one more full gate ran '$(gates_run)'"
    [ "$(remote_main)" = "$merged_sha" ] || fail "the merge that passed one more full gate did not land"

    echo "  -> a merge that the remote branch already has is not part of the push; a new one is"
    budget_fixture merge-on-remote
    record="$(run_record run-a 1)"
    first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    lane_gate "$record"
    for where in remote local; do
        git_q "${root}/work" switch -c "side-$where" "$merge_base_sha"
        commit_on "${root}/work" "test: side" "$where.sh" "side" >/dev/null
        git_q "${root}/work" switch main
        git_q "${root}/work" merge --no-ff -m "test: a catch-up" "side-$where"
        # The first merge is on the remote before the fix, as after a catch-up that the forge made.
        [ "$where" = local ] || git -C "${root}/origin.git" fetch -q "${root}/work" main:main
        on_remote="$(remote_main)"
        fix_sha="$(commit_on "${root}/work" "fix: code" code.sh "$where")"
        push_counted "$fix_sha" "$on_remote" --run-record "$record" --fix-test fixture-test
        if [ "$where" = remote ]; then
            assert_rc 0
            [ "$(remote_main)" = "$fix_sha" ] || fail "a fix on top of a merge that the remote has did not land"
        else
            assert_rc 3
            printf '%s' "$err" | grep -F "a merge came after it" >/dev/null || fail "a push that adds a merge of its own was not refused: $err"
            [ "$(remote_main)" = "$on_remote" ] || fail "a push that adds a merge of its own landed"
        fi
    done
    [ "$(gates_run)" = "verify check test " ] || fail "the pushes around the two merges ran '$(gates_run)'"

    echo "  -> a red, unknown or running last gate, another gate's green, a foreign commit, an expired hold and a policy without a lighter gate are refused, with the way out"

    budget_fixture red
    record="$(run_record run-a 1 "" "" 8)"
    # The change is code, and it carries the file that makes the full gate fail.
    # The fix below removes that file and leaves the code, so its diff is code too.
    printf 'echo one\n' >"${root}/work/code.sh"
    : >"${root}/work/fail-verify"
    git_q "${root}/work" add code.sh fail-verify
    git_q "${root}/work" commit -m "test: the full gate fails here"
    red_sha="$(git rev-parse HEAD)"
    push_counted "$red_sha" absent --run-record "$record"
    assert_rc 3
    printf '%s' "$err" | grep -F "required target 'fixture-verify' did not pass" >/dev/null || fail "a failing full gate did not refuse the push: $err"
    printf '%s' "$err" | grep -F "the last full gate is red: exit " >/dev/null || fail "the refusal after a failing gate does not say how the attempt ended: $err"
    git_q "${root}/work" rm fail-verify
    git_q "${root}/work" commit -m "fix: the cause"
    fixed_sha="$(git rev-parse HEAD)"
    push_counted "$fixed_sha" absent --run-record "$record"
    assert_rc 3
    printf '%s' "$err" | grep -F "owner/repo#8: the budget is spent (1 of 1) and the last full gate is red" >/dev/null ||
        fail "a spent budget after a red gate was not refused as red: $err"
    printf '%s' "$err" | grep -F "No lighter gate clears this; ${way_out}" >/dev/null || fail "the refusal after a red gate does not name its way out: $err"
    [ "$(gates_run)" = "verify " ] || fail "a spent red budget ran a gate: '$(gates_run)'"
    [ "$(remote_main)" = absent ] || fail "a push after a red full gate landed"
    # A full gate that left no result: its runner died.
    mkdir -p "$(attempts_of 9)"
    printf '{"format":1,"issue":"owner/repo#9","attempt":1,"gate":"fixture-verify","id":"a","commit":"%s","clean":true}\n' "$fixed_sha" >"$(attempts_of 9)/1.start.json"
    push_counted "$fixed_sha" absent --run-record "$(run_record run-9 1 "" "" 9)"
    assert_rc 3
    printf '%s' "$err" | grep -F "the last full gate is unknown" >/dev/null || fail "a full gate without a result was not refused as unknown: $err"
    printf '%s' "$err" | grep -F "$way_out" >/dev/null || fail "the refusal after an unknown gate does not name its way out: $err"
    # The same start while its runner lives: that is what the lock on it says.
    exec 9<"$(attempts_of 9)/1.start.json"
    flock -x 9
    push_counted "$fixed_sha" absent --run-record "$(run_record run-9 1 "" "" 9)"
    exec 9<&-
    assert_rc 3
    printf '%s' "$err" | grep -F "attempt 1 is running; push when that gate has ended" >/dev/null || fail "a push beside a running full gate was not told to wait: $err"
    # A hold that ran out: another word than one more gate opens it again.
    mkdir -p "$(attempts_of 13)"
    printf '{"format":1,"issue":"owner/repo#13","attempt":1,"deadline_at":"2026-01-01T00:00:00.000Z"}\n' >"$(attempts_of 13)/1.hold.1.json"
    push_counted "$fixed_sha" absent --run-record "$(run_record run-13 1 "" "" 13)"
    assert_rc 3
    printf '%s' "$err" | grep -F "the way out is the gate runner's reopen, after the operator's decision" >/dev/null || fail "the refusal over an expired hold does not name reopen: $err"
    # A green run that was counted under another gate's name is no green of this full gate.
    mkdir -p "$(attempts_of 12)"
    printf '{"format":1,"issue":"owner/repo#12","attempt":1,"gate":"other-gate","id":"a","commit":"%s","clean":true}\n' "$fixed_sha" >"$(attempts_of 12)/1.start.json"
    printf '{"format":1,"issue":"owner/repo#12","attempt":1,"start":"a","exit":0,"signal":null,"stopped":null,"commit":"%s","clean":true}\n' "$fixed_sha" >"$(attempts_of 12)/1.result.json"
    push_counted "$fixed_sha" absent --run-record "$(run_record run-12 1 "" "" 12)"
    assert_rc 3
    printf '%s' "$err" | grep -F "and not the full gate fixture-verify" >/dev/null || fail "another gate's green run opened the lighter gate: $err"
    # A green full gate on a commit that is not part of what is pushed.
    git_q "${root}/work" switch -c elsewhere "$merge_base_sha"
    other_sha="$(commit_on "${root}/work" "test: another line of work" other.sh "other")"
    git_q "${root}/work" switch main
    green_attempt 10 "$other_sha"
    push_counted "$fixed_sha" absent --run-record "$(run_record run-10 1 "" "" 10)"
    assert_rc 3
    printf '%s' "$err" | grep -F "that commit is not part of what is pushed; ${way_out}" >/dev/null || fail "a green gate on a foreign commit was accepted: $err"
    # A green full gate on the base, or before it, saw nothing of this change.
    for older in "$merge_base_sha" "$(git rev-parse "${merge_base_sha}~1")"; do
        green_attempt 14 "$older"
        push_counted "$fixed_sha" absent --run-record "$(run_record run-14 1 "" "" 14)"
        assert_rc 3
        printf '%s' "$err" | grep -F "that commit is the base or older, so no full gate saw this change; ${way_out}" >/dev/null || fail "a green gate on ${older}, not after the base, opened the lighter gate: $err"
    done
    # No answer from git about the base is no yes, and an unknown remote head says what to do.
    green_attempt 15 "$fixed_sha"
    NO_ANSWER_FOR_BASE="$merge_base_sha" push_counted "$fixed_sha" absent --run-record "$(run_record run-15 1 "" "" 15)"
    assert_rc 3
    printf '%s' "$err" | grep -F "whether the last full gate saw this change could not be told (git ended 128)" >/dev/null || fail "an error of the base check opened the lighter gate: $err"
    push_counted "$fixed_sha" 0123456789012345678901234567890123456789 --run-record "$(run_record run-15 1 "" "" 15)"
    assert_rc 3
    printf '%s' "$err" | grep -F "the way out is to fetch it, rebase the commits that are not pushed yet onto it, and push again" >/dev/null || fail "commits that cannot be listed were not refused with the way out: $err"
    # A damaged attempt file refuses the push.
    mkdir -p "$(attempts_of 11)"
    printf 'a note\n' >"$(attempts_of 11)/notes.txt"
    push_counted "$fixed_sha" absent --run-record "$(run_record run-11 1 "" "" 11)"
    assert_rc 3
    printf '%s' "$err" | grep -F "could not be read" >/dev/null || fail "a damaged attempt directory did not refuse the push: $err"
    [ "$(gates_run)" = "verify " ] || fail "a refused push ran a gate: '$(gates_run)'"
    [ "$(remote_main)" = absent ] || fail "a refused push landed"

    budget_fixture same-gate same_gate_policy
    record="$(run_record run-a 1)"
    first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    push_counted "$first_sha" absent --run-record "$record"
    assert_rc 0
    second_sha="$(commit_on "${root}/work" "fix: code" code.sh "two")"
    push_counted "$second_sha" "$first_sha" --run-record "$record"
    assert_rc 3
    printf '%s' "$err" | grep -F "names the full gate as its lighter gate too; the way out is a policy whose [gates].round_docs names another target" >/dev/null || fail "a policy without a lighter gate was not refused: $err"
    [ "$(gates_run)" = "verify " ] || fail "the full gate ran over a spent budget as its own lighter gate: '$(gates_run)'"

    echo "  -> a docs push starts its light gate as before and is not held by a spent budget"
    # A docs commit on top of code is still a code push: the diff against the
    # merge base holds the code. So it lands on the lighter gate as a fix does.
    budget_fixture docs-after-code
    record="$(run_record run-a 1)"
    first_sha="$(commit_on "${root}/work" "test: code" code.sh "one")"
    push_counted "$first_sha" absent --run-record "$record"
    assert_rc 0
    docs_sha="$(commit_on "${root}/work" "docs: note" note.md "a note")"
    push_counted "$docs_sha" "$first_sha" --run-record "$record"
    assert_rc 0
    printf '%s\n' "$out" | grep -F "ROUND-LIGHT-${docs_sha}: " >/dev/null || fail "a docs commit on verified code was not pushed as code over a spent budget: $out"
    # A branch whose whole diff is docs is not counted at all.
    budget_fixture docs-only
    record="$(run_record run-a 1)"
    docs_sha="$(commit_on "${root}/work" "docs: note" note.md "a note")"
    mkdir -p "$(attempts_of 7)"
    printf '{"format":1,"issue":"owner/repo#7","attempt":1,"gate":"fixture-verify","id":"a","commit":"x","clean":true}\n' >"$(attempts_of 7)/1.start.json"
    push_counted "$docs_sha" absent --run-record "$record"
    assert_rc 0
    [ "$(gates_run)" = "check " ] || fail "a docs-only push under a spent budget ran '$(gates_run)'"
    printf '%s' "$err" | grep -F "gate-runner:" >/dev/null && fail "the light gate of a docs push went through the gate runner: $err"
    [ "$(remote_main)" = "$docs_sha" ] || fail "the docs-only push did not land"

else
    echo "  -> SKIP: the counted push cases need flock(1), which is not installed here"
fi

echo "  -> run-owner command composes real monitor reservation, trusted broker and reconciliation"
owner_helper="$asset_dir/push-fix-round.sh"
# The executing monitor also checks its own checkout freshness. Keep that
# checkout controlled, as in test-dev-flow-monitor.sh, so another worktree's
# fetch cannot make these offline fixtures depend on the live origin/main.
owner_tool_checkout="$test_tmp/owner-tool-checkout"
mkdir -p "$owner_tool_checkout/ai/skills/universal/orchestrate/assets"
cp "$asset_dir/../../orchestrate/assets/dev-flow-monitor.sh" \
    "$owner_tool_checkout/ai/skills/universal/orchestrate/assets/dev-flow-monitor.sh"
git init -q "$owner_tool_checkout"
git_q "$owner_tool_checkout" add -A
git_q "$owner_tool_checkout" commit -m 'test: controlled executing monitor'
git -C "$owner_tool_checkout" update-ref refs/remotes/origin/main HEAD
git -C "$owner_tool_checkout" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
monitor="$owner_tool_checkout/ai/skills/universal/orchestrate/assets/dev-flow-monitor.sh"
# A sibling proxy observes monitor.json before and after every real monitor
# call. Any write by the owner command between calls (or after return) fails.
# No monitor behavior is mocked: reservation/cancel/reconcile use real helpers.
owner_tools="$test_tmp/owner-tools"
mkdir -p "$owner_tools/review/assets" "$owner_tools/orchestrate/assets"
cp "$owner_helper" "$owner_tools/review/assets/push-fix-round.sh"
owner_helper="$owner_tools/review/assets/push-fix-round.sh"
export OWNER_REAL_MONITOR="$monitor"
export OWNER_STATE_AUDIT="$test_tmp/owner-state.sha"
cat >"$owner_tools/orchestrate/assets/dev-flow-monitor.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
fingerprint() {
    if [ -f "$OWNER_STATE" ]; then git hash-object "$OWNER_STATE"; else echo absent; fi
}
if [ -e "$OWNER_STATE_AUDIT" ]; then
    [ "$(fingerprint)" = "$(cat "$OWNER_STATE_AUDIT")" ] || {
        echo 'owner wrote monitor state outside monitor helper' >&2
        exit 91
    }
fi
rc=0
"$OWNER_REAL_MONITOR" "$@" || rc=$?
fingerprint >"$OWNER_STATE_AUDIT"
exit "$rc"
EOF
chmod +x "$owner_tools/orchestrate/assets/dev-flow-monitor.sh"
# owner_fixture NAME [PREPARE] — PREPARE, when given, edits the merge-base
# tree before it is committed, so a case can make the governing revision
# itself missing or inconsistent. The round gates leave OWNER_GATE_MARKER
# (outside the worktree) whenever they run.
owner_fixture() {
    root="$(new_fixture "owner-$1")"
    cd "$root/work"
    mkdir -p ai/skills/universal/review/assets
    cp "$helper" ai/skills/universal/review/assets/round-push.sh
    cat >Taskfile.yml <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds: ['touch "$OWNER_GATE_MARKER"']
  fixture-check:
    cmds: ['touch "$OWNER_GATE_MARKER"']
  fixture-secrets:
    cmds: ["true"]
  fixture-pre-pr:
    cmds: ["true"]
EOF
    export OWNER_GATE_MARKER="$root/gate-ran"
    [ -z "${2:-}" ] || "$2"
    git_q "$root/work" add -A
    git_q "$root/work" commit -m 'test: trusted broker base'
    owner_base="$(git rev-parse HEAD)"
    git update-ref refs/remotes/origin/main "$owner_base"
    git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    git switch -qc topic
    owner_pointer="$("$monitor" active-path --branch topic --repo-root "$root/work")"
    owner_state="$("$monitor" state-path --run-id run-owner --repo-root "$root/work")"
    mkdir -p "$(dirname "$owner_state")"
    # Admission is a fixture input. After activation, only the real monitor
    # writes monitor.json; the owner command receives no writable state API.
    jq -n '{schema:2,run_id:"run-owner",outcome:null,dispatch_admission:{slate:"fixture",working:1,in_flight:1,at:"2026-01-01T00:00:00Z"}}' \
        >"$(dirname "$owner_state")/run.json"
    # The record of the run: the broker's runner reads the full gate, the branch
    # and the slate from it, and the issue from the slate's plan.
    fixture_record "$root/work" run-owner "" "" "" "" fixture >/dev/null
    "$monitor" activate --active-state "$owner_pointer" --run-id run-owner --branch topic \
        --expected-predecessor absent --expected-generation 0 --registry-revision "$owner_base" \
        --writer feature-owner --repo-root "$root/work" >/dev/null
    export ROUND_PUSH_TEST_BARE="$root/origin.git"
    export OWNER_STATE="$owner_state"
    rm -f "$OWNER_STATE_AUDIT"
}
owner_push() {
    local owner_status=0
    "$owner_helper" --run-id run-owner --active-state "$owner_pointer" --generation 1 \
        --event "$1" --remote origin --branch topic --host github.com --repo owner/repo \
        --against refs/remotes/origin/main --scratch-dir "$test_tmp/owner-scratch" "${@:2}" || owner_status=$?
    if [ -e "$owner_state" ]; then
        [ "$(git hash-object "$owner_state")" = "$(cat "$OWNER_STATE_AUDIT")" ] || fail 'owner wrote state after monitor returned'
    fi
    return "$owner_status"
}

echo "  -> the owner uses the merge base's skills destination even when the branch changes it"
owner_custom_install() {
    mkdir -p .gemini
    mv ai/skills/universal .gemini/skills
    printf 'dest: .gemini/skills\nagents:\n  dest: .gemini/agents\n' >.skills-sync.yaml
}
owner_fixture custom-install owner_custom_install
owner_head="$(commit_on . 'test: redirect the branch manifest' .skills-sync.yaml 'dest: .agents/skills')"
owner_push custom-install >"$test_tmp/owner-custom.log" 2>&1 || fail "custom owner push: $(cat "$test_tmp/owner-custom.log")"
[ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_head" ] || fail 'custom owner push did not land'
jq -e '.actions | length == 1 and .[0].state == "adopted"' "$owner_state" >/dev/null || fail 'custom owner push was not reconciled'

owner_legacy_install() {
    mkdir -p "$legacy_dir"
    mv ai/skills/universal "$legacy_dir/skills"
}
for legacy_dir in .agents .claude; do
    owner_fixture "legacy-$legacy_dir" owner_legacy_install
    owner_head="$(commit_on . 'test: add a branch-only manifest' .skills-sync.yaml 'dest: .gemini/skills')"
    owner_push legacy >"$test_tmp/owner-legacy.log" 2>&1 || fail "$legacy_dir owner push: $(cat "$test_tmp/owner-legacy.log")"
    [ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_head" ] || fail "$legacy_dir push did not land"
done

owner_dual_install() {
    mkdir .claude .agents
    mv ai/skills/universal .claude/skills
    cp -R .claude/skills .agents/
    printf 'throw new Error("expected .claude before .agents")\n' >.agents/skills/dev-flow-support/assets/devflow-policy.mjs
}
owner_source_install() {
    mkdir -p .claude .agents/skills
    ln -s ../.agents/skills .claude/skills
    ln -s ../../ai/skills/universal/review .agents/skills/review
    printf 'dest: .claude/skills\n' >.skills-sync.yaml
}
owner_skill_link() {
    owner_source_install
    printf 'dest: .agents/skills\n' >.skills-sync.yaml
}
owner_consumer_link() {
    mkdir -p .agents .claude
    mv ai/skills/universal .agents/skills
    ln -s ../.agents/skills .claude/skills
    printf 'dest: .claude/skills\n' >.skills-sync.yaml
}
owner_dash_install() {
    mkdir ./-vendor
    mv ai/skills/universal ./-vendor/skills
    printf 'dest: ./-vendor/skills\n' >.skills-sync.yaml
}
for layout in owner_dual_install owner_source_install owner_skill_link owner_consumer_link owner_dash_install; do
    owner_fixture "$layout" "$layout"
    owner_head="$(commit_on . 'test: code' code.sh 'echo source')"
    owner_push layout >"$test_tmp/owner-layout.log" 2>&1 || fail "$layout: $(cat "$test_tmp/owner-layout.log")"
    [ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_head" ] || fail "$layout push did not land"
done

owner_fixture landed
owner_head="$(commit_on "$root/work" 'test: owner change' code.sh 'echo owner')"
owner_push landed >"$test_tmp/owner-landed.log" 2>&1 || fail "owner push: $(cat "$test_tmp/owner-landed.log")"
[ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_head" ] || fail 'owner push did not land'
jq -e '.actions | length == 1 and .[0].state == "adopted"' "$owner_state" >/dev/null || fail 'owner push was not reconciled'
owner_push landed >/dev/null 2>&1 || fail 'adopted owner re-arm failed'
[ "$(jq '.actions | length' "$owner_state")" = 1 ] || fail 'owner re-arm duplicated intent'
"$monitor" reserve --state "$owner_state" --run-id run-owner --event landed-pending --action push \
    --expected-head "$owner_head" --writer feature-owner --active-state "$owner_pointer" \
    --branch topic --generation 1 --repo-root "$root/work" >/dev/null
rm -f "$OWNER_STATE_AUDIT"
owner_head="$(commit_on "$root/work" 'test: follow landed push' code.sh 'echo newer')"
owner_rc=0
owner_push reject-landed --stale-event landed-pending >"$test_tmp/owner-reject-landed.log" 2>&1 || owner_rc=$?
[ "$owner_rc" -ne 0 ] || fail 'owner cancelled a stale head that landed'
jq -e '.actions | length == 2 and .[1].state == "reserved"' "$owner_state" >/dev/null || fail 'landed stale event was mutated'

owner_fixture refused
cat >Taskfile.yml <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds: ["false"]
  fixture-check:
    cmds: ["true"]
  fixture-secrets:
    cmds: ["true"]
  fixture-pre-pr:
    cmds: ["true"]
EOF
owner_head="$(commit_on "$root/work" 'test: refused owner gate' Taskfile.yml "$(cat Taskfile.yml)")"
owner_rc=0
owner_push refused >"$test_tmp/owner-refused.log" 2>&1 || owner_rc=$?
[ "$owner_rc" -ne 0 ] || fail 'owner ignored refused gate'
[ -z "$(git --git-dir="$root/origin.git" for-each-ref refs/heads/topic)" ] || fail 'refused owner push landed'
jq -e '.actions[0].state == "cancelled" and .actions[0].cancellation.observation.status == "absent"' \
    "$owner_state" >/dev/null || fail 'refused owner gate left a reserved push'
grep -q 'retry refused' "$test_tmp/owner-refused.log" || fail 'refused owner push omitted absent reconciliation'

echo "  -> the installed owner command verifies its lease before reservation, without a prefix"
(
    owner_fixture leased
    lease_tool="$owner_tools/orchestrate/assets/provision-lane.mjs"
    ln -s "$asset_dir/../../orchestrate/assets/provision-lane.mjs" "$lease_tool"
    # A branch copy must never be invoked for discovery, even from a package.
    mkdir -p ai/skills/universal/orchestrate/assets package
    branch_tool="$PWD/ai/skills/universal/orchestrate/assets/provision-lane.mjs"
    printf '%s\n' '// dev-flow lane lease protocol v3' 'throw new Error("branch lease lookup")' >"$branch_tool"
    git_q . add ai/skills/universal/orchestrate
    cat >>Taskfile.yml <<'EOF'
  fixture-test:
    cmds: ['echo "$DEVFLOW_PORT_START $DEVFLOW_PORT_END $DEVFLOW_SANDBOX" >"$OWNER_GATE_MARKER"']
EOF
    commit_on . 'test: leased command' Taskfile.yml "$(cat Taskfile.yml)" >/dev/null
    node "$lease_tool" lease "$PWD" >/dev/null
    expected="$(jq -r '.environment | [.DEVFLOW_PORT_START,.DEVFLOW_PORT_END,.DEVFLOW_SANDBOX] | join(" ")' .git/dev-flow-lease-*.json)"
    cd package
    export DEVFLOW_PORT_START=wrong DEVFLOW_PORT_END=wrong DEVFLOW_SANDBOX=wrong
    ln -sf "$branch_tool" "$lease_tool"
    if owner_push branch >"$root/branch.log" 2>&1; then fail 'owner trusted a branch launcher'; fi
    grep -q 'cannot load the lane launcher from the feature worktree' "$root/branch.log" || fail "branch lookup: $(cat "$root/branch.log")"
    ln -sf "$asset_dir/../../orchestrate/assets/provision-lane.mjs" "$lease_tool"
    if GIT_DIR="$root/work/.git" GIT_WORK_TREE="$root" owner_push conflict >"$root/conflict.log" 2>&1; then
        fail 'owner ignored conflicting Git selectors'
    fi
    grep -q 'inherited Git selectors conflict' "$root/conflict.log" || fail "selector check: $(cat "$root/conflict.log")"
    cp ../.git/index "$root/clean-index"
    git -C .. update-index --chmod=+x Taskfile.yml
    if GIT_INDEX_FILE="$root/clean-index" owner_push dirty >"$root/dirty.log" 2>&1; then
        fail 'owner checked the inherited clean index'
    fi
    grep -q 'commit changes before pushing' "$root/dirty.log" || fail "index check: $(cat "$root/dirty.log")"
    git -C .. restore --staged Taskfile.yml
    mkdir "$test_tmp/lost"
    if DEVFLOW_GATE_DIR="$test_tmp/lost" owner_push missing --fix-test fixture-test >"$root/missing.log" 2>&1; then
        fail 'owner ran without its leased pool'
    fi
    grep -qi 'lease' "$root/missing.log" && [ ! -e "$OWNER_GATE_MARKER" ] || fail "missing lease reached the gate: $(cat "$root/missing.log")"
    [ ! -e "$owner_state" ] || jq -e '(.actions // []) | length == 0' "$owner_state" >/dev/null || fail 'lease refusal reserved a push'
    GIT_DIR="$root/work/.git" GIT_WORK_TREE="$root/work" owner_push leased --fix-test fixture-test >"$root/leased.log" 2>&1 ||
        fail "leased push: $(cat "$root/leased.log")"
    [ "$(cat "$OWNER_GATE_MARKER")" = "$expected" ] || fail 'named test missed leased resources'
    # Only the merge base can supply the runner, even when the feature
    # branch installs one that understands the launcher's process group.
    old_runner() {
        sed -e '/^\/\/ dev-flow leased command group protocol /d' -e 's/^const ownsGateGroup = .*/const ownsGateGroup = true;/' \
            "$support_dir/gate-runner.mjs" >ai/skills/universal/dev-flow-support/assets/gate-runner.mjs
    }
    owner_fixture leased-old-runner old_runner
    commit_on . 'test: branch-only leased runner' ai/skills/universal/dev-flow-support/assets/gate-runner.mjs \
        "$(cat "$support_dir/gate-runner.mjs")" >/dev/null
    node "$lease_tool" lease "$PWD" >/dev/null
    if owner_push old-runner >"$root/old-runner.log" 2>&1; then fail 'leased push accepted an incompatible base runner'; fi
    grep -q 'merge base.*leased command group' "$root/old-runner.log" || fail "runner preflight: $(cat "$root/old-runner.log")"
    [ ! -e "$OWNER_GATE_MARKER" ] || fail 'incompatible leased runner reached the gate'
    [ ! -e "$owner_state" ] || jq -e '(.actions // []) | length == 0' "$owner_state" >/dev/null || fail 'incompatible leased runner reserved a push'
    # With no run binding a stale linked marker belongs to the previous
    # checkout. The ordinary replacement must work even on an older install.
    owner_fixture ordinary-replacement
    commit_on . 'test: ordinary owner' code.sh 'echo ordinary' >/dev/null
    git switch -q --detach
    git worktree add -q "$root/reused" topic
    node "$lease_tool" lease "$root/reused" >/dev/null
    marker="$PWD/.git/dev-flow-lease-linked-reused.json"
    refuse_marker() {
        if (cd "$root/reused" && owner_push "$1") >"$root/$1.log" 2>&1; then fail "accepted $1"; fi
        grep -qi 'lease' "$root/$1.log" && [ ! -e "$OWNER_GATE_MARKER" ] || fail "$1: $(cat "$root/$1.log")"
    }
    mv "$marker" "$marker.saved"
    ln -s absent "$marker"
    refuse_marker dangling
    mv -f "$marker.saved" "$marker"
    mv "$marker.anchor" "$marker.saved"
    ln -s "$marker" "$marker.anchor"
    refuse_marker symlink
    unlink "$marker.anchor"
    ln "$marker" "$marker.anchor"
    refuse_marker ambiguous
    mv -f "$marker.saved" "$marker.anchor"
    git worktree remove "$root/reused"
    git worktree add -q "$root/reused" topic
    cd "$root/reused"
    unlink "$lease_tool"
    owner_push ordinary >"$root/ordinary.log" 2>&1 || fail "stale marker routed an ordinary run to the launcher: $(cat "$root/ordinary.log")"
    [ -f "$OWNER_GATE_MARKER" ] || fail "ordinary replacement missed the gate"
)

owner_fixture stale
stale_head="$(commit_on "$root/work" 'test: stale owner change' code.sh 'echo stale')"
"$monitor" reserve --state "$owner_state" --event stale --action push --expected-head "$stale_head" \
    --writer feature-owner --active-state "$owner_pointer" --run-id run-owner --branch topic \
    --generation 1 --repo-root "$root/work" >/dev/null
owner_head="$(commit_on "$root/work" 'test: replacement owner change' code.sh 'echo replacement')"
owner_push replacement --stale-event stale >"$test_tmp/owner-stale.log" 2>&1 || fail "stale owner recovery: $(cat "$test_tmp/owner-stale.log")"
jq -e '.actions | length == 2 and .[0].state == "cancelled" and .[0].expected_head != .[1].expected_head and .[1].state == "adopted"' \
    "$owner_state" >/dev/null || fail 'stale reservation was rewritten or replacement not adopted'
[ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_head" ] || fail 'replacement push did not land'
owner_push replacement --stale-event stale >"$test_tmp/owner-stale-replay.log" 2>&1 || fail "exact stale command replay: $(cat "$test_tmp/owner-stale-replay.log")"
[ "$(jq '.actions | length' "$owner_state")" = 2 ] || fail 'exact stale replay duplicated intent'

# Model interruption at the monitor API boundary without terminating a process:
# cancellation landed, but the replacement has not yet been reserved.
owner_fixture stale-interrupted
stale_head="$(commit_on "$root/work" 'test: interrupted stale change' code.sh 'echo old')"
"$monitor" reserve --state "$owner_state" --event stale --action push --expected-head "$stale_head" \
    --writer feature-owner --active-state "$owner_pointer" --run-id run-owner --branch topic \
    --generation 1 --repo-root "$root/work" >/dev/null
owner_head="$(commit_on "$root/work" 'test: resume replacement change' code.sh 'echo resumed')"
jq -n --arg head "$stale_head" '{event:"stale",action:"push",head:$head,status:"absent"}' \
    >"$test_tmp/interrupted-stale-observed.json"
"$monitor" cancel --state "$owner_state" --event stale --run-id run-owner \
    --writer feature-owner --active-state "$owner_pointer" --branch topic --generation 1 \
    --observed "$test_tmp/interrupted-stale-observed.json" --reason 'fixture stopped between cancel and reserve' \
    --repo-root "$root/work" >/dev/null
owner_push replacement --stale-event stale >"$test_tmp/owner-stale-resume.log" 2>&1 || fail "interrupted stale command resume: $(cat "$test_tmp/owner-stale-resume.log")"
jq -e '.actions | length == 2 and .[0].state == "cancelled" and .[1].state == "adopted"' \
    "$owner_state" >/dev/null || fail 'interrupted stale command did not resume replacement'

# A reserved head may have landed before another writer advanced the branch.
# Create the remote successor without moving the fixture's own checked-out head.
owner_fixture contained-reserved
owner_head="$(commit_on "$root/work" 'test: contained reserved head' code.sh 'echo contained')"
"$monitor" reserve --state "$owner_state" --event contained --action push --expected-head "$owner_head" \
    --writer feature-owner --active-state "$owner_pointer" --run-id run-owner --branch topic \
    --generation 1 --repo-root "$root/work" >/dev/null
contained_tip="$(printf 'test: remote successor\n' | git commit-tree "$(git rev-parse "$owner_head^{tree}")" -p "$owner_head")"
git_q "$root/work" push origin "$contained_tip:refs/heads/topic"
owner_push contained >"$test_tmp/owner-contained.log" 2>&1 || fail "contained reserved head: $(cat "$test_tmp/owner-contained.log")"
jq -e '.actions | length == 1 and .[0].state == "adopted"' "$owner_state" >/dev/null || fail 'contained head was not adopted'
owner_push contained >/dev/null 2>&1 || fail 'adopted ancestor re-arm failed'
[ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$contained_tip" ] || fail 'contained-head recovery rewrote remote'
# Git returns non-ancestry at a shallow boundary even for this real ancestor.
"$monitor" reserve --state "$owner_state" --event shallow --action push --expected-head "$owner_head" \
    --writer feature-owner --active-state "$owner_pointer" --run-id run-owner --branch topic \
    --generation 1 --repo-root "$root/work" >/dev/null
rm -f "$OWNER_STATE_AUDIT"
git fetch -q --depth=1 origin refs/heads/topic
owner_rc=0
owner_push shallow >"$test_tmp/owner-shallow.log" 2>&1 || owner_rc=$?
[ "$owner_rc" -ne 0 ] || fail 'shallow ancestry was treated as absence or success'
grep -q 'postcondition is indeterminate' "$test_tmp/owner-shallow.log" || fail "shallow ancestry did not block: $(cat "$test_tmp/owner-shallow.log")"
jq -e '.actions[1].state == "reserved"' "$owner_state" >/dev/null || fail 'shallow ancestry cancelled the reservation'
git fetch -q --unshallow origin refs/heads/topic
owner_push shallow >/dev/null 2>&1 || fail 'complete ancestry did not resume shallow reservation'
jq -e '.actions[1].state == "adopted"' "$owner_state" >/dev/null || fail 'complete ancestor was not adopted'

owner_fixture unknown-ancestry
owner_head="$(commit_on "$root/work" 'test: unknown remote ancestry' code.sh 'echo unknown')"
"$monitor" reserve --state "$owner_state" --event unknown --action push --expected-head "$owner_head" \
    --writer feature-owner --active-state "$owner_pointer" --run-id run-owner --branch topic \
    --generation 1 --repo-root "$root/work" >/dev/null
git_q "$root/work" push origin "$owner_head:refs/heads/topic"
# This successor exists only at the remote until the owner explicitly fetches.
unknown_tip="$(printf 'test: remote-only successor\n' | git --git-dir="$root/origin.git" commit-tree "$(git rev-parse "$owner_head^{tree}")" -p "$owner_head")"
git --git-dir="$root/origin.git" update-ref refs/heads/topic "$unknown_tip" "$owner_head"
if git cat-file -e "$unknown_tip^{commit}" 2>/dev/null; then fail 'unknown-ancestry fixture already has the remote object'; fi
owner_rc=0
owner_push unknown >"$test_tmp/owner-unknown.log" 2>&1 || owner_rc=$?
[ "$owner_rc" -ne 0 ] || fail 'unknown remote ancestry was treated as success'
grep -q 'postcondition is indeterminate' "$test_tmp/owner-unknown.log" || fail 'unknown ancestry did not block reconciliation'
jq -e '.actions | length == 1 and .[0].state == "reserved"' "$owner_state" >/dev/null || fail 'unknown ancestry cancelled the reservation'
git fetch -q origin refs/heads/topic
owner_push unknown >"$test_tmp/owner-unknown-resume.log" 2>&1 || fail "known ancestry recovery: $(cat "$test_tmp/owner-unknown-resume.log")"
jq -e '.actions[0].state == "adopted"' "$owner_state" >/dev/null || fail 'known ancestor was not adopted after fetch'
[ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$unknown_tip" ] || fail 'unknown-ancestry recovery rewrote remote'

owner_fixture diverged-after-refusal
git_q "$root/work" push origin "$owner_base:refs/heads/topic"
cat >Taskfile.yml <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds:
      - git --git-dir="$ROUND_PUSH_TEST_BARE" update-ref refs/heads/topic "$ROUND_PUSH_TEST_MOVED_TIP"
      - 'false'
  fixture-check:
    cmds: ["true"]
  fixture-secrets:
    cmds: ["true"]
  fixture-pre-pr:
    cmds: ["true"]
EOF
owner_head="$(commit_on "$root/work" 'test: remote diverges during refused gate' Taskfile.yml "$(cat Taskfile.yml)")"
ROUND_PUSH_TEST_MOVED_TIP="$(printf 'test: concurrent remote change\n' | git commit-tree "$(git rev-parse "$owner_base^{tree}")" -p "$owner_base")"
# Seed the successor object on a separate fixture branch; moving topic during
# the gate must be a valid remote update, not a missing-object failure.
git_q "$root/work" push origin "$ROUND_PUSH_TEST_MOVED_TIP:refs/heads/concurrent-source"
export ROUND_PUSH_TEST_MOVED_TIP
owner_rc=0
owner_push moved >"$test_tmp/owner-moved.log" 2>&1 || owner_rc=$?
[ "$owner_rc" -ne 0 ] || fail 'diverged post-broker state was treated as success'
grep -q 'postcondition is indeterminate' "$test_tmp/owner-moved.log" || fail "diverged post-broker state did not block reconciliation: $(cat "$test_tmp/owner-moved.log")"
jq -e '.actions[0].state == "reserved"' "$owner_state" >/dev/null || fail 'diverged post-broker state cancelled the reservation'
[ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$ROUND_PUSH_TEST_MOVED_TIP" ] || fail 'diverged fixture did not move its remote'
unset ROUND_PUSH_TEST_MOVED_TIP

owner_fixture preflight-failed
owner_head="$(commit_on "$root/work" 'test: owner preflight failure' code.sh 'echo fail')"
owner_rc=0
GH_STUB_RC=1 owner_push no-reservation >"$test_tmp/owner-preflight.log" 2>&1 || owner_rc=$?
[ "$owner_rc" -ne 0 ] || fail 'owner ignored preflight failure'
[ ! -e "$owner_state" ] || fail 'owner reserved after preflight failed'

echo "  -> the owner command enumerates gate targets from the merge base, never the feature tree"
# Governing-input refusals happen before any gate runs. The authorization
# inputs come from the merge base; the gate itself still runs the feature
# payload's own Taskfile recipe.
owner_refused_before_gate() {
    local label=$1 pattern=$2 owner_rc=0
    owner_push "$label" >"$test_tmp/owner-$label.log" 2>&1 || owner_rc=$?
    [ "$owner_rc" -ne 0 ] || fail "$label: owner pushed with a missing or inconsistent governing revision"
    grep -qF -- "$pattern" "$test_tmp/owner-$label.log" ||
        fail "$label: refusal did not name '$pattern': $(cat "$test_tmp/owner-$label.log")"
    [ ! -e "$OWNER_GATE_MARKER" ] || fail "$label: the gate ran before the governing revision was refused"
    [ -z "$(git --git-dir="$root/origin.git" for-each-ref refs/heads/topic)" ] || fail "$label: refused owner push landed"
}
# The monitor creates its state at the first reservation.
owner_nothing_reserved() {
    [ ! -e "$owner_state" ] || jq -e '(.actions // []) | length == 0' "$owner_state" >/dev/null
}

# An invalid or incomplete configured installation must not select the
# otherwise working source copy. Refuse before reserving the event.
owner_set_dest() { printf 'dest: %s\n' "$owner_dest" >.skills-sync.yaml; }
owner_dest=.gemini/skills
owner_fixture missing-install owner_set_dest
commit_on . 'test: code' code.sh 'echo missing' >/dev/null
owner_refused_before_gate missing-install 'merge base lacks review/assets/round-push.sh'
owner_nothing_reserved || fail 'missing installation reserved a push'
mkdir "$test_tmp/bad-yq"
printf '#!/bin/sh\nexit 1\n' >"$test_tmp/bad-yq/yq"
chmod +x "$test_tmp/bad-yq/yq"
PATH="$test_tmp/bad-yq:$PATH" owner_refused_before_gate bad-yq 'yq v4'
owner_nothing_reserved || fail 'failed yq reserved a push'

owner_outside_link() {
    mkdir .gemini
    ln -s "$root/work/ai/skills/universal" .gemini/skills
    owner_set_dest
}
owner_fixture outside-install owner_outside_link
commit_on . 'test: code' code.sh 'echo outside' >/dev/null
owner_refused_before_gate outside-install 'outside the archived skills layout'
owner_nothing_reserved || fail 'escaping link reserved a push'

owner_dest=../skills
owner_fixture unsafe-install owner_set_dest
commit_on . 'test: code' code.sh 'echo unsafe' >/dev/null
owner_refused_before_gate unsafe-install 'safe repository-relative dest'
owner_nothing_reserved || fail 'unsafe installation reserved a push'

owner_all_targets_taskfile() {
    cat >Taskfile.yml <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds: ['touch "$OWNER_GATE_MARKER"']
  fixture-check:
    cmds: ['touch "$OWNER_GATE_MARKER"']
  fixture-secrets:
    cmds: ["true"]
  fixture-pre-pr:
    cmds: ["true"]
EOF
}

# The feature tree drops gate targets the merge base still defines. Its own
# Taskfile is not the authorization source, so the push proceeds and the gate
# runs the feature's recipe.
owner_fixture narrowed-feature-taskfile
cat >Taskfile.yml <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds: ['touch "$OWNER_GATE_MARKER"']
EOF
owner_head="$(commit_on "$root/work" 'test: feature narrows its Taskfile' Taskfile.yml "$(cat Taskfile.yml)")"
owner_push narrowed >"$test_tmp/owner-narrowed.log" 2>&1 ||
    fail "merge-base target enumeration: $(cat "$test_tmp/owner-narrowed.log")"
[ -e "$OWNER_GATE_MARKER" ] || fail 'the owner push did not run the feature payload gate'
[ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_head" ] || fail 'narrowed-Taskfile owner push did not land'
jq -e '.actions | length == 1 and .[0].state == "adopted"' "$owner_state" >/dev/null || fail 'narrowed-Taskfile owner push was not adopted'

# The merge base's policy names a target its own Taskfile lacks. A feature
# branch that adds the target cannot make the governing revision consistent.
owner_base_lacks_pre_pr() {
    cat >Taskfile.yml <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds: ['touch "$OWNER_GATE_MARKER"']
  fixture-check:
    cmds: ['touch "$OWNER_GATE_MARKER"']
  fixture-secrets:
    cmds: ["true"]
EOF
}
owner_fixture inconsistent-base-taskfile owner_base_lacks_pre_pr
owner_all_targets_taskfile
owner_head="$(commit_on "$root/work" 'test: feature supplies the missing target' Taskfile.yml "$(cat Taskfile.yml)")"
# The reader reports its refusal as JSON, so the quotes arrive escaped.
owner_refused_before_gate inconsistent 'pre_pr = \"fixture-pre-pr\" is not an existing Taskfile target'

# A merge base without a Taskfile is indeterminate. Enumeration must not
# fall back to the feature tree, nor climb into an enclosing directory.
owner_base_lacks_taskfile() { rm Taskfile.yml; }
owner_fixture missing-base-taskfile owner_base_lacks_taskfile
owner_all_targets_taskfile
# go-task searches enclosing directories for a Taskfile. Plant one above the
# extracted closure so a directory-based lookup would silently succeed.
mkdir -p "$test_tmp/owner-scratch"
cp Taskfile.yml "$test_tmp/owner-scratch/Taskfile.yml"
owner_head="$(commit_on "$root/work" 'test: feature restores the Taskfile' Taskfile.yml "$(cat Taskfile.yml)")"
owner_refused_before_gate missing-taskfile 'merge base lacks a Taskfile'
rm "$test_tmp/owner-scratch/Taskfile.yml"
owner_nothing_reserved || fail 'a missing merge-base Taskfile reserved a push'

# A scanner dependency the merge base lacks refuses before the reservation.
# (agent-registry.json is checked too, but the monitor itself refuses to
# activate a run whose kickoff revision lacks it, so no run reaches the push.)
owner_base_drops_member() { rm "$owner_member"; }
for owner_member in scripts/summarize-gitleaks.mjs .gitleaks.toml; do
    owner_member_label="missing-$(basename "$owner_member" | tr -c 'A-Za-z0-9\n' '-')"
    owner_fixture "$owner_member_label" owner_base_drops_member
    owner_head="$(commit_on "$root/work" "test: code against a base without $owner_member" code.sh 'echo member')"
    owner_refused_before_gate "$owner_member_label" "merge base lacks $owner_member"
    owner_nothing_reserved || fail "$owner_member_label: a missing closure member reserved a push"
done

# The feature branch rewrites its own broker to skip the gate and breaks the
# gate recipe. The owner executes only the merge-base broker, so the payload
# is still gated and refused.
owner_fixture branch-broker-bypass
sed 's/^if \[ "\$gate_rc" -ne 0 \]; then$/if false; then/' \
    "$helper" >ai/skills/universal/review/assets/round-push.sh
if cmp -s "$helper" ai/skills/universal/review/assets/round-push.sh; then
    fail 'branch broker bypass fixture did not change the broker'
fi
cat >Taskfile.yml <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds: ['false']
  fixture-check:
    cmds: ["true"]
  fixture-secrets:
    cmds: ["true"]
  fixture-pre-pr:
    cmds: ["true"]
EOF
git_q "$root/work" add -A
git_q "$root/work" commit -m 'test: branch broker skips its own gate'
owner_rc=0
owner_push bypass >"$test_tmp/owner-bypass.log" 2>&1 || owner_rc=$?
[ "$owner_rc" -ne 0 ] || fail 'a branch-modified broker bypassed the gate'
grep -q "required target 'fixture-verify' did not pass" "$test_tmp/owner-bypass.log" ||
    fail "the merge-base broker did not gate the bypass attempt: $(cat "$test_tmp/owner-bypass.log")"
[ -z "$(git --git-dir="$root/origin.git" for-each-ref refs/heads/topic)" ] || fail 'branch broker bypass landed'

echo "  -> the owner command hands the merge base's gate runner and the run's record to the broker"
owner_logging_taskfile() {
    cat >Taskfile.yml <<'EOF'
version: '3'
tasks:
  fixture-verify:
    cmds: ['echo verify >>"$GATE_LOG"']
  fixture-check:
    cmds: ['echo check >>"$GATE_LOG"']
  fixture-test:
    cmds: ['echo test >>"$GATE_LOG"']
  fixture-secrets:
    cmds: ["true"]
  fixture-pre-pr:
    cmds: ["true"]
EOF
}
# The record of the owner's run with a budget of one full gate run.
owner_budget_of_one() {
    fixture_record "$root/work" run-owner 1 "" "" "" fixture >/dev/null
}
if command -v flock >/dev/null 2>&1; then
    owner_fixture counted owner_logging_taskfile
    owner_budget_of_one
    rm -f "$GATE_LOG"
    owner_permission="maintainer, 2026-12-25: fix rounds gate on targeted tests"
    owner_first="$(commit_on "$root/work" 'test: owner change' code.sh 'echo one')"
    owner_push counted-1 >"$test_tmp/owner-counted-1.log" 2>&1 ||
        fail "counted owner push: $(cat "$test_tmp/owner-counted-1.log")"
    grep -qF "gate-runner: admitted fixture-verify" "$test_tmp/owner-counted-1.log" ||
        fail "the owner push did not start the full gate through the merge base's gate runner: $(cat "$test_tmp/owner-counted-1.log")"
    [ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_first" ] || fail 'counted owner push did not land'
    owner_attempts="$root/work/.git/dev-flow-v2/gate-attempts/owner/repo/7"
    jq -e --arg sha "$owner_first" '.exit == 0 and .commit == $sha' "$owner_attempts/1.result.json" >/dev/null ||
        fail 'the owner push did not count its full gate for the issue of its run'
    jq -e '.slate == "fixture" and .branch == "topic" and .issue == "owner/repo#7"' "$owner_attempts/1.start.json" >/dev/null ||
        fail "the slate, the branch and the issue did not come from the run's record and its plan"
    owner_second="$(commit_on "$root/work" 'fix: owner change' code.sh 'echo two')"
    owner_rc=0
    owner_push counted-2 --spent-budget-permission "$owner_permission" >"$test_tmp/owner-counted-2.log" 2>&1 || owner_rc=$?
    [ "$owner_rc" -eq 2 ] || fail "a broker that asks nobody took the operator's words (ended $owner_rc)"
    grep -qF "unknown argument: --spent-budget-permission" "$test_tmp/owner-counted-2.log" ||
        fail "the words were not refused as an unknown argument: $(cat "$test_tmp/owner-counted-2.log")"
    [ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_first" ] || fail 'an owner push with an unknown argument landed'
    [ "$(gates_run)" = "verify " ] || fail "an owner push with an unknown argument ran a gate: '$(gates_run)'"
    owner_push counted-3 --fix-test fixture-test >"$test_tmp/owner-counted-3.log" 2>&1 ||
        fail "owner push over a spent budget: $(cat "$test_tmp/owner-counted-3.log")"
    grep -qF "ROUND-LIGHT-${owner_second}: full gate budget spent for owner/repo#7; last full gate green on ${owner_first}; ran fixture-check in place of fixture-verify; allowed by [rounds.*].full_gate_runs = 1 of the run's policy" "$test_tmp/owner-counted-3.log" ||
        fail "the owner push over a spent budget printed no evidence line: $(cat "$test_tmp/owner-counted-3.log")"
    grep -qxF "ROUND-TESTS-${owner_second}: fixture-test" "$test_tmp/owner-counted-3.log" ||
        fail "the owner command did not hand the named test to the broker: $(cat "$test_tmp/owner-counted-3.log")"
    [ "$(gates_run)" = "verify check test " ] || fail "the owner push over a spent budget ran '$(gates_run)'"
    [ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_second" ] || fail 'the owner push over a spent budget did not land'
    # The owner command takes no issue: the run names it.
    owner_rc=0
    owner_push counted-4 --issue 7 >"$test_tmp/owner-counted-4.log" 2>&1 || owner_rc=$?
    [ "$owner_rc" -eq 2 ] || fail "the owner command took --issue (ended $owner_rc)"

    echo "  -> a merge base whose broker still asks for the operator's words is pushed with them"
    # Stands in for that broker: it refuses a push without the words, and
    # leaves the rest to the broker under test.
    export ASKING_BROKER_REAL="$helper" ASKING_BROKER_WORDS="$test_tmp/asking-broker.words"
    owner_asking_broker() {
        owner_logging_taskfile
        cat >ai/skills/universal/review/assets/round-push.sh <<'EOF'
#!/usr/bin/env bash
# Knows --run-record.
mode=$1 words= args=()
while [ "$#" -gt 0 ]; do
    case "$1" in
    --spent-budget-permission) words=$2 && shift 2 ;;
    *) args+=("$1") && shift ;;
    esac
done
[ "$mode" != push ] || [ -n "$words" ] || { echo "needs the operator's instruction" >&2 && exit 3; }
[ "$mode" != push ] || printf '%s\n' "$words" >"$ASKING_BROKER_WORDS"
exec "$ASKING_BROKER_REAL" "${args[@]}"
EOF
        chmod +x ai/skills/universal/review/assets/round-push.sh
    }
    owner_fixture asking-broker owner_asking_broker
    owner_budget_of_one
    rm -f "$GATE_LOG"
    owner_first="$(commit_on "$root/work" 'test: owner change' code.sh 'echo one')"
    lane_gate "$root/work/.git/dev-flow-v2/runs/run-owner"
    owner_rc=0
    owner_push asking-1 >"$test_tmp/owner-asking-1.log" 2>&1 || owner_rc=$?
    [ "$owner_rc" -eq 3 ] && grep -qF "needs the operator's instruction" "$test_tmp/owner-asking-1.log" ||
        fail "the broker of the merge base did not decide the push (ended $owner_rc): $(cat "$test_tmp/owner-asking-1.log")"
    owner_push asking-2 --spent-budget-permission "$owner_permission" >"$test_tmp/owner-asking-2.log" 2>&1 ||
        fail "a push with the words the merge base's broker asks for: $(cat "$test_tmp/owner-asking-2.log")"
    [ "$(cat "$ASKING_BROKER_WORDS")" = "$owner_permission" ] || fail "the merge base's broker did not get the operator's words"
    [ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_first" ] || fail "the push with the operator's words did not land"
else
    echo "  -> SKIP: the counted owner push needs flock(1), which is not installed here"
fi

echo "  -> a merge base whose broker cannot count: a run without a limit pushes with a warning, a run with one is refused"
# A merge base from before the gate runner has a broker that knows none of
# these options. The owner command hands it none. Whether the run has a limit
# on full gates is what the gate runner beside the owner command reads from
# the run's record.
ln -s "$asset_dir/../../dev-flow-support" "$owner_tools/dev-flow-support"
export OLD_BROKER_ARGS="$test_tmp/old-broker.args" OLD_BROKER_REAL="$helper"
owner_old_broker() {
    cat >ai/skills/universal/review/assets/round-push.sh <<'EOF'
#!/usr/bin/env bash
# Stands in for a broker that starts the gate itself. It answers preflight, so
# that the arguments it keeps are those of the push.
[ "$1" != preflight ] || exec "$OLD_BROKER_REAL" "$@"
printf '%s\n' "$@" >"$OLD_BROKER_ARGS"
exit 3
EOF
    chmod +x ai/skills/universal/review/assets/round-push.sh
}
owner_fixture old-broker owner_old_broker
commit_on "$root/work" 'test: owner change' code.sh 'echo one' >/dev/null
owner_rc=0
owner_push old-1 --spent-budget-permission "the maintainer said so" >"$test_tmp/owner-old.log" 2>&1 || owner_rc=$?
[ "$owner_rc" -ne 0 ] || fail 'the stand-in broker was expected to refuse'
[ "$(head -n 1 "$OLD_BROKER_ARGS")" = push ] || fail "the merge base's broker did not run: $(cat "$test_tmp/owner-old.log")"
if grep -qE -- '^--(gate-runner-script|run-record|spent-budget-permission|fix-test)$' "$OLD_BROKER_ARGS"; then
    fail "a broker from before the gate runner was handed its options: $(tr '\n' ' ' <"$OLD_BROKER_ARGS")"
fi

echo "  -> a merge base whose broker does not know --fix-test: the option is refused before anything is reserved, and both ways out work"
owner_broker_without_fix_test() {
    owner_logging_taskfile
    sed 's/--fix-test/--not-yet/g' "$helper" >ai/skills/universal/review/assets/round-push.sh
}
owner_fixture no-fix-test owner_broker_without_fix_test
owner_head="$(commit_on "$root/work" 'fix: owner change' code.sh 'echo one')"
rm -f "$GATE_LOG"
owner_rc=0
owner_push unknown-1 --fix-test fixture-test >"$test_tmp/owner-unknown-1.log" 2>&1 || owner_rc=$?
[ "$owner_rc" -eq 2 ] || fail "a named test that the broker cannot run ended $owner_rc: $(cat "$test_tmp/owner-unknown-1.log")"
grep -qF 'does not know --fix-test: bring the branch up to date with the default branch, or run the named tests yourself and start again without --fix-test' "$test_tmp/owner-unknown-1.log" ||
    fail "the refusal does not name both ways out: $(cat "$test_tmp/owner-unknown-1.log")"
owner_nothing_reserved || fail "a push was reserved for a broker that cannot run the named test"
[ ! -e "${owner_state}.push-fix-lock" ] || fail "the lock of the run was taken for a broker that cannot run the named test"
[ -z "$(gates_run)" ] || fail "a push with a named test that the broker cannot run ran '$(gates_run)'"
# Way out 1: without the option. The refused event was never used.
owner_push unknown-1 >"$test_tmp/owner-unknown-2.log" 2>&1 || fail "the push without the option: $(cat "$test_tmp/owner-unknown-2.log")"
[ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$owner_head" ] || fail 'the push without the option did not land'
# Way out 2: the branch up to date with a default branch that has the broker.
git_q "$root/work" switch -c newer-default "$owner_base"
cp "$helper" ai/skills/universal/review/assets/round-push.sh
git_q "$root/work" commit -am 'feat: a broker that knows the option'
git update-ref refs/remotes/origin/main HEAD
git_q "$root/work" switch topic
git_q "$root/work" merge --no-ff -m 'test: up to date' newer-default
rm -f "$GATE_LOG"
owner_push unknown-3 --fix-test fixture-test >"$test_tmp/owner-unknown-3.log" 2>&1 || fail "the push after the catch-up: $(cat "$test_tmp/owner-unknown-3.log")"
[ "$(gates_run)" = "verify test " ] || fail "the push after the catch-up ran '$(gates_run)'"
[ "$(git --git-dir="$root/origin.git" rev-parse refs/heads/topic)" = "$(git rev-parse HEAD)" ] || fail 'the push after the catch-up did not land'
grep -qF 'the merge base is from before the gate runner' "$test_tmp/owner-old.log" ||
    fail "the owner command did not say that nothing is counted: $(cat "$test_tmp/owner-old.log")"
# A run with a budget, a run with a ceiling in its slate's plan, and a run
# whose record cannot be read: refused before the lock, the reservation and
# the broker.
owner_limit_cases=0
owner_refused_before_anything() { # owner_refused_before_anything <what> <text of the refusal>
    rm -f "$OLD_BROKER_ARGS"
    commit_on "$root/work" 'test: owner change' code.sh 'echo one' >/dev/null
    owner_rc=0
    owner_push limited >"$test_tmp/owner-limited.log" 2>&1 || owner_rc=$?
    [ "$owner_rc" -eq 2 ] || fail "$1: the owner push ended $owner_rc, expected the refusal: $(cat "$test_tmp/owner-limited.log")"
    grep -qF "$2" "$test_tmp/owner-limited.log" || fail "$1: the refusal does not say '$2': $(cat "$test_tmp/owner-limited.log")"
    [ ! -e "$OLD_BROKER_ARGS" ] || fail "$1: the broker that cannot count ran"
    owner_nothing_reserved || fail "$1: a push was reserved"
    [ ! -e "${owner_state}.push-fix-lock" ] || fail "$1: the lock of the run was taken"
    return 0
}
for owner_limit in budget ceiling unreadable; do
    owner_limit_cases=$((owner_limit_cases + 1))
    owner_fixture "old-broker-limit-${owner_limit_cases}" owner_old_broker
    case "$owner_limit" in
    budget)
        owner_budget_of_one
        owner_refused_before_anything "a budget" "bring the branch up to date with the default branch first"
        ;;
    ceiling)
        fixture_record "$root/work" run-owner "" 2 "" "" fixture >/dev/null
        owner_refused_before_anything "a ceiling" "bring the branch up to date with the default branch first"
        ;;
    unreadable)
        printf '{"policy_schema_version":3}\n' >"$(dirname "$owner_state")/policy.json"
        owner_refused_before_anything "a record of another shape" "whether this run has a limit on full gates could not be read"
        ;;
    esac
done

echo "  -> the broker's scan passes on this repository's own tree"
wait "$own_tree_scan" ||
    fail "the broker's scan refuses this repository's own tree, so every push: $(tail -n 3 "${test_tmp}/own-tree.log"); gitleaks detect --no-git --redact --verbose --source . names the line"

echo "round-push helper: PASS"
