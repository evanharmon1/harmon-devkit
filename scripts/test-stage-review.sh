#!/usr/bin/env bash
# test-stage-review.sh — offline guards for the vendored stage-review.sh, the
# dispatcher behind `task challenge` / `task review` (harmon-devkit#942).
#
# The runners are stubbed (they record their argv and copy the --policy
# projection they were handed), and the REAL policy reader, registry and
# .devflow.toml are committed into fixture repositories, so what is asserted is
# the dispatcher's side of the contract: the stage's resolved finder list
# runs, each runner receives a projection that resolves its model and effort,
# that projection is read at the review's BASE revision (a branch cannot
# choose its own reviewers' model), --finder and --focus reach the runners,
# and every refusal happens before anything runs.
# Run via `task test:stage-review`.
set -euo pipefail

repo="$(git rev-parse --show-toplevel)"
fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}
command -v jq >/dev/null 2>&1 || fail "jq is required"
command -v node >/dev/null 2>&1 || fail "node is required"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/test-stage-review.XXXXXX")"
tmp="$(cd "$tmp" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT
assets=ai/skills/universal/dev-flow-support/assets

git_t() { git -c user.email=fixture@example.invalid -c user.name=Fixture "$@"; }

# make_fixture DIR [with-policy] — a repository on `main` holding the
# dispatcher, stub runners, and (optionally) the real policy, registry and reader.
make_fixture() {
    local dir="$1" with_policy="${2:-yes}"
    git init -q -b main "$dir"
    mkdir -p "$dir/scripts" "$dir/$assets/lib"
    cp "$repo/$assets/stage-review.sh" "$dir/$assets/"
    cp "$repo/$assets/lib/"{review-scope,finder-policy}.sh "$dir/$assets/lib/"
    for runner in scripts/codex-review.sh "$assets/finder-review.sh"; do
        cat >"$dir/$runner" <<'STUB'
#!/usr/bin/env bash
{
    printf '%s' "$(basename "$0")"
    printf ' [%s]' "$@"
    printf '\n'
} >>"${STUB_LOG:?}"
prev=
for arg in "$@"; do
    [ "$prev" != --policy ] || cp "$arg" "${STUB_POLICY_COPY:?}"
    prev="$arg"
done
# STUB_MUTATE=<file>: the first runner edits the working tree mid-run, the
# concurrent move a multi-finder run must notice.
if [ -n "${STUB_MUTATE:-}" ] && [ ! -e "${STUB_MUTATE}.done" ]; then
    printf 'moved\n' >>"$STUB_MUTATE"
    : >"${STUB_MUTATE}.done"
fi
exit "${STUB_STATUS:-0}"
STUB
        chmod +x "$dir/$runner"
    done
    cp "$repo/agent-registry.json" "$dir/"
    if [ "$with_policy" = yes ]; then
        cp "$repo/.devflow.toml" "$dir/"
        cp "$repo/$assets/devflow-policy.mjs" "$dir/$assets/"
        cp "$repo/$assets/lib/toml-lite.mjs" "$dir/$assets/lib/"
    fi
    git -C "$dir" add -A
    git_t -C "$dir" commit -qm 'test: fixture base'
    git -C "$dir" checkout -qb feature
    printf 'change\n' >"$dir/change.txt"
    git -C "$dir" add -A
    git_t -C "$dir" commit -qm 'test: the change under review'
}

log="$tmp/stub.log"
copy="$tmp/policy-copy.json"
# dispatch DIR ARGS... — run the dispatcher, recording stub calls; sets $out
# (stderr+stdout) and $rc, and never fails the test by itself.
dispatch() {
    local dir="$1"
    shift
    : >"$log"
    rm -f "$copy"
    rc=0
    out="$(cd "$dir" && STUB_LOG="$log" STUB_POLICY_COPY="$copy" "./$assets/stage-review.sh" "$@" 2>&1)" || rc=$?
}
finder_model() { # STAGE SLUG FIELD
    jq -r --arg s "$1" --arg f "$2" --arg k "$3" '.finder_models[$s][] | select(.finder == $f) | .[$k]' "$copy"
}

work="$tmp/repo"
make_fixture "$work"

echo "==> task challenge: the stage's resolved finder list runs with the policy projection"
dispatch "$work" challenge
[ "$rc" -eq 0 ] || fail "default challenge exited $rc: $out"
[ "$(wc -l <"$log")" -eq 1 ] && grep -q '^codex-review.sh \[challenge\] \[--policy\] ' "$log" ||
    fail "the configured codex-adversarial finder did not run with --policy: $(cat "$log")"
[ "$(finder_model challenge codex-adversarial cli_model)" = gpt-6.2-sol ] &&
    [ "$(finder_model challenge codex-adversarial effort)" = high ] ||
    fail "standard rigor did not resolve sol/high: $(cat "$copy")"
grep -Fq 'policy read at' <<<"$out" || fail "the dispatcher does not say where the policy was read: $out"
dispatch "$work" review
[ "$rc" -eq 0 ] && grep -q '^codex-review.sh \[review\] \[--policy\] ' "$log" || fail "review did not run its finder: $out"
[ "$(finder_model review codex-verification cli_model)" = gpt-6.1-terra ] ||
    fail "standard rigor did not resolve the reviewer's standard-tier model: $(cat "$copy")"

echo "==> --rigor selects the level the projection is resolved at"
dispatch "$work" challenge --rigor deep
[ "$rc" -eq 0 ] || fail "--rigor deep exited $rc: $out"
[ "$(finder_model challenge codex-adversarial cli_model)" = gpt-6.3-astra ] &&
    [ "$(finder_model challenge codex-adversarial model_source)" = role-tier ] ||
    fail "deep rigor did not resolve the apex challenger: $(cat "$copy")"
dispatch "$work" challenge --rigor forensic
[ "$(finder_model challenge codex-adversarial effort)" = xhigh ] || fail "forensic rigor did not resolve xhigh effort"
dispatch "$work" challenge --rigor nonesuch
[ "$rc" -eq 2 ] && [ ! -s "$log" ] || fail "an unknown rigor ran a finder (rc $rc): $out"

echo "==> --focus and positional focus text, and runner flags, reach every runner"
dispatch "$work" challenge --focus 'the migration path' --base main --uncommitted extra
[ "$rc" -eq 0 ] || fail "focus run exited $rc: $out"
grep -Fq '[--base] [main] [--uncommitted] [the migration path] [extra]' "$log" ||
    fail "flags or focus did not reach the runner in order: $(cat "$log")"

echo "==> the projection is read at the base revision: a branch cannot pick its reviewers' model"
git -C "$work" checkout -qb self-tune main
printf '\n[finder.codex-adversarial]\nmodel = "luna"\neffort = "low"\n' >>"$work/.devflow.toml"
git -C "$work" add -A
git_t -C "$work" commit -qm 'test: lower my own challenger'
dispatch "$work" challenge
[ "$rc" -eq 0 ] || fail "self-tuning branch run exited $rc: $out"
[ "$(finder_model challenge codex-adversarial cli_model)" = gpt-6.2-sol ] &&
    [ "$(finder_model challenge codex-adversarial effort)" = high ] ||
    fail "a branch-side [finder.*] override governed its own review: $(cat "$copy")"
# Nor does --uncommitted let HEAD (which carries that override) govern, and an
# uncommitted edit is no more trusted than a committed one.
printf '\n[finder.codex-verification]\nmodel = "luna"\n' >>"$work/.devflow.toml"
dispatch "$work" challenge --uncommitted
[ "$(finder_model challenge codex-adversarial cli_model)" = gpt-6.2-sol ] ||
    fail "HEAD's override governed an --uncommitted review: $(cat "$copy")"
dispatch "$work" review --uncommitted
[ "$(finder_model review codex-verification cli_model)" = gpt-6.1-terra ] ||
    fail "a working-tree override governed an --uncommitted review: $(cat "$copy")"
git -C "$work" checkout -q -- .devflow.toml
# --commit of a LATER commit on that branch: its parent already carries the
# branch's override, so the parent must not govern — the merge base does,
# while the runner still gets the single-commit scope.
printf 'later\n' >"$work/later.txt"
git -C "$work" add later.txt
git_t -C "$work" commit -qm 'test: a later commit on the self-tuning branch'
later="$(git -C "$work" rev-parse HEAD)"
dispatch "$work" challenge --commit "$later"
[ "$rc" -eq 0 ] || fail "--commit run exited $rc: $out"
[ "$(finder_model challenge codex-adversarial cli_model)" = gpt-6.2-sol ] &&
    [ "$(finder_model challenge codex-adversarial effort)" = high ] ||
    fail "the reviewed commit's parent governed its --commit review: $(cat "$copy")"
grep -Fq "[--commit] [$later]" "$log" || fail "the single-commit scope did not reach the runner: $(cat "$log")"
grep -Fq "policy read at $(git -C "$work" rev-parse --short main)" <<<"$out" ||
    fail "--commit did not read the policy at the merge base: $out"
git -C "$work" checkout -q feature

echo "==> a [finder.*] override at the base governs, and an off-tier model is disclosed off-profile"
over="$tmp/over"
make_fixture "$over"
git -C "$over" checkout -q main
printf '\n[finder.codex-adversarial]\nmodel = "terra"\neffort = "xhigh"\n' >>"$over/.devflow.toml"
git -C "$over" add -A
git_t -C "$over" commit -qm 'test: pin the challenger'
git -C "$over" checkout -q feature
git_t -C "$over" rebase -q main
dispatch "$over" challenge
[ "$rc" -eq 0 ] || fail "override run exited $rc: $out"
[ "$(finder_model challenge codex-adversarial cli_model)" = gpt-6.1-terra ] &&
    [ "$(finder_model challenge codex-adversarial model_source)" = finder-override ] &&
    [ "$(finder_model challenge codex-adversarial effort_source)" = finder-override ] ||
    fail "the base override did not govern: $(cat "$copy")"
jq -e '.disclosures[] | select(.code == "off-profile-finder-model" and .finder == "codex-adversarial" and .tier == "standard" and .role_tier == "frontier")' \
    "$copy" >/dev/null || fail "the off-tier override is not disclosed: $(jq -c .disclosures "$copy")"

echo "==> --finder runs a registered finder the policy does not list, checked by the reader"
dispatch "$work" challenge --finder copilot-adversarial
[ "$rc" -eq 0 ] || fail "--finder copilot-adversarial exited $rc: $out"
[ "$(wc -l <"$log")" -eq 1 ] && grep -q '^finder-review.sh \[challenge\] \[copilot\] \[--policy\] ' "$log" ||
    fail "the named finder did not run alone through its runner: $(cat "$log")"
[ "$(finder_model challenge copilot-adversarial model_source)" = harness-default ] ||
    fail "the added finder is not in the projection: $(cat "$copy")"
for refused in codex-cloud codex-verification nonesuch; do
    dispatch "$work" challenge --finder "$refused"
    [ "$rc" -eq 2 ] && [ ! -s "$log" ] || fail "--finder $refused ran (rc $rc): $out"
done

echo "==> one-finder flags are refused when more than one finder runs"
for flag in --model --envelope; do
    args=(--finder codex-adversarial --finder copilot-adversarial "$flag")
    [ "$flag" = --envelope ] || args+=(gpt-6.3-astra)
    dispatch "$work" challenge "${args[@]}"
    [ "$rc" -eq 2 ] && [ ! -s "$log" ] && grep -Fq 'finders run' <<<"$out" || fail "$flag with two finders was not refused (rc $rc): $out"
done

echo "==> a caller's --policy projection is used as given"
cp "$repo/agent-registry.json" "$tmp/registry.json"
node "$repo/$assets/devflow-policy.mjs" resolve --policy "$repo/.devflow.toml" --registry "$tmp/registry.json" \
    --rigor thorough --json >"$tmp/caller.json" || [ "$?" -eq 3 ] || fail "could not resolve the caller projection"
dispatch "$work" challenge --policy "$tmp/caller.json"
[ "$rc" -eq 0 ] && cmp -s "$copy" "$tmp/caller.json" || fail "the caller's projection was not handed through: $out"
dispatch "$work" challenge --policy "$tmp/caller.json" --rigor deep
[ "$rc" -eq 2 ] && [ ! -s "$log" ] || fail "--policy with --rigor was not refused: $out"
dispatch "$work" challenge --policy "$tmp/caller.json" --finder copilot-adversarial
[ "$rc" -eq 2 ] && grep -Fq 'add-finder challenge:copilot-adversarial' <<<"$out" || fail "a caller projection was widened: $out"
printf '{"policy_schema_version":3}\n' >"$tmp/v3.json"
dispatch "$work" challenge --policy "$tmp/v3.json"
[ "$rc" -eq 2 ] && [ ! -s "$log" ] || fail "a v3 projection was not refused: $out"

echo "==> an agent finder is handed to its runner, which reads the governing files itself (#2298)"
jq '.stages.challenge.finders = ["agent-a", "codex-adversarial"]' "$tmp/caller.json" >"$tmp/agent.json"
plain="$work"
work="$tmp/agent-repo"
make_fixture "$work"
git -C "$work" checkout -q main
jq '.finders += [{slug: "agent-a", kind: "agent", display_name: "Agent A", stages: ["challenge"], role: "challenger",
  trusted_actor_id: null, trusted_actor_login: null, result_schema: "ai/schemas/result.challenger.schema.json",
  harness: "antigravity", family: "gemini", prompt_file: "prompts/a.md"}]' "$work/agent-registry.json" >"$tmp/reg.json"
cp "$tmp/reg.json" "$work/agent-registry.json"
git_t -C "$work" commit -qam 'test: register an agent finder'
git -C "$work" checkout -q feature
git_t -C "$work" rebase -q main
dispatch "$work" challenge --policy "$tmp/agent.json" --finder agent-a --envelope --tier frontier --base main --focus 'the migration path'
[ "$rc" -eq 0 ] || fail "the agent finder was not dispatched (rc $rc): $out"
[ "$(cat "$log")" = "finder-review.sh [challenge] [agent] [--policy] [$tmp/agent.json] [--finder] [agent-a] [--envelope] [--tier] [frontier] [--base] [main] [the migration path]" ] ||
    fail "the agent runner got the wrong arguments, or a registry: $(cat "$log")"
# Unavailable is a failure of that finder, and no other one runs for it.
: >"$log"
rc=0
out="$(cd "$work" && STUB_LOG="$log" STUB_POLICY_COPY="$copy" STUB_STATUS=1 "./$assets/stage-review.sh" challenge --policy "$tmp/agent.json" \
    --finder agent-a --envelope --base main 2>&1)" || rc=$?
[ "$rc" -eq 1 ] && [ "$(wc -l <"$log")" -eq 1 ] && grep -q '\[agent-a\]' "$log" || fail "an unavailable agent finder was hidden or replaced (rc $rc): $(cat "$log")"
# Without the envelope flags nothing runs, not even the CLI finder beside it.
for args in '' '--finder agent-a' '--finder agent-a --base main' '--finder agent-a --uncommitted'; do
    # shellcheck disable=SC2086 # deliberate word-splitting of each case
    dispatch "$work" challenge --policy "$tmp/agent.json" $args
    [ "$rc" -eq 2 ] && [ ! -s "$log" ] && grep -Fq "'agent-a' is an agent finder, which runs only with the envelope flags: --envelope --run-id" <<<"$out" ||
        fail "an agent finder without the envelope flags ('$args') was not refused (rc $rc): $(cat "$log") $out"
done

echo "==> the registry entry at the merge base decides which runner starts, with and without --policy"
# The branch turns the agent finder into a CLI finder, retargets a CLI finder
# and registers one of its own; then the working tree drops the agent finder.
jq '(.finders[] | select(.slug == "agent-a")) = ((.finders[] | select(.slug == "copilot-adversarial")) + {slug: "agent-a"}) |
    (.finders[] | select(.slug == "coderabbit-adversarial")).invocation.target = "challenge:copilot" |
    .finders += [(.finders[] | select(.slug == "copilot-adversarial")) + {slug: "branch-own"}]' "$tmp/reg.json" >"$work/agent-registry.json"
git_t -C "$work" commit -qam 'test: choose my own reviewers'
jq '.stages.challenge.finders = ["agent-a", "coderabbit-adversarial"]' "$tmp/caller.json" >"$tmp/both.json"
jq '.stages.challenge.finders = ["branch-own"]' "$tmp/caller.json" >"$tmp/own.json"
for edit in committed 'and dropped in the working tree'; do
    for policy in "--policy $tmp/both.json" ''; do
        for pair in 'agent-a agent' 'coderabbit-adversarial coderabbit'; do
            # shellcheck disable=SC2086 # deliberate word-splitting of the optional flag
            dispatch "$work" challenge $policy --finder "${pair% *}" --envelope
            [ "$rc" -eq 0 ] && grep -q "^finder-review.sh \[challenge\] \[${pair#* }\] " "$log" ||
                fail "$edit: the branch's registry chose the runner of ${pair% *} (policy '$policy', rc $rc): $(cat "$log") $out"
        done
    done
    dispatch "$work" challenge --policy "$tmp/own.json"
    [ "$rc" -eq 2 ] && [ ! -s "$log" ] && grep -Fq "'branch-own' is not a registered finder" <<<"$out" || fail "$edit: a finder the branch registered ran (rc $rc): $out"
    jq 'del(.finders[] | select(.slug == "agent-a"))' "$tmp/reg.json" >"$work/agent-registry.json"
done
# A local replace ref that shows the branch's registry at the merge base.
git -C "$work" replace "$(git -C "$work" rev-parse main:agent-registry.json)" "$(git -C "$work" rev-parse HEAD:agent-registry.json)"
for policy in "--policy $tmp/both.json" ''; do
    # shellcheck disable=SC2086 # deliberate word-splitting of the optional flag
    dispatch "$work" challenge $policy --finder agent-a --envelope
    [ "$rc" -eq 0 ] && grep -q '^finder-review.sh \[challenge\] \[agent\] ' "$log" ||
        fail "a replace ref chose the runner of agent-a (policy '$policy', rc $rc): $(cat "$log") $out"
done
work="$plain"
# Without a base, or without a registry at it, a caller's projection still runs
# on the checkout's registry, as before.
nobase="$tmp/nobase"
make_fixture "$nobase"
git -C "$nobase" branch -qm main develop
dispatch "$nobase" challenge --policy "$tmp/caller.json" --uncommitted
[ "$rc" -eq 0 ] && grep -q '^codex-review.sh ' "$log" || fail "--policy without a base no longer runs (rc $rc): $out"

echo "==> a failing finder fails the task, and every selected finder still runs"
: >"$log"
rc=0
out="$(cd "$work" && STUB_LOG="$log" STUB_POLICY_COPY="$copy" STUB_STATUS=7 "./$assets/stage-review.sh" challenge \
    --finder codex-adversarial --finder copilot-adversarial 2>&1)" || rc=$?
[ "$rc" -eq 7 ] && [ "$(wc -l <"$log")" -eq 2 ] || fail "runner failure not propagated after running both (rc $rc): $(cat "$log")"

echo "==> no policy at the base: the built-in finder runs with its script defaults, and says so"
bare="$tmp/bare"
make_fixture "$bare" no
dispatch "$bare" challenge
[ "$rc" -eq 0 ] && grep -Eq '^codex-review\.sh \[challenge\] \[--finder\] \[codex-adversarial\] \[--finder-registry\] \[[^]]*/agent-registry\.json\]$' "$log" || fail "no-policy run wrong (rc $rc): $(cat "$log") $out"
grep -Fq 'no .devflow.toml at' <<<"$out" || fail "the no-policy fallback is silent: $out"
dispatch "$bare" challenge --rigor deep
[ "$rc" -eq 2 ] && [ ! -s "$log" ] || fail "--rigor without a policy was not refused: $out"

echo "==> --repo-root at a checkout with no policy and no registry: the built-in Codex finder still runs"
target="$tmp/target"
git init -q -b main "$target"
printf 'base\n' >"$target/app.txt"
git -C "$target" add -A
git_t -C "$target" commit -qm 'test: target base'
git -C "$target" checkout -qb feature
printf 'change\n' >"$target/app.txt"
git_t -C "$target" commit -qam 'test: target change'
[ ! -e "$target/agent-registry.json" ] && [ ! -e "$target/.devflow.toml" ] || fail "the target fixture is not bare"
GIT_DIR="$target/.git" GIT_WORK_TREE="$target" dispatch "$work" review --repo-root "$target"
[ "$rc" -eq 0 ] || fail "--repo-root without a target registry exited $rc: $out"
[ "$(cat "$log")" = "codex-review.sh [review] [--repo-root] [$target]" ] ||
    fail "the built-in fallback did not run the Codex runner at the target: $(cat "$log")"
grep -Fq 'no .devflow.toml at' <<<"$out" || fail "the target's no-policy fallback is silent: $out"
# A finder named explicitly is still validated against a registry, and the
# target has none to validate it against.
dispatch "$work" review --repo-root "$target" --finder codex-verification
[ "$rc" -eq 2 ] && [ ! -s "$log" ] && grep -Fq 'no agent-registry.json' <<<"$out" ||
    fail "an explicit finder ran unvalidated against a registry-less target (rc $rc): $out"

echo "==> a base reader that predates per-finder resolution: its finder list, script defaults"
old="$tmp/old"
make_fixture "$old"
git -C "$old" checkout -q main
cat >"$old/$assets/devflow-policy.mjs" <<'OLDREADER'
console.log(JSON.stringify({ stages: { challenge: { finders: ["codex-adversarial"] }, review: { finders: ["codex-verification"] } } }))
OLDREADER
git -C "$old" add -A
git_t -C "$old" commit -qm 'test: an older reader'
git -C "$old" checkout -q feature
git_t -C "$old" rebase -q main
dispatch "$old" challenge
[ "$rc" -eq 0 ] && grep -Eq '^codex-review\.sh \[challenge\] \[--finder\] \[codex-adversarial\] \[--finder-registry\] \[[^]]*/agent-registry\.json\]$' "$log" || fail "old-reader run wrong (rc $rc): $(cat "$log") $out"
grep -Fq 'predates per-finder model and effort' <<<"$out" || fail "the old-reader fallback is silent: $out"

echo "==> each runner is handed the selected slug and the BASE registry it was validated against (#942 r1-7, r1-8)"
alias_repo="$tmp/alias"
make_fixture "$alias_repo"
git -C "$alias_repo" checkout -q main
jq '.finders += [(.finders[] | select(.slug == "codex-adversarial") | .slug = "codex-deep" | .display_name = "Codex Deep")]' \
    "$alias_repo/agent-registry.json" >"$tmp/alias-reg.json"
cp "$tmp/alias-reg.json" "$alias_repo/agent-registry.json"
perl -0pi -e 's/finders = \["codex-adversarial"\]/finders = ["codex-deep"]/' "$alias_repo/.devflow.toml"
git -C "$alias_repo" add -A
git_t -C "$alias_repo" commit -qm 'test: an alias of the Codex runner'
git -C "$alias_repo" checkout -q feature
git_t -C "$alias_repo" rebase -q main
# The working tree's registry forgets the alias: dispatch must not consult it.
jq 'del(.finders[] | select(.slug == "codex-deep"))' "$tmp/alias-reg.json" >"$alias_repo/agent-registry.json"
dispatch "$alias_repo" challenge
git -C "$alias_repo" checkout -q -- agent-registry.json
[ "$rc" -eq 0 ] || fail "the alias run exited $rc: $out"
grep -Eq '^codex-review\.sh \[challenge\] \[--policy\] \[[^]]*\] \[--finder\] \[codex-deep\] \[--finder-registry\] \[[^]]*\]$' "$log" ||
    fail "the alias was not handed to the Codex runner as itself: $(cat "$log")"
[ "$(finder_model challenge codex-deep cli_model)" = gpt-6.2-sol ] || fail "the alias has no policy entry of its own: $(cat "$copy")"

echo "==> no registry at the base: the built-in finder runs on defaults; registry-dependent selections are refused (#942 r1-6)"
noreg="$tmp/noreg"
make_fixture "$noreg"
git -C "$noreg" checkout -q main
git -C "$noreg" rm -q agent-registry.json
git_t -C "$noreg" commit -qm 'test: no registry at the base'
git -C "$noreg" checkout -q feature
git_t -C "$noreg" rebase -q main
cp "$repo/agent-registry.json" "$noreg/agent-registry.json" # an untrusted working-tree copy
dispatch "$noreg" challenge
[ "$rc" -eq 0 ] && [ "$(cat "$log")" = "codex-review.sh [challenge]" ] ||
    fail "the registry-less base did not fall back to the built-in finder (rc $rc): $(cat "$log") $out"
grep -Fq 'no agent-registry.json at' <<<"$out" || fail "the missing-registry fallback is silent: $out"
dispatch "$noreg" challenge --finder codex-adversarial
[ "$rc" -eq 2 ] && [ ! -s "$log" ] && grep -Fq 'needs an agent-registry.json' <<<"$out" ||
    fail "an explicit finder was validated against the working tree (rc $rc): $out"
git -C "$noreg" checkout -q main
perl -0pi -e 's/finders = \["codex-adversarial"\]/finders = ["copilot-adversarial"]/' "$noreg/.devflow.toml"
git -C "$noreg" add .devflow.toml
git_t -C "$noreg" commit -qm 'test: a non-built-in finder with no registry'
git -C "$noreg" checkout -q feature
git_t -C "$noreg" rebase -q main
dispatch "$noreg" challenge
[ "$rc" -eq 2 ] && [ ! -s "$log" ] && grep -Fq "'copilot-adversarial' needs an agent-registry.json" <<<"$out" ||
    fail "a registry-dependent configured finder ran with no registry (rc $rc): $out"
rm -f "$noreg/agent-registry.json"

echo "==> no default branch: explicit --commit/--uncommitted run policy-free; a candidate policy is never trusted (#942 r1-5)"
remoteless="$tmp/remoteless"
git init -q -b develop "$remoteless"
mkdir -p "$remoteless/scripts" "$remoteless/$assets/lib"
cp "$work/scripts/codex-review.sh" "$remoteless/scripts/"
cp "$work/$assets/"{stage,finder}-review.sh "$remoteless/$assets/"
cp "$work/$assets/lib/review-scope.sh" "$remoteless/$assets/lib/"
printf 'one\n' >"$remoteless/app.txt"
git -C "$remoteless" add -A
git_t -C "$remoteless" commit -qm 'test: develop only'
printf 'two\n' >"$remoteless/app.txt"
git_t -C "$remoteless" commit -qam 'test: reviewed commit'
reviewed="$(git -C "$remoteless" rev-parse HEAD)"
printf 'three\n' >"$remoteless/app.txt"
dispatch "$remoteless" challenge --uncommitted
[ "$rc" -eq 0 ] && [ "$(cat "$log")" = "codex-review.sh [challenge] [--uncommitted]" ] ||
    fail "--uncommitted without a default branch did not run policy-free (rc $rc): $(cat "$log") $out"
dispatch "$remoteless" challenge --commit HEAD
[ "$rc" -eq 0 ] && [ "$(cat "$log")" = "codex-review.sh [challenge] [--commit] [$reviewed]" ] ||
    fail "--commit without a default branch did not run policy-free on the pinned SHA (rc $rc): $(cat "$log") $out"
dispatch "$remoteless" challenge
[ "$rc" -eq 2 ] && [ ! -s "$log" ] || fail "the auto scope ran with no base to read a policy from (rc $rc): $out"
cp "$repo/.devflow.toml" "$remoteless/.devflow.toml"
for scope in --uncommitted "--commit HEAD"; do
    # shellcheck disable=SC2086 # deliberate word-splitting of each case
    dispatch "$remoteless" challenge $scope
    [ "$rc" -eq 2 ] && [ ! -s "$log" ] && grep -Fq 'cannot govern its own review' <<<"$out" ||
        fail "a candidate .devflow.toml was trusted with no base ($scope, rc $rc): $out"
done
git -C "$remoteless" add .devflow.toml
git_t -C "$remoteless" commit -qm 'test: a committed candidate policy'
dispatch "$remoteless" challenge --commit HEAD
[ "$rc" -eq 2 ] && [ ! -s "$log" ] || fail "a committed candidate policy was trusted with no base (rc $rc): $out"

echo "==> a preview is refused, never run and never counted as a review (#942 r1-9)"
: >"$log"
rc=0
out="$(cd "$work" && STUB_LOG="$log" STUB_POLICY_COPY="$copy" FINDER_REVIEW_DRY_RUN=1 "./$assets/stage-review.sh" challenge \
    --finder copilot-adversarial 2>&1)" || rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$log" ] && grep -Fq 'a preview, which is not a review' <<<"$out" ||
    fail "a preview ran or counted as a review (rc $rc): $(cat "$log") $out"

echo "==> a multi-finder run stops when the review subject moves between finders (#942 r1-10)"
: >"$log"
rm -f "$work/moved.txt" "$work/moved.txt.done"
rc=0
out="$(cd "$work" && STUB_LOG="$log" STUB_POLICY_COPY="$copy" STUB_MUTATE="$work/moved.txt" "./$assets/stage-review.sh" challenge \
    --finder codex-adversarial --finder copilot-adversarial 2>&1)" || rc=$?
rm -f "$work/moved.txt" "$work/moved.txt.done"
[ "$rc" -eq 1 ] && [ "$(wc -l <"$log")" -eq 1 ] && grep -Fq 'the review subject changed while codex-adversarial ran' <<<"$out" ||
    fail "a moved subject was not detected before the next finder (rc $rc): $(cat "$log") $out"
# --commit is handed on as its SHA, the same subject for every finder.
dispatch "$work" challenge --commit HEAD --finder codex-adversarial --finder copilot-adversarial
[ "$rc" -eq 0 ] && [ "$(grep -c "\[--commit\] \[$(git -C "$work" rev-parse HEAD)\]" "$log")" -eq 2 ] ||
    fail "--commit was not pinned to one SHA for every finder (rc $rc): $(cat "$log")"

echo "==> usage errors run nothing"
for args in "--finder" "--finder Bad_Slug" "--focus" "--bogus" "--policy $tmp/absent.json"; do
    # shellcheck disable=SC2086 # deliberate word-splitting of each case
    dispatch "$work" challenge $args
    [ "$rc" -eq 2 ] && [ ! -s "$log" ] || fail "'challenge $args' did not refuse (rc $rc): $out"
done
dispatch "$work" nonesuch
[ "$rc" -eq 2 ] || fail "an unknown stage was accepted"

echo "==> both stages and every direct finder task run the sole tracked copies"
for name in stage finder; do
    path="$assets/$name-review.sh"
    [ -x "$repo/$path" ] && [ "$(git -C "$repo" ls-files -- "*/$name-review.sh" "$name-review.sh")" = "$path" ] ||
        fail "expected exactly one executable $name-review.sh at $path"
done
for mode in review challenge; do
    [ "$(yq -r ".tasks.$mode.cmds[]" "$repo/Taskfile.yml")" = "./$assets/stage-review.sh $mode {{.CLI_ARGS}}" ] ||
        fail "task $mode does not start the vendored stage runner"
    for tool in copilot coderabbit; do
        [ "$(yq -r ".tasks.\"$mode:$tool\".cmds[]" "$repo/Taskfile.yml")" = "./$assets/finder-review.sh $mode $tool {{.CLI_ARGS}}" ] ||
            fail "task $mode:$tool does not start the vendored finder runner"
    done
done

# Exercise the logical spelling even on Git versions that canonicalize it.
ln -s "$work" "$tmp/linked"
mkdir "$tmp/logical-bin"
cat >"$tmp/logical-bin/git" <<'GIT'
#!/usr/bin/env bash
if [ "$1" = -C ] && [ "${3:-} ${4:-}" = 'rev-parse --show-toplevel' ]; then
    echo "$LINKED_ROOT"
    exit 0
fi
exec "$REAL_GIT" "$@"
GIT
chmod +x "$tmp/logical-bin/git"
real_git="$(command -v git)"
REAL_GIT="$real_git" LINKED_ROOT="$tmp/linked" PATH="$tmp/logical-bin:$PATH" dispatch "$tmp/linked" challenge
[ "$rc" = 0 ] && grep -qF -- '[--finder-registry]' "$log" || fail "linked DevKit lost registry binding: $out"

echo "==> a flattened installation speaks the template Codex interface"
consumer="$tmp/consumer with spaces"
make_fixture "$consumer"
git -C "$consumer" checkout -q main
mkdir -p "$consumer/.claude/skills"
mv "$consumer/ai/skills/universal/dev-flow-support" "$consumer/.claude/skills/"
assets=.claude/skills/dev-flow-support/assets
cat >"$consumer/scripts/codex-review.sh" <<'CODEX'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG:?}"
[ "$#" = 5 ] && [ "$2" = --policy ] && [ "$4" = --finder ] || exit 9
cp "$3" "${STUB_POLICY_COPY:?}"
CODEX
git -C "$consumer" add -A
git_t -C "$consumer" commit -qm 'test: synced layout and strict Codex runner'
for pair in 'challenge codex-adversarial' 'review codex-verification'; do
    dispatch "$consumer" "${pair% *}"
    [ "$rc" = 0 ] && [ "$(wc -l <"$log")" -eq 1 ] && grep -q "^${pair% *} .* --finder ${pair#* }$" "$log" &&
        jq -e --arg stage "${pair% *}" --arg slug "${pair#* }" '.finder_models[$stage] | any(.finder == $slug)' "$copy" >/dev/null ||
        fail "wrong public Codex arguments for $pair: $out $(cat "$log")"
done
for missing in non-executable absent; do
    if [ "$missing" = absent ]; then
        rm "$consumer/scripts/codex-review.sh"
    else
        chmod -x "$consumer/scripts/codex-review.sh"
    fi
    dispatch "$consumer" challenge --finder copilot-adversarial --finder codex-adversarial
    [ "$rc" = 2 ] && [ ! -s "$log" ] && grep -Fq "$consumer/scripts/codex-review.sh" <<<"$out" ||
        fail "$missing Codex should stop the whole list before Copilot: $out $(cat "$log")"
done
dispatch "$consumer" challenge --finder copilot-adversarial
[ "$rc" = 0 ] && grep -q '^finder-review.sh ' "$log" || fail "Copilot required Codex: $out"

echo "stage-review dispatch OK"
