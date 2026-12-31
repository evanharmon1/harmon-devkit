#!/usr/bin/env bash
# test-run-record.sh — behavioral tests for run-record.mjs, the dev-flow v2
# run-record writer and slate lock (harmon-devkit#1296).
#
# Every case runs inside a temporary fixture repository: the writer resolves
# its state root from the current directory's Git common directory, and the
# Git environment is scrubbed first so a hook-exported GIT_DIR can never point
# it at a real clone's dev-flow-v2 tree.
#
# Run by task test:run-record (part of task test); scripts/test-skills.sh only
# checks that wiring.
set -euo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
writer="$asset_dir/run-record.mjs"
monitor="$asset_dir/../../orchestrate/assets/dev-flow-monitor.sh"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}

pass() {
    echo "  PASS: $1"
    return 0
}

command -v jq >/dev/null 2>&1 || fail "jq is required"
command -v git >/dev/null 2>&1 || fail "git is required"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/run-record.XXXXXX")"
tmp="$(cd "$tmp" && pwd -P)"
gate_document="$tmp/readiness-pass.json"
printf '%s\n' '{"status":"pass","condition":"ready","head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fingerprint":"fp"}' >"$gate_document"
# Background helpers (pointer-lock holders, racers, activators) start inside
# subshells, so they register their pids in a file: a failed assertion before
# a helper is released then cannot leak it (or its children) past the run. On
# success every helper has already been waited for, so nothing is killed.
track_background() { printf '%s\n' "$1" >>"$tmp/background.pids"; }
kill_tree() {
    local child
    for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child"; done
    kill "$1" 2>/dev/null || true
}
cleanup() {
    local status=$? pid
    if [ "$status" -ne 0 ] && [ -f "$tmp/background.pids" ]; then
        while IFS= read -r pid; do kill_tree "$pid"; done <"$tmp/background.pids"
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT

source_root="$(git -C "$asset_dir" rev-parse --show-toplevel)"
# Execute tools from a current, isolated Git root, independent of the outer branch.
tool_root="${tmp}/tool-root"
mkdir -p "$tool_root"
cp -R "${source_root}/ai" "$tool_root/ai"
cp "${source_root}/.devflow.toml" "${source_root}/agent-registry.json" "$tool_root/"
git init -q -b main "$tool_root"
git -C "$tool_root" add ai .devflow.toml agent-registry.json
git -C "$tool_root" -c user.name=test -c user.email=test@example.test commit -qm 'controlled executing tools'
git -C "$tool_root" update-ref refs/remotes/origin/main HEAD
git -C "$tool_root" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
asset_dir="$tool_root/ai/skills/universal/dev-flow-support/assets"
writer="$asset_dir/run-record.mjs"
monitor="$asset_dir/../../orchestrate/assets/dev-flow-monitor.sh"

# Capacity reads remain offline; these lifecycle fixtures carry no live claims
# or open deliveries. Capacity boundary behavior lives in test:provision-lane.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
if [ -n "${RUN_RECORD_STAGE_STATE:-}" ]; then
    case "$1:$2" in
    issue:view)
        jq -n --slurpfile labels "$RUN_RECORD_STAGE_STATE" '{state:"OPEN",labels:($labels[0]|map({name:.})),closedByPullRequestsReferences:[]}'
        ;;
    pr:list) printf '[]\n' ;;
    issue:edit)
        jq -r '.stage_transitions[-1].stage' "$RUN_RECORD_STAGE_RUN" >"$RUN_RECORD_STAGE_STATE.observed"
        [ "${RUN_RECORD_STAGE_FAIL:-0}" != 1 ] || exit 42
        printf '[]\n' >"$RUN_RECORD_STAGE_STATE"
        ;;
    *) exit 99 ;;
    esac
    exit 0
fi
if [ "$1" = "issue" ]; then
    printf '%s\n' '{"state":"OPEN","labels":[]}'
elif [ "$1" = "label" ] && [ "$2" = "list" ]; then
    printf '[]\n'
elif [ "$1" = "api" ]; then
    api_path=""
    for arg in "$@"; do
        case "$arg" in
        repos/example/repo/issues/334 | repos/example/repo/issues/334/comments | repos/example/repo/issues/334/timeline | \
            repos/owner/b/issues/7 | repos/owner/b/issues/7/comments | repos/owner/b/issues/7/timeline)
            api_path="$arg"
            ;;
        esac
    done
    case "$api_path" in
    repos/example/repo/issues/334 | repos/owner/b/issues/7)
        printf '%s\n' '{"state":"open","labels":[],"assignees":[]}'
        ;;
    repos/example/repo/issues/334/comments | repos/example/repo/issues/334/timeline | \
        repos/owner/b/issues/7/comments | repos/owner/b/issues/7/timeline)
        printf '[]\n'
        ;;
    *)
        printf '{"state":"%s","headRefOid":"%s","labels":[]}\n' "${RUN_RECORD_PR_STATE:-MERGED}" "${RUN_RECORD_PR_HEAD:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}"
        ;;
    esac
else
    printf '{"state":"%s","headRefOid":"%s","labels":[]}\n' "${RUN_RECORD_PR_STATE:-MERGED}" "${RUN_RECORD_PR_HEAD:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}"
fi
GH
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

# plan-revise calls the existing restoration helper at its supported boundary.
# This test verifies that resolved claim inputs are passed without doing any
# external claim writes; the helper's transaction semantics are covered by its
# dedicated suite.
claim_record_file="$tmp/retained-claim-record.md"
claim_registry_snapshot="$tmp/retained-claim-registry.json"
claim_transaction_log="$tmp/claim-transaction-calls.log"
printf '%s\n' 'Claiming — starting implementation on branch 334-l (session fixture).' >"$claim_record_file"
printf '%s\n' '{"families":[{"slug":"gpt"}]}' >"$claim_registry_snapshot"
: >"$claim_transaction_log"
export RUN_RECORD_CLAIM_TXN_LOG="$claim_transaction_log"
cat >"$tool_root/ai/skills/universal/claim/assets/claim-transaction.sh" <<'CLAIM_TXN'
#!/usr/bin/env bash
set -euo pipefail
{
    printf 'restore'
    for arg in "$@"; do printf ' %s' "$arg"; done
    printf '\n'
} >>"${RUN_RECORD_CLAIM_TXN_LOG:?}"
CLAIM_TXN
chmod +x "$tool_root/ai/skills/universal/claim/assets/claim-transaction.sh"

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

repo="$tmp/repo"
git init -q -b main "$repo"
git -C "$repo" config user.name t
git -C "$repo" config user.email t@t
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
printf '{"trusted_orchestrator_actor_ids": [12345]}\n' >"$repo/agent-registry.json"
git -C "$repo" add agent-registry.json
git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m registry

# The public writer's canonical checker resolves its helper from the physical
# writer path. Seed the unmodified runtime closure before any reviewed head so
# freshness, registry lookup, and the carry graph use one fixture repository.
fixture_support="$repo/ai/skills/universal/dev-flow-support"
fixture_integrate="$repo/ai/skills/universal/integrate"
mkdir -p "$fixture_support" "$fixture_integrate" "$repo/ai"
cp -R "$asset_dir" "$fixture_support/assets"
cp -R "$asset_dir/../../integrate/assets" "$fixture_integrate/assets"
# The validator defaults to its vendored schema copy, but preserve the
# authoring schemas too so every module-relative validation dependency remains
# available without replacing this fixture's intentionally local registry.
cp -R "$asset_dir/../../../../schemas" "$repo/ai/schemas"
git -C "$repo" add ai/schemas ai/skills/universal/dev-flow-support/assets ai/skills/universal/integrate/assets
git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "test: seed integration runtime fixture"
capture_writer="$fixture_support/assets/run-record.mjs"
# Guarded activation requires a known, current default-branch tip (#1722).
git -C "$repo" update-ref refs/remotes/origin/main HEAD
git -C "$repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
state="$repo/.git/dev-flow-v2"

# The state root must be this fixture's, never the clone running the test.
resolved="$(cd "$repo" && git rev-parse --path-format=absolute --git-common-dir)"
[ "$resolved" = "$repo/.git" ] || fail "fixture common dir resolved to $resolved"

new_record() {
    local run_id="$1"
    mkdir -p "$state/runs/$run_id"
    jq -n --arg id "$run_id" '{
      schema: 2, run_id: $id, initiated_by: "human",
      dispatch_admission: {slate: "fixture", working: 1, in_flight: 1, at: "2026-01-01T00:00:00Z"},
      started_at: "2026-01-01T00:00:00Z",
      stage_transitions: [{stage: "kickoff", entered_at: "2026-01-01T00:00:00Z"}],
      interventions: [], outcome: null, pr: null,
      evidence_comments: [], evidence_registrations: [], pr_bindings: [],
      outcome_transitions: [], settlements: [], promotion: null, receipts: []
    }' >"$state/runs/$run_id/run.json"
}

new_run() {
    local run_id="$1" branch active_state registry_revision
    new_record "$run_id"
    printf 'fixture\n' >"$state/runs/$run_id/owner-slate"
    branch="fixture-$run_id"
    active_state="$("$monitor" active-path --branch "$branch" --repo-root "$repo")"
    registry_revision="$(git -C "$repo" rev-parse HEAD)"
    "$monitor" activate --active-state "$active_state" --run-id "$run_id" --branch "$branch" \
        --expected-predecessor absent --expected-generation 0 --registry-revision "$registry_revision" \
        --writer feature-owner --repo-root "$repo" >/dev/null
    rm "$state/runs/$run_id/owner-slate"
}

# Capture acquisition stdout; never recover tokens from status or the lock file.
token_for() { cat "$tmp/token-$1" 2>/dev/null || true; }
pointer_for_run() { "$monitor" active-path --branch "fixture-$1" --repo-root "$repo"; }
# bind_advance RUN FROM — print, one per line, the advance binding for RUN's
# open FROM stage (harmon-devkit#958): its run.json digest and the generation
# of its branch's active pointer. Binds an unbound fixture run to fixture-RUN.
bind_advance() {
    local dir="$state/runs/$1" branch pointer
    [ -f "$dir/branch.json" ] || printf '{"branch":"fixture-%s"}\n' "$1" >"$dir/branch.json"
    branch="$(jq -r .branch "$dir/branch.json")"
    pointer="$("$monitor" active-path --branch "$branch" --repo-root "$repo")"
    printf '%s\n' --from-stage "$2" --record-digest "sha256:$(sha256_file "$dir/run.json")" --generation "$(jq -r .generation "$pointer")"
}
# advance_bound RUN FROM CMD... — run the advance CMD with RUN's binding
# appended. A fixture whose branch.json is absent, or names a branch whose
# active pointer is not this run's, is bound to its activated fixture-RUN
# branch for this one call only; its branch.json is restored byte for byte.
advance_bound() {
    local run_id="$1" from="$2" dir="$state/runs/$1" saved="" rc=0 binding line pointer
    shift 2
    if [ -f "$dir/branch.json" ]; then
        saved="$tmp/branch-binding.$run_id"
        cp "$dir/branch.json" "$saved"
        pointer="$("$monitor" active-path --branch "$(jq -r .branch "$dir/branch.json")" --repo-root "$repo")"
        jq -e --arg run "$run_id" '.run_id == $run' "$pointer" >/dev/null 2>&1 || rm "$dir/branch.json"
    fi
    binding=()
    while IFS= read -r line; do binding+=("$line"); done < <(bind_advance "$run_id" "$from")
    "$@" "${binding[@]}" || rc=$?
    if [ -n "$saved" ]; then mv "$saved" "$dir/branch.json"; else rm -f "$dir/branch.json"; fi
    return "$rc"
}

# Replace this repo's [stage.integration] reviewer declaration (the per-reviewer
# `finder = [ ... ]` table or a legacy `finders = [...]` line) with the given
# text on stdin-to-stdout, so each profile states exactly the finders it models
# instead of inheriting whatever reviewers the repository currently configures.
fixture_integration_finders() {
    REPLACEMENT="$1" awk '
        /^\[stage\.integration\]$/ { in_int = 1; print; print ENVIRON["REPLACEMENT"]; next }
        in_int && /^\[/ { in_int = 0 }
        in_int && /^finder = \[$/ { skipping = 1; next }
        skipping { if ($0 == "]") skipping = 0; next }
        in_int && /^finders[[:space:]]*=/ { next }
        { print }
    '
}

# Null-cycle admission consumes a complete resolved projection. Build fixture
# projections through the production reader rather than hand-authoring a
# partial object that can accidentally turn review off.
resolve_fixture_policy() {
    local destination="$1" integration="$2" trigger="${3:-after-ci}" profile="${4:-}" source="$tmp/resolved-policy.toml"
    local policy_source="$asset_dir/../../../../../.devflow.toml" replacement
    case "$profile" in
    optional-codex)
        replacement='finders = ["codex-cloud"]
finder = [{ id = "codex-cloud", gates = false, budget = 1 }]'
        ;;
    optional-codex-required-copilot)
        replacement='finders = ["codex-cloud", "copilot-cloud"]
finder = [{ id = "codex-cloud", gates = false, budget = 1 }, { id = "copilot-cloud", gates = true, budget = 1 }]'
        ;;
    *)
        replacement='finders = ["codex-cloud"]'
        ;;
    esac
    sed -E "s/^[[:space:]]*integration[[:space:]]*=[[:space:]]*[0-9]+/integration = $integration/;s/^[[:space:]]*review_trigger[[:space:]]*=[[:space:]]*\"after-ci\"/review_trigger = \"$trigger\"/" \
        "$policy_source" | fixture_integration_finders "$replacement" >"$source"
    # List real Taskfile targets from the source checkout; executing tools stay isolated.
    node "$asset_dir/devflow-policy.mjs" resolve --policy "$source" --registry "$asset_dir/../../../../../agent-registry.json" \
        --taskfile-dir "$source_root" --json >"$destination"
}
acquire() {
    local slate="$1" session="$2"
    shift 2
    (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for "$slate")" node "$writer" lock acquire --slate "$slate" --session "$session" "$@") >"$tmp/new-token"
    if [ -s "$tmp/new-token" ]; then cp "$tmp/new-token" "$tmp/token-$slate"; fi
}

# rr SESSION ARGS... — run the writer as SESSION on slate "s1" from the fixture.
rr() {
    local session="$1"
    shift
    (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s1)" node "$writer" "$@" --slate s1 --session "$session")
}

expect_refused() {
    local label="$1" pattern="$2"
    shift 2
    local output rc=0
    output="$("$@" 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || fail "$label: expected refusal (exit 1), got $rc: $output"
    grep -qF -- "$pattern" <<<"$output" || fail "$label: refusal did not mention '$pattern': $output"
}

expect_usage() {
    local label="$1" pattern="$2"
    shift 2
    local output rc=0
    output="$("$@" 2>&1)" || rc=$?
    [ "$rc" -eq 2 ] || fail "$label: expected usage error (exit 2), got $rc: $output"
    grep -qF -- "$pattern" <<<"$output" || fail "$label: usage error did not mention '$pattern': $output"
}

no_candidates() {
    if [ -n "$(find "$state" -name '*.candidate.*')" ]; then
        fail "$1: a candidate file was left behind"
    fi
}

run="$state/runs/run-a/run.json"
new_run run-a

# write_plan SLATE ISSUE:RUN... — a schema-valid one-revision plan: each
# issue in its own wave with one lane (fence and candidate file f/<issue>.txt).
write_plan() {
    local slate="$1"
    shift
    mkdir -p "$state/slates/$slate"
    PLAN_SLATE="$slate" PLAN_LANES="$*" PLAN_WRITER="$writer" PLAN_REVIEWER_TIER="${PLAN_REVIEWER_TIER:-frontier}" PLAN_ISSUE_ORIGIN="${PLAN_ISSUE_ORIGIN:-https://example.test}" node --input-type=module -e '
      const { chainDigest } = await import(process.env.PLAN_WRITER)
      const entries = process.env.PLAN_LANES.split(" ").map((pair) => pair.split(":"))
      const policy = {
        rigor: "deep", rigor_source: "default",
        caps: { challenge: 1, review: 1, integration: 1, remediation: 1, min_rounds: 1, wall_clock_min: 60 },
        breadth: { max_agent_runs: 20, max_parallel_agents: 1 },
        strategy: "plan", strategy_source: "default",
        role_tiers: { orchestrator: "apex", implementer: "frontier", challenger: "apex", reviewer: process.env.PLAN_REVIEWER_TIER, integrator: "economy" },
        operator_pins: [],
      }
      const plan = {
        base_sha: "a".repeat(40), policy,
        dispatcher: { kind: "interactive", parallel_cap: 1, foreman_max_parallel: null },
        issues: entries.map(([n]) => ({ number: Number(n), title: `Issue ${n}`, url: `${process.env.PLAN_ISSUE_ORIGIN}/issues/${n}`,
          verdict: "valid", candidate_files: [`f/${n}.txt`], blocked_by: [] })),
        overlaps: [],
        waves: entries.map(([n], i) => ({ number: i + 1, issues: [Number(n)] })),
        lanes: entries.map(([n, run], i) => ({ lane: `l${n}`, issue: Number(n), wave: i + 1, branch: `${n}-l`,
          run_id: run, fence: [{ path: `f/${n}.txt` }], expansions: [] })),
      }
      const at = "2026-01-01T00:00:00Z", reason = "fixture plan"
      const digest = chainDigest({ seq: 0, plan, at, reason }, "genesis")
      process.stdout.write(JSON.stringify({ schema: 1, slate_id: process.env.PLAN_SLATE,
        revisions: [{ seq: 0, prev_digest: "genesis", digest, at, reason, plan }] }, null, 2) + "\n")
    ' >"$state/slates/$slate/plan.json"
    node "$asset_dir/validate-result-schemas.mjs" plan "$state/slates/$slate/plan.json" >/dev/null ||
        fail "fixture plan for $slate is invalid"
}

lock_scope() {
    jq -r '.session + ":" + (.milestone|tostring) + ":" + (.issues|map(tostring)|join(","))' "$state/locks/$1.json"
}

# Reservation scans use the latest snapshot of each locked slate. A broken
# historical digest must still fail a full read but cannot hide a current ID.
node --input-type=module - "$writer" "$tmp/admission" "$tool_root/ai/schemas/fixtures/plan/valid/retained-pending-lane.json" <<'NODE'
import assert from 'node:assert/strict'
import { mkdirSync, readFileSync, rmdirSync, unlinkSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'

const [writer, root, fixture] = process.argv.slice(2)
const { acquireSlateLock, assertRunIdsAvailable, chainDigest, currentPlan, Refusal, withMutex } = await import(writer)
const slate = 'locked-admission-fixture'
const file = join(root, 'slates', slate, 'plan.json')
const admit = (runId) => withMutex(join(root, 'dispatch'), () =>
  assertRunIdsAvailable(root, 'unrelated-slate', new Set([runId])))
mkdirSync(dirname(file), { recursive: true })
acquireSlateLock({ root, slate, session: 'alice', issues: [935, 936], create: true })
assert.doesNotThrow(() => admit('run-unrelated'), 'a pre-genesis lock has no run IDs')

const valid = { ...JSON.parse(readFileSync(fixture, 'utf8')), slate_id: slate }
writeFileSync(file, JSON.stringify(valid))
assert.doesNotThrow(() => currentPlan(root, slate), 'the initial fixture is a fully valid plan')

const brokenHistory = (document) => {
  delete document.revisions[0].plan.issues
}
// Recompute the digest so projection tests reach the intended shape check.
const editLatestPlan = (edit) => (document) => {
  const latest = document.revisions.at(-1)
  const { seq, plan, at, reason, prev_digest } = latest
  edit(plan)
  latest.digest = chainDigest({ seq, plan, at, reason }, prev_digest)
}
// Build raw JSON to exercise digest recursion after a successful parse.
const deeplyNested = '['.repeat(20_000) + 'null' + ']'.repeat(20_000)
const cases = [
  { name: 'live run ID collision', runId: 'run-936-fences',
    edit: (document) => { document.revisions.pop() }, collision: 'fences' },
  { name: 'unrelated admission beside corrupt history', runId: 'run-unrelated',
    edit: brokenHistory, invalidHistory: true },
  { name: 'unrelated admission beside a corrupt previous digest', runId: 'run-unrelated',
    edit: (document) => { document.revisions[0].digest = '0'.repeat(64) }, invalidHistory: true },
  { name: 'unrelated admission beside a missing previous revision', runId: 'run-unrelated',
    edit: (document) => { document.revisions[0] = null }, invalidHistory: true },
  { name: 'historical-only ID beside corrupt history', runId: 'run-936-fences', edit: brokenHistory },
  { name: 'retained run ID collision beside corrupt history', runId: 'run-935-plan',
    edit: brokenHistory, collision: 'planning' },
  { name: 'unrelated ID beside unparseable plan', runId: 'run-unrelated',
    source: '{"revisions":[', refusal: 'plan is not valid JSON' },
  { name: 'unrelated ID beside non-array revisions', runId: 'run-unrelated',
    edit: (document) => { document.revisions = {} }, refusal: 'plan has no latest revision' },
  { name: 'unrelated ID beside non-array live lanes', runId: 'run-unrelated',
    edit: editLatestPlan((plan) => { plan.lanes = {} }),
    refusal: 'latest revision has invalid lanes or retained_lanes' },
  { name: 'unrelated ID beside malformed latest projection', runId: 'run-unrelated',
    edit: (document) => { document.revisions.at(-1).plan.retained_lanes = null },
    refusal: 'latest revision has invalid lanes or retained_lanes' },
  { name: 'unrelated ID beside an undigestable latest revision', runId: 'run-unrelated',
    source: `{"schema":1,"slate_id":${JSON.stringify(slate)},"revisions":[{"plan":{"lanes":[],"deep":${deeplyNested}}}]}`,
    refusal: 'cannot digest latest revision' },
  { name: 'valid-looking replacement of a reserved ID', runId: 'run-935-plan',
    edit: (document) => { document.revisions.at(-1).plan.retained_lanes[0].lane.run_id = 'run-other' },
    refusal: 'latest revision digest does not match its content' },
  { name: 'unsupported plan schema', runId: 'run-unrelated',
    edit: (document) => { document.schema = 2 }, refusal: 'plan schema is 2, expected 1' },
  { name: 'plan copied from a different slate', runId: 'run-unrelated',
    edit: (document) => { document.slate_id = 'different-slate' },
    refusal: `plan records slate_id "different-slate", not ${slate}` },
  { name: 'missing lane name in an intact revision', runId: 'run-unrelated',
    edit: editLatestPlan((plan) => { delete plan.retained_lanes[0].lane.lane }),
    refusal: 'latest revision has a missing or invalid lane name' },
  { name: 'numeric run ID in an intact revision', runId: 'run-unrelated',
    edit: editLatestPlan((plan) => { plan.retained_lanes[0].lane.run_id = 935 }),
    refusal: 'lane planning has an invalid run_id 935' },
  { name: 'unsafe run ID among valid live lanes is not skipped', runId: 'run-936-fences',
    edit: (document) => {
      document.revisions.pop()
      editLatestPlan((plan) => { plan.lanes[0].run_id = '.' })(document)
    }, refusal: 'lane planning has an invalid run_id "."' },
  { name: 'retained run ID beside a directory at the plan path', runId: 'run-935-plan',
    directory: true, refusal: 'cannot read plan (EISDIR)' },
]
for (const { name, runId, edit, source, collision, refusal, invalidHistory, directory } of cases) {
  const document = structuredClone(valid)
  edit?.(document)
  writeFileSync(file, source ?? JSON.stringify(document))
  if (directory) {
    unlinkSync(file)
    mkdirSync(file)
  }
  if (invalidHistory) assert.throws(() => currentPlan(root, slate), /failed `plan` validation/, name)
  if (collision) {
    assert.throws(() => admit(runId), new Refusal(`run ${runId} is reserved by locked slate ${slate} (lane ${collision})`), name)
  } else if (refusal) {
    assert.throws(() => admit(runId), (error) => error instanceof Refusal &&
      error.message.includes(`locked slate ${slate} (${file})`) && error.message.includes(refusal), name)
  } else {
    assert.doesNotThrow(() => admit(runId), name)
  }
  if (directory) rmdirSync(file)
}
NODE
pass "run-id admission projects current reservations and names a locked slate with unreadable reservations"

# -- runs are written only as lanes of the locked slate's plan ---------------
expect_refused "write without a plan" "lock acquire" \
    rr alice transition --run-id run-a --stage claim --exit kicked --at 2026-01-01T00:01:00Z
pass "a run write for a slate with no plan is refused"

acquire s1 alice --milestone 7 --issues 11,12
token="$(token_for s1)"
[[ "$token" =~ ^[0-9a-f]{64}$ ]] || fail "acquire did not print one random token line"
digest="$(printf '%s' "$token" | sha256_file /dev/stdin)"
[ "$(jq -r '.owner_token_digest' "$state/locks/s1.json")" = "$digest" ] || fail "lock did not record the token digest"
[[ "$(cat "$state/locks/s1.json")" != *"$token"* ]] || fail "lock contains the plaintext token"
# A later, separate process receives the literal token, with no inherited shell state.
env -u RUN_RECORD_OWNER_TOKEN bash -c 'cd "$1" && node "$2" lock acquire --slate s1 --session alice --owner-token "$3"' _ "$repo" "$writer" "$token" >"$tmp/later-acquire.out"
[ ! -s "$tmp/later-acquire.out" ] || fail "later process unexpectedly minted another token"
cp "$state/locks/s1.json" "$tmp/valid-lock.json"
jq '.owner_token_digest = "invalid"' "$tmp/valid-lock.json" >"$state/locks/s1.json"
expect_refused "malformed digest" "slate lock is malformed" \
    rr alice transition --owner-token "$token" --run-id run-a --stage claim --exit k
cp "$tmp/valid-lock.json" "$state/locks/s1.json"
expect_refused "wrong token explains reuse before recovery" \
    "pass the token from the original lock acquire output with --owner-token; only if the token is truly lost" \
    rr alice transition --owner-token wrong --run-id run-a --stage claim --exit k
expect_refused "same-name wrong token" "owner token does not match" \
    rr alice transition --owner-token wrong --run-id run-a --stage claim --exit k
expect_refused "same-name missing token" "owner token does not match" \
    env -u RUN_RECORD_OWNER_TOKEN bash -c "cd '$repo' && node '$writer' lock acquire --slate s1 --session alice"
expect_refused "same-name release missing token" "owner token does not match" \
    env -u RUN_RECORD_OWNER_TOKEN bash -c "cd '$repo' && node '$writer' lock release --slate s1 --session alice"
status="$(cd "$repo" && node "$writer" lock status --slate s1)"
[[ "$status" != *"$token"* ]] || fail "status logged the owner token"
acquire s1 alice --milestone 7 --issues 11,12
[ ! -s "$tmp/new-token" ] || fail "reacquisition printed the token twice"
expect_refused "same-name write missing token" "owner token does not match" \
    rr alice transition --owner-token '' --run-id run-a --stage claim --exit k
expect_refused "same-name side-effect wrong token" "owner token does not match" \
    rr alice receipt --owner-token wrong --run-id run-a --pass missing.json
expect_refused "same-name release wrong token" "owner token does not match" \
    bash -c "cd '$repo' && node '$writer' lock release --slate s1 --session alice --owner-token wrong"
expect_refused "same-name overlapping slate" "issue(s) 11 are already locked" \
    bash -c "cd '$repo' && node '$writer' lock acquire --slate duplicate --session alice --issues 11"
pass "a tokenized lock refuses a same-name non-owner, and prints its token only once"
[ "$(lock_scope s1)" = "alice:7:11,12" ] || fail "lock does not record session, milestone and issue set"
pass "before a plan exists, the lock records the given milestone and issue set"

write_plan s1 11:run-a 12:run-b 13:run-c 14:run-d
cp "$run" "$tmp/run-a-unplanned.json"
expect_refused "plan outside the reservation" "names issue(s) 13, 14 outside the reserved scope" \
    rr alice transition --run-id run-a --stage claim --exit kicked --at 2026-01-01T00:01:00Z
cmp -s "$run" "$tmp/run-a-unplanned.json" || fail "a write under an unreserved plan changed run.json"
pass "a canonical plan naming issues outside the reserved scope refuses every write"

acquire s1 alice --issues 11,12,13,14
[ "$(lock_scope s1)" = "alice:7:11,12,13,14" ] || fail "widening the reservation did not record the new issue set"
pass "lock acquire --issues widens the reservation, keeping the recorded milestone"

expect_refused "attribution on an unowned record" "existing owned run" \
    rr alice escaped-defect --run-id run-a --introducing-pr 123 --missed-stage challenge --finder bot --class stale-cache
[ ! -e "$state/runs/run-a/owner-slate" ] || fail "attribution claimed an unowned run"
cmp -s "$run" "$tmp/run-a-unplanned.json" || fail "attribution changed an unowned record"

new_run run-z
cp "$state/runs/run-z/run.json" "$tmp/run-z.json"
expect_refused "run outside the plan" "run run-z is not a lane in any revision of slate s1's plan" \
    rr alice transition --run-id run-z --stage claim --exit kicked --at 2026-01-01T00:01:00Z
cmp -s "$state/runs/run-z/run.json" "$tmp/run-z.json" || fail "a refused foreign run changed its record"
pass "a write naming a run that is not a lane of the locked slate's plan is refused, record unchanged"

expect_refused "reservation narrower than the plan" "names issue(s) 12, 13, 14 outside the reserved scope" \
    bash -c "cd '$repo' && node '$writer' lock acquire --slate s1 --session alice --owner-token \"$(token_for s1)\" --issues 11"
[ "$(lock_scope s1)" = "alice:7:11,12,13,14" ] || fail "a refused narrowing changed the lock"
pass "--issues that would leave plan issues unreserved are refused"

# -- attributable cap authorizations use the same validated writer ----------
instruction=$'Please run review round 2.
Keep the resolved cap unchanged.'
rr alice authorize-cap --run-id run-a --stage review --round 2 --actor maintainer \
    --instruction "$instruction" --at 2026-01-01T00:00:30Z >/dev/null
jq -e --arg instruction "$instruction" '.cap_authorizations == [{stage:"review",round:2,actor:"maintainer",instruction:$instruction,at:"2026-01-01T00:00:30Z"}]' "$run" >/dev/null ||
    fail "authorization did not retain all fields verbatim"
cp "$run" "$tmp/auth-before.json"
expect_refused "duplicate authorization" "duplicates cap_authorizations" \
    rr alice authorize-cap --run-id run-a --stage review --round 2 --actor maintainer --instruction again
cmp -s "$run" "$tmp/auth-before.json" || fail "duplicate authorization changed run.json"
for field in stage round actor instruction; do
    args=(--stage challenge --round 2 --actor maintainer --instruction authorize)
    case "$field" in
    stage) args[1]=remediation ;;
    round) args[3]=0 ;;
    actor) args[5]=' ' ;;
    instruction) args[7]=' ' ;;
    esac
    expect_refused "malformed authorization $field" "malformed entry" \
        rr alice authorize-cap --run-id run-a "${args[@]}"
    cmp -s "$run" "$tmp/auth-before.json" || fail "malformed $field changed run.json"
done
expect_refused "foreign-session authorization" "alice" \
    rr bob authorize-cap --run-id run-a --stage challenge --round 2 --actor maintainer --instruction authorize
cmp -s "$run" "$tmp/auth-before.json" || fail "foreign session changed run.json"
no_candidates authorization
pass "authorization preserves attribution, refuses duplicates/malformed entries and enforces session ownership atomically"

# -- transitions -----------------------------------------------------------
rr alice transition --run-id run-a --stage claim --exit "resolved" --at 2026-01-01T00:01:00Z >/dev/null
[ "$(jq -r '.stage_transitions | map(.stage) | join(",")' "$run")" = "kickoff,claim" ] || fail "claim transition not recorded"
[ "$(jq -r '.stage_transitions[0].exit' "$run")" = "resolved" ] || fail "previous stage exit not recorded"
[ "$(jq -c '.receipts' "$run")" = '[{"kind":"transition","stage":"claim","entered_at":"2026-01-01T00:01:00Z"}]' ] ||
    fail "transition did not append its matching receipt"
pass "transition appends the stage and its receipt, and closes the previous exit"

# A digest is optional for old records, but exact when present (#955).
receipt_fixture="$repo/ai/schemas/fixtures/run.schema/valid/receipts-transition-pass.json"
node "$asset_dir/validate-result-schemas.mjs" run "$receipt_fixture" --no-adjudications >/dev/null ||
    fail "legacy pass receipt was refused"
jq '.receipts[-1].digest = ("sha256:" + ("a"*64))' "$receipt_fixture" >"$tmp/digested.json"
node "$asset_dir/validate-result-schemas.mjs" run "$tmp/digested.json" --no-adjudications >/dev/null ||
    fail "valid receipt digest was refused"
jq '.receipts[-1].digest = "sha256:abc"' "$receipt_fixture" >"$tmp/bad-digest.json"
if node "$asset_dir/validate-result-schemas.mjs" run "$tmp/bad-digest.json" --no-adjudications >/dev/null 2>&1; then
    fail "a truncated pass digest was accepted"
fi
pass "legacy and digested confidence receipts validate, malformed digests do not"

# Admission uses both this round's peer heads and every round's finding IDs.
(
    repo="$tool_root"
    state="$repo/.git/dev-flow-v2"
    git -C "$repo" branch fixture-run-peers HEAD
    new_run run-peers
    write_plan s-peers 900956:run-peers
    acquire s-peers alice
    dir="$state/runs/run-peers"
    head="$(git -C "$repo" rev-parse HEAD)"
    echo '{"stages":{"challenge":{"finders":["codex-adversarial","copilot-adversarial"]}}}' >"$dir/policy.json"
    peer_write() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-peers)" node "$writer" "$@" --slate s-peers --session alice --run-id run-peers) >/dev/null; }
    for stage in claim implement verify challenge; do
        peer_write transition --stage "$stage" --exit fixture --at 2026-01-01T00:01:00Z
    done
    fixtures="$repo/ai/schemas/fixtures/result.challenger.schema/valid"
    jq --arg head "$head" '.run.run_id = "run-peers" | .head = $head | .payload.reviewed_head = $head |
        .produced_at = "2026-01-01T00:02:00Z"' "$fixtures/empty-findings.json" >"$tmp/first-peer.json"
    jq '.payload.finder = "copilot-adversarial"' "$tmp/first-peer.json" >"$tmp/second-peer.json"
    peer_write receipt --pass "$tmp/first-peer.json"
    first="$dir/passes/challenge-r1-codex-adversarial.json"
    jq --slurpfile source "$fixtures/single-finding-null-line.json" '
        .payload |= (.findings = $source[0].payload.findings | .counts = $source[0].payload.counts |
        .attack_scenarios = $source[0].payload.attack_scenarios |
        .findings[0].id = "challenge-r1-codex-adversarial-1" | .attack_scenarios[1].finding_id = .findings[0].id)' \
        "$tmp/first-peer.json" >"$tmp/changed-ids.json"
    jq '.head = ("b"*40) | .payload.reviewed_head = .head' "$tmp/first-peer.json" >"$tmp/changed-head.json"
    refuse_replaced_peer() {
        local replacement="$1" candidate="$2" name="$3"
        cp "$dir/run.json" "$tmp/before-peer.json"
        cp "$replacement" "$first"
        node "$asset_dir/validate-result-schemas.mjs" envelope "$first" >/dev/null || fail "invalid replacement fixture"
        expect_refused "replaced peer before $name" "pass digest mismatch for challenge-r1-codex-adversarial" \
            peer_write receipt --pass "$candidate"
        cmp -s "$dir/run.json" "$tmp/before-peer.json" && [ ! -e "$dir/passes/$name.json" ] &&
            [ -z "$(find "$dir" \( -name '.input.*' -o -name '.context.*' -o -name '*.candidate.*' \) -print)" ] ||
            fail "a refused $name changed the run or left admission files"
        cp "$tmp/first-peer.json" "$first"
    }
    refuse_replaced_peer "$tmp/changed-ids.json" "$tmp/second-peer.json" challenge-r1-copilot-adversarial
    refuse_replaced_peer "$tmp/changed-head.json" "$tmp/second-peer.json" challenge-r1-copilot-adversarial
    peer_write receipt --pass "$tmp/second-peer.json"
    jq -n --arg head "$head" '{schema:2,run_id:"run-peers",stage:"challenge",round:1,reviewed_head:$head,adjudications:[]}' >"$tmp/peers-adj.json"
    peer_write adjudicate --file "$tmp/peers-adj.json"
    jq '.payload.round = 2' "$tmp/first-peer.json" >"$tmp/next-peer.json"
    refuse_replaced_peer "$tmp/changed-ids.json" "$tmp/next-peer.json" challenge-r2-codex-adversarial
    peer_write receipt --pass "$tmp/next-peer.json"
    cmp -s "$tmp/next-peer.json" "$dir/passes/challenge-r2-codex-adversarial.json" &&
        jq -e '[.receipts[] | select(.kind == "pass")] | length == 3' "$dir/run.json" >/dev/null ||
        fail "restoring the peer did not allow a clean retry"
    (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-peers)" node "$writer" lock release --slate s-peers --session alice) >/dev/null
    pass "new receipts reject replaced peer heads and finding IDs and succeed after restoration"
)

# A directive reopens challenge after a pass in round 1 and a failure without
# a pass in round 2. The receipt must locate the failure before the reopening.
(
    repo="$tool_root"
    state="$repo/.git/dev-flow-v2"
    git -C "$repo" branch fixture-run-cut HEAD
    new_run run-cut
    write_plan s-cut 900955:run-cut
    acquire s-cut alice
    dir="$state/runs/run-cut"
    head="$(git -C "$repo" rev-parse HEAD)"
    echo '{"branch":"fixture-run-cut"}' >"$dir/branch.json"
    echo '{"stages":{"challenge":{"finders":["codex-adversarial"]},"review":{"finders":["codex-verification"]}}}' >"$dir/policy.json"
    cut_write() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-cut)" node "$writer" "$@" --slate s-cut --session alice --run-id run-cut) >/dev/null; }
    for stage in claim implement verify challenge; do
        cut_write transition --stage "$stage" --exit fixture --at 2026-01-01T00:01:00Z
    done
    jq --arg head "$head" '.run.run_id = "run-cut" | .head = $head | .payload.reviewed_head = $head |
        .produced_at = "2026-01-01T00:02:00Z"' \
        "$repo/ai/schemas/fixtures/result.challenger.schema/valid/empty-findings.json" >"$tmp/cut-pass.json"
    cut_write receipt --pass "$tmp/cut-pass.json"
    jq -n --arg head "$head" '{schema:2,run_id:"run-cut",stage:"challenge",round:1,reviewed_head:$head,adjudications:[]}' >"$tmp/cut-adj.json"
    cut_pass="$dir/passes/challenge-r1-codex-adversarial.json"
    cut_adj="$dir/adjudications/challenge-r1.json"
    jq '.producer.model = "replacement"' "$tmp/cut-pass.json" >"$cut_pass"
    expect_refused "replacement before adjudication" "pass digest mismatch" cut_write adjudicate --file "$tmp/cut-adj.json"
    [ ! -e "$cut_adj" ] || fail "a replaced pass consumed the immutable adjudication slot"
    jq -c . "$tmp/cut-pass.json" >"$cut_pass"
    expect_refused "reformatted pass before adjudication" "pass digest mismatch" cut_write adjudicate --file "$tmp/cut-adj.json"
    [ ! -e "$cut_adj" ] || fail "a reformatted pass consumed the immutable adjudication slot"
    cp "$tmp/cut-pass.json" "$cut_pass"
    cut_write adjudicate --file "$tmp/cut-adj.json"
    cmp -s "$tmp/cut-adj.json" "$cut_adj" || fail "restored pass did not allow the original adjudication"
    jq --arg head "$head" '.slot_failures = [{stage:"challenge",round:2,slot:"codex-adversarial",reason:"finder_unavailable",head:$head}]' \
        "$dir/run.json" >"$tmp/cut-run.json"
    cp "$tmp/cut-run.json" "$dir/run.json"
    cut_write directive --kind stop-stage --to-stage review --actor maintainer --source session --instruction 'Stop challenge' --head "$head"
    advance_bound run-cut challenge cut_write transition --stage review --exit 'ended by directive #0'
    jq --arg head "$head" '.slot_failures += [{stage:"review",round:1,slot:"codex-verification",reason:"finder_unavailable",head:$head}]' \
        "$dir/run.json" >"$tmp/cut-review.json"
    cp "$tmp/cut-review.json" "$dir/run.json"
    cut_write directive --kind move-to-stage --to-stage challenge --actor maintainer --source session --instruction 'Reopen challenge' --head "$head"
    for stage in implement verify challenge; do
        cut_write transition --stage "$stage" --exit fixture
    done
    jq -e '.stage_transitions[-1].epoch == {number:2,round:1,invocations:2} and
        .receipts[-1].stage == "challenge" and .receipts[-1].slot_failure_count == 2 and
        all(.receipts[:-1][]; has("slot_failure_count") | not)' "$dir/run.json" >/dev/null ||
        fail "the reopening receipt did not anchor exactly the preceding slot failures"
    # Reopening review from challenge is a bound advance. A lost acknowledgement
    # must allow an exact retry, including the writer's original failure cutoff.
    cut_write directive --kind move-to-stage --to-stage review --actor maintainer --source session --instruction 'Reopen review' --head "$head"
    at="$(jq -r '.directives[-1].at' "$dir/run.json")"
    binding=()
    while IFS= read -r line; do binding+=("$line"); done < <(bind_advance run-cut challenge)
    advance=(transition --stage review --exit fixture "${binding[@]}")
    cut_write "${advance[@]}" --at "$at"
    jq -e '.receipts[-1].slot_failure_count == 2 and .stage_transitions[-1].epoch.invocations == 1' "$dir/run.json" >/dev/null ||
        fail "missing review cutoff on bound advance"
    cp "$dir/run.json" "$tmp/cut-landed.json"
    cut_write "${advance[@]}" --at "$at" || fail "exact retry with a failure cutoff refused"
    cmp -s "$dir/run.json" "$tmp/cut-landed.json" || fail "retry rewrote the advance"
    expect_refused 'cutoff retry without --at' 'explicit --at' cut_write "${advance[@]}"
    expect_refused 'cutoff retry with different --at' 'run is in stage review' cut_write "${advance[@]}" --at 2026-01-01T00:00:00Z
    for change in 'del(.receipts[-1].slot_failure_count)' '.receipts[-1].slot_failure_count = 1' '.slot_failures[0].reason = "breadth_exhausted"'; do
        jq "$change" "$tmp/cut-landed.json" >"$dir/run.json"
        expect_refused "different cutoff or bound record: $change" 'run is in stage review' cut_write "${advance[@]}" --at "$at"
    done
    cp "$tmp/cut-landed.json" "$dir/run.json"
    (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-cut)" node "$writer" lock release --slate s-cut --session alice) >/dev/null
    pass "a failure-only round has an ordered receipt boundary on directed reopening"
)

cp "$run" "$tmp/before.json"
expect_refused "edge outside the allowed set" "not a valid transition from claim" \
    rr alice transition --run-id run-a --stage security --exit claimed --at 2026-01-01T00:02:00Z
cmp -s "$run" "$tmp/before.json" || fail "a refused edge changed run.json"
no_candidates "refused edge"
pass "an edge outside the allowed set is refused and run.json is unchanged"

expect_refused "missing exit" "--exit is required" \
    rr alice transition --run-id run-a --stage implement --at 2026-01-01T00:02:00Z
pass "a transition that leaves a stage without an exit is refused"

# adjudicate RUN DISPOSITION — a challenge round-1 adjudication document.
adjudicate() {
    mkdir -p "$state/runs/$1/adjudications"
    jq -n --arg id "$1" --arg d "$2" '{
      schema: 2, run_id: $id, stage: "challenge", round: 1,
      reviewed_head: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      adjudications: [{finding_id: "challenge-r1-codex-adversarial-1", reviewer_priority: "P2",
        adjudicated_priority: "P2", disposition: $d, reason: "r", evidence: "e", override: null}]
    }' >"$state/runs/$1/adjudications/challenge-r1.json"
}

# walk RUN [DISPOSITION] — claim → … → integration, adjudicating challenge
# round 1 with DISPOSITION when one is given.
walk() {
    local run_id="$1" disposition="${2:-}" step
    for step in "implement:claimed" "verify:implemented" "challenge:verified"; do
        rr alice transition --run-id "$run_id" --stage "${step%%:*}" --exit "${step#*:}" --at 2026-01-01T00:03:00Z >/dev/null
    done
    [ -z "$disposition" ] || adjudicate "$run_id" "$disposition"
    advance_bound "$run_id" challenge rr alice transition --run-id "$run_id" --stage security --exit converged --at 2026-01-01T00:03:00Z >/dev/null
    rr alice transition --run-id "$run_id" --stage integration --exit secure --at 2026-01-01T00:03:00Z >/dev/null
}

walk run-a
[ "$(jq -r '.stage_transitions[-1].stage' "$run")" = "integration" ] || fail "walk to integration failed"

[ "$(cat "$state/runs/run-a/owner-slate")" = "s1" ] || fail "the first write did not record the owning slate"
write_plan s6 16:run-a
cp "$run" "$tmp/run-a.json"
expect_refused "run owned by another slate" "run run-a is owned by slate s1, not s6" \
    bash -c "cd '$repo' && node '$writer' intervention --slate s6 --session alice --owner-token \"$(token_for s6)\" --run-id run-a --kind other --note x --at 2026-01-01T00:03:30Z"
cmp -s "$run" "$tmp/run-a.json" || fail "a refused foreign-slate write changed run.json"
[ ! -e "$state/locks/s6.json" ] || fail "a refused foreign-ownership write left slate s6 locked"
cp -R "$state" "$tmp/state-before-foreign-promote-check"
expect_refused "promotion foreign owner" "run run-a is owned by slate s1, not s6" \
    bash -c "cd '$repo' && node '$writer' promote --slate s6 --session alice --owner-token \"$(token_for s6)\" --run-id run-a --head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa --fingerprint fp --gate \"$gate_document\" --at 2026-01-01T00:03:30Z"
expect_refused "promotion precheck foreign owner" "run run-a is owned by slate s1, not s6" \
    bash -c "cd '$repo' && node '$writer' promote --check --slate s6 --session alice --owner-token \"$(token_for s6)\" --run-id run-a --head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa --fingerprint fp --gate \"$gate_document\" --at 2026-01-01T00:03:30Z"
diff -r "$state" "$tmp/state-before-foreign-promote-check" >/dev/null ||
    fail "a foreign-owner promotion precheck changed durable state"
pass "a second slate cannot write a run another slate owns, and the refusal takes no lock"

[ -z "$(find "$state/runs" -name 'owner-slate.tmp.*')" ] || fail "an owner-slate temp file was left behind"
cp "$state/runs/run-a/owner-slate" "$tmp/owner-slate"
: >"$state/runs/run-a/owner-slate"
expect_refused "empty owner record" "is empty or malformed" \
    rr alice intervention --run-id run-a --kind other --note x --at 2026-01-01T00:03:35Z
printf 's1\n../x' >"$state/runs/run-a/owner-slate"
expect_refused "partial owner record" "is empty or malformed" \
    rr alice intervention --run-id run-a --kind other --note x --at 2026-01-01T00:03:35Z
cp "$tmp/owner-slate" "$state/runs/run-a/owner-slate"
cmp -s "$run" "$tmp/run-a.json" || fail "a refused malformed-owner write changed run.json"
pass "an empty or partial owner record is refused as malformed; the normal path leaves no temp file"

mkdir -p "$state/slates/s7"
printf 'not json\n' >"$state/slates/s7/plan.json"
rr alice intervention --run-id run-a --kind other --note "unaffected" --at 2026-01-01T00:03:40Z >/dev/null ||
    fail "an unrelated or malformed plan.json elsewhere blocked the owning slate"
rm "$state/slates/s7/plan.json"
pass "an unrelated, even malformed, plan.json elsewhere does not block the owner"

write_plan s10 18:run-q
new_run run-u
expect_refused "refused bind on a fresh slate" "lock acquire" \
    bash -c "cd '$repo' && node '$writer' transition --slate s10 --session carol --owner-token \"$(token_for s10)\" --run-id run-u --stage claim --exit k --at 2026-01-01T00:01:00Z"
[ ! -e "$state/locks/s10.json" ] || fail "a refused bind left the slate lock this invocation created"
[ ! -e "$state/runs/run-u/owner-slate" ] || fail "a refused bind recorded an owner"
acquire s10 carol
expect_refused "refused bind with a pre-existing lock" "run run-u is not a lane in any revision of slate s10's plan" \
    bash -c "cd '$repo' && node '$writer' transition --slate s10 --session carol --owner-token \"$(token_for s10)\" --run-id run-u --stage claim --exit k --at 2026-01-01T00:01:00Z"
[ -e "$state/locks/s10.json" ] || fail "a refused bind released a lock it did not create"
cp -R "$state" "$tmp/state-before-unplanned-promote-check"
expect_refused "promotion outside plan" "run run-u is not a lane in any revision of slate s10's plan" \
    bash -c "cd '$repo' && node '$writer' promote --slate s10 --session carol --owner-token \"$(token_for s10)\" --run-id run-u --head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa --fingerprint fp --gate \"$gate_document\" --at 2026-01-01T00:01:00Z"
expect_refused "promotion precheck outside plan" "run run-u is not a lane in any revision of slate s10's plan" \
    bash -c "cd '$repo' && node '$writer' promote --check --slate s10 --session carol --owner-token \"$(token_for s10)\" --run-id run-u --head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa --fingerprint fp --gate \"$gate_document\" --at 2026-01-01T00:01:00Z"
diff -r "$state" "$tmp/state-before-unplanned-promote-check" >/dev/null ||
    fail "an outside-plan promotion precheck changed durable state"
(cd "$repo" && node "$writer" lock release --slate s10 --session carol --owner-token "$(token_for s10)") >/dev/null
pass "writes require explicit acquisition and a refused bind preserves the held lock"

[ -z "$(find "$state" -name '*.wlock*')" ] || fail "a mutex or its temp stamp file was left behind"
pass "the write mutex leaves neither a lock nor a temp stamp behind"

mkdir -p "$state/slates/s11"
cp "$state/slates/s1/plan.json" "$state/slates/s11/plan.json"
expect_refused "plan copied from another slate" 'records slate_id "s1", not s11' \
    bash -c "cd '$repo' && node '$writer' lock acquire --slate s11 --session alice --owner-token \"$(token_for s11)\""
[ ! -e "$state/locks/s11.json" ] || fail "a plan bound to another slate produced a lock"
rm "$state/slates/s11/plan.json"
pass "a plan whose slate_id does not match its slate directory is refused before any lock"

# A mutex whose stamp cannot be read (here, a directory) is waited out under
# the deadline with back-off, not spun on. The outer timeout turns a
# reintroduced hot loop, which never reaches its deadline, into a failure
# rather than a hung suite.
mkdir -p "$state/runs/run-d/run.json.wlock"
cpu_log="$tmp/wlock-cpu"
TIMEFORMAT='%U %R'
{ time expect_refused "unreadable mutex stamp" "timed out waiting for" \
    timeout 60 bash -c "cd '$repo' && node '$writer' intervention --slate s1 --session alice --owner-token \"$(token_for s1)\" --run-id run-d --kind other --note x --at 2026-01-01T00:02:00Z"; } 2>"$cpu_log"
rmdir "$state/runs/run-d/run.json.wlock"
unset TIMEFORMAT
read -r cpu_user wall <"$cpu_log"
awk -v u="$cpu_user" 'BEGIN { exit !(u < 5) }' || fail "an unreadable mutex stamp burned ${cpu_user}s of CPU (wall ${wall}s)"
pass "an unreadable mutex stamp times out with back-off instead of spinning"

write_plan s8 17:run-t
new_run run-t
jq '.revisions[0].reason = "tampered"' "$state/slates/s8/plan.json" >"$tmp/s8.json"
cp "$tmp/s8.json" "$state/slates/s8/plan.json"
expect_refused "tampered plan on lock acquire" "failed \`plan\` validation" \
    bash -c "cd '$repo' && node '$writer' lock acquire --slate s8 --session alice --owner-token \"$(token_for s8)\""
expect_refused "tampered plan on a run write" "failed \`plan\` validation" \
    bash -c "cd '$repo' && node '$writer' transition --slate s8 --session alice --owner-token \"$(token_for s8)\" --run-id run-t --stage claim --exit k --at 2026-01-01T00:01:00Z"
[ ! -e "$state/locks/s8.json" ] || fail "a tampered plan produced a slate lock"
[ ! -e "$state/runs/run-t/owner-slate" ] || fail "a tampered plan produced an owner record"
rm "$state/slates/s8/plan.json"
pass "a plan whose digest chain is tampered is refused before any lock or ownership is recorded"

# Escape metadata can come from the issue before kickoff. It is independent
# of any genuine intervention already on this run.
escape_args=(escaped-defect --run-id run-a --introducing-pr 123 --missed-stage challenge --finder bot --class stale-cache)
for flag in missed-stage finder class; do
    case "$flag" in
    missed-stage) rest=(--finder bot --class stale-cache) ;;
    finder) rest=(--missed-stage challenge --class stale-cache) ;;
    class) rest=(--missed-stage challenge --finder bot) ;;
    esac
    expect_usage "missing $flag" "--$flag" rr alice escaped-defect --run-id run-a --introducing-pr 123 "${rest[@]}"
done
expect_usage "unknown stage before binding" "missed-stage" rr alice escaped-defect --run-id unbound \
    --introducing-pr 123 --missed-stage deploy --finder bot --class test
expect_usage "future attribution" "future" rr alice "${escape_args[@]}" --at 2999-01-01T00:00:00Z
expect_usage "sub-millisecond attribution" "millisecond" rr alice "${escape_args[@]}" --at 2026-01-01T00:03:41.0001Z
jq '.interventions' "$run" >"$tmp/before-escape"
rr alice "${escape_args[@]}" --at 2026-01-01T00:03:41Z >/dev/null
rr alice "${escape_args[@]}" --at 2026-01-01T00:03:42Z >/dev/null
jq -e --slurpfile before "$tmp/before-escape" '.interventions == $before[0] and (.escaped_defects | map(del(.seq,.digest,.prev_digest))) == [{
    introducing_pr:123,missed_stage:"challenge",finder:"bot",class:"stale-cache",at:"2026-01-01T00:03:41Z"}]' "$run" >/dev/null ||
    fail "escape retry duplicated metadata or changed interventions"
rr alice "${escape_args[@]:0:9}" --class cache-race --at 2026-01-01T00:03:43Z >/dev/null
expect_refused "backdated correction" "later" rr alice "${escape_args[@]}" --at 2026-01-01T00:03:42Z
expect_usage "invalid date" "calendar" rr alice "${escape_args[@]}" --at 2026-02-30T00:03:43Z
expect_usage "unsafe PR" "introducing-pr" rr alice escaped-defect --run-id run-a --introducing-pr 9007199254740992 \
    --missed-stage review --finder bot --class test
jq -e '.escaped_defects | length == 2 and .[1].class == "cache-race"' "$run" >/dev/null ||
    fail "correction history lost or invalid write persisted"
cp "$run" "$tmp/escape-clean"
jq '.escaped_defects[0].class = "tampered"' "$tmp/escape-clean" >"$run"
expect_refused "tampered retry" "escaped_defects" rr alice "${escape_args[@]:0:9}" --class cache-race
expect_refused "tampered correction" "escaped_defects" rr alice "${escape_args[@]}"
cp "$tmp/escape-clean" "$run"
expect_refused "early close" "attribution" rr alice close --run-id run-a --outcome abandoned \
    --exit early --at 2026-01-01T00:03:42Z
node --input-type=module - "$asset_dir/../../retro/assets/dev-flow-stats.mjs" "$run" <<'NODE'
import { readFileSync } from 'node:fs'
const { verifyChain } = await import(process.argv[2])
const entries = JSON.parse(readFileSync(process.argv[3])).escaped_defects
const result = verifyChain(entries, ['introducing_pr', 'missed_stage', 'finder', 'class', 'at'])
if (!result.ok || result.entries.length !== 2) throw Error(result.reason || "missing correction")
NODE
pass "escaped defect metadata is idempotent, chronological and independent of interventions"

# -- interventions and ruling digests -------------------------------------
mkdir -p "$state/slates/s1/orchestrator/run-a/a1"
ruling="$state/slates/s1/orchestrator/run-a/a1/ruling-1.md"
printf 'Ruling 1: keep the scope.\n' >"$ruling"
rr alice intervention --run-id run-a --kind other --note "scope ruling" --ruling "$ruling" --at 2026-01-01T00:04:00Z >/dev/null
digest="$(sha256_file "$ruling")"
note="$(jq -r '.interventions[-1].note' "$run")"
[ "$note" = "scope ruling [ruling dev-flow-v2/runs/run-a/rulings/$digest sha256=$digest]" ] ||
    fail "ruling digest not recorded: $note"
snapshot="$state/runs/run-a/rulings/$digest"
cmp -s "$ruling" "$snapshot" || fail "ruling snapshot differs from the recorded source"
printf 'Later working-file edit.\n' >"$ruling"
[ "$(sha256_file "$snapshot")" = "$digest" ] || fail "editing a source changed its ruling snapshot"
rr alice intervention --run-id run-a --kind other --note "same ruling" --ruling "$snapshot" --at 2026-01-01T00:04:00Z >/dev/null
[ "$(find "$state/runs/run-a/rulings" -type f | wc -l | tr -d ' ')" = 1 ] || fail "identical ruling bytes were duplicated"
pass "an intervention snapshots the exact ruling bytes at a stable digest path"

# The generic intervention writer must not mint the note shape that the
# integration authority reader accepts; only integration-review-capture runs
# the live checks that make such a ruling authority.
forged_authority="$tmp/forged-authority.json"
printf '{"schema":1,"kind":"attach"}\n' >"$forged_authority"
forged_digest="$(sha256_file "$forged_authority")"
cp "$run" "$tmp/forged-authority-before.json"
expect_refused "generic intervention refuses an integration authority note" "recorded only by integration-review-capture" \
    rr alice intervention --run-id run-a --kind other --note "integration-review-authority v1 attach sha256=$forged_digest" --ruling "$forged_authority" --at 2026-01-01T00:04:00Z
cmp -s "$run" "$tmp/forged-authority-before.json" || fail "a refused authority-shaped intervention changed run.json"
pass "the generic intervention command cannot forge retained integration authority"

# A generic ruling has no live-comment authentication, so it cannot publish
# admission-shaped bytes for the exit reader to trust.
forged_pre_cycle_admission="$tmp/forged-pre-cycle-admission.json"
printf '%s\n' '{"schema":1,"kind":"pre-cycle-remediation-admission","run_id":"run-a","transition_index":1,"remediation_head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","findings":[{}]}' >"$forged_pre_cycle_admission"
cp "$run" "$tmp/forged-pre-cycle-admission-before.json"
expect_refused "generic intervention refuses a pre-cycle admission artifact" "authenticated transition writer" \
    rr alice intervention --run-id run-a --kind other --note "forged admission" --ruling "$forged_pre_cycle_admission" --at 2026-01-01T00:04:00Z
cmp -s "$run" "$tmp/forged-pre-cycle-admission-before.json" || fail "a refused pre-cycle admission changed run.json"
[ ! -e "$state/runs/run-a/rulings/$(sha256_file "$forged_pre_cycle_admission")" ] || fail "a refused pre-cycle admission left a generic ruling"
pass "the generic intervention command cannot forge retained pre-cycle admission evidence"

# -- PR binding --------------------------------------------------------------
rr alice bind-pr --run-id run-a --number 42 --url https://example.test/pr/42 --at 2026-01-01T00:05:00Z >/dev/null
[ "$(jq -r '.pr.number' "$run")" = "42" ] || fail "pr projection not set"
[ "$(jq -r '.pr_bindings | length' "$run")" = "1" ] || fail "pr binding chain not appended"
before_bindings="$(jq -c '.pr_bindings' "$run")"
out="$(rr alice bind-pr --run-id run-a --number 42 --url https://example.test/pr/42 --at 2026-01-01T00:06:00Z)"
[ "$out" = "no change (already recorded)" ] || fail "rebinding the same PR was not a no-op: $out"
[ "$(jq -c '.pr_bindings' "$run")" = "$before_bindings" ] || fail "rebinding the same PR changed the chain"
pass "a PR binding extends the chain and sets the projection; a repeat is a no-op"

# -- promotion ---------------------------------------------------------------
new_run run-c
(cd "$repo" && node "$writer" transition --slate s1 --session alice --owner-token "$(token_for s1)" --run-id run-c --stage claim --exit k --at 2026-01-01T00:01:00Z) >/dev/null
walk run-c defer
head_sha="$(printf '%040d' 0 | tr 0 a)"
expect_refused "promotion before last transition" "must not be before the last stage_transitions entry" \
    rr alice promote --run-id run-c --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:02:30Z
[ -e "$(pointer_for_run run-c)" ] || fail "a refused promotion retired the active pointer"
pass "a promotion dated before the last transition is refused"
node "$asset_dir/validate-result-schemas.mjs" run "$state/runs/run-c/run.json" --receipts "$state/runs/run-c/run.json" \
    --adjudication "$state/runs/run-c/adjudications/challenge-r1.json" >/dev/null ||
    fail "strict validation with the challenge adjudication fails after the writer's transitions"
pass "transitions written after an adjudication keep strict --receipts validation passing"
rr alice bind-pr --run-id run-c --number 44 --url https://example.test/pr/44 --at 2026-01-01T00:05:00Z >/dev/null
cp "$state/runs/run-c/run.json" "$tmp/before-unsettled-promotion.json"
expect_refused "promotion over an unsettled deferred finding" "has no settlement" \
    rr alice promote --run-id run-c --head "$(printf '%040d' 0 | tr 0 a)" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:10:00Z
cmp -s "$state/runs/run-c/run.json" "$tmp/before-unsettled-promotion.json" ||
    fail "a refused promotion over an unsettled finding changed the canonical record"
pass "a promotion over an unsettled deferred finding is refused with a byte-identical canonical record"

# harmon-devkit#2432: a new P2 `file` adjudication names its follow-up issue.
# The writer's check runs before any pass lookup, so run-c (in integration,
# with no integration pass) refuses the referenced document only further on.
# p2_file_case LABEL REFERENCE EXPECTED — REFERENCE is a jq value or null.
p2_file_case() {
    jq -n --argjson reference "$2" '{schema:2,run_id:"run-c",stage:"integration",round:1,
      reviewed_head:("a"*40),adjudications:[{finding_id:"integration-r1-codex-cloud-1",reviewer_priority:null,
      adjudicated_priority:"P2",disposition:"file",reason:"filed for later",evidence:"e",override:null}
      + (if $reference == null then {} else {reference:$reference} end)]}' >"$tmp/p2-file-adjudication.json"
    expect_refused "$1" "$3" rr alice adjudicate --run-id run-c --file "$tmp/p2-file-adjudication.json"
    [ ! -e "$state/runs/run-c/adjudications/integration-r1.json" ] || fail "$1: an adjudication was published"
}
p2_file_case "P2 file without a reference" null "a P2 adjudicated file must name its follow-up issue"
p2_file_case "P2 file with a comment reference" '{"type":"comment_id","value":"7"}' "a P2 adjudicated file must name its follow-up issue"
p2_file_case "P2 file naming its issue" '{"type":"issue_number","value":"12"}' "has no receipted pass to adjudicate"
jq 'del(.adjudications[0].reference)' "$tmp/p2-file-adjudication.json" >"$tmp/p2-file-retained.json"
node "$asset_dir/validate-result-schemas.mjs" adjudication "$tmp/p2-file-retained.json" >/dev/null ||
    fail "a retained P2 file record without a reference no longer validates"
# A retained (already published) unreferenced record replays through
# adjudicate as the byte-identical no-op it always was.
cp "$tmp/p2-file-retained.json" "$state/runs/run-c/adjudications/integration-r1.json"
rr alice adjudicate --run-id run-c --file "$tmp/p2-file-retained.json" >/dev/null ||
    fail "a byte-identical replay of a retained unreferenced P2 file was refused"
cmp -s "$tmp/p2-file-retained.json" "$state/runs/run-c/adjudications/integration-r1.json" ||
    fail "replaying a retained adjudication changed it"
rm "$state/runs/run-c/adjudications/integration-r1.json"
pass "a new P2 file adjudication must name its follow-up issue; a retained record without one still validates"
cp "$run" "$tmp/before-promotion.json"
expect_refused "promotion before PR binding" "before PR binding #42" \
    rr alice promote --run-id run-a --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:04:30Z
cmp -s "$run" "$tmp/before-promotion.json" || fail "a backfilled promotion changed the record"
rr alice bind-pr --run-id run-a --number 46 --url https://example.test/pr/46 --at 2026-01-01T00:10:00Z >/dev/null
cp "$run" "$tmp/before-promotion.json"
expect_refused "promotion before a later PR binding" "before PR binding #46" \
    rr alice promote --run-id run-a --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:09:00Z
cmp -s "$run" "$tmp/before-promotion.json" || fail "a promotion before a later binding changed the record"
pass "promotion cannot predate the initial or a later PR binding"

# --check exercises the exact promotion candidate without leaving an owner,
# lock, candidate, record, or active-pointer side effect behind.
cp "$state/locks/s1.json" "$tmp/lock-before-scope-precheck.json"
jq '.issues = [11, 12]' "$state/locks/s1.json" >"$tmp/lock-narrow.json"
mv "$tmp/lock-narrow.json" "$state/locks/s1.json"
cp -R "$state" "$tmp/state-before-scope-precheck"
rr alice promote --check --run-id run-a --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:10:00Z \
    --issues 11,12,13,14 >/dev/null
diff -r "$state" "$tmp/state-before-scope-precheck" >/dev/null ||
    fail "an accepted scope-change promotion precheck changed durable state"
cp "$tmp/lock-before-scope-precheck.json" "$state/locks/s1.json"
cp -R "$state" "$tmp/state-before-promote-check"
rr alice promote --check --run-id run-a --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:10:00Z >/dev/null
diff -r "$state" "$tmp/state-before-promote-check" >/dev/null ||
    fail "a successful promotion precheck changed durable state"
no_candidates "successful promotion precheck"
expect_refused "precheck promotion before a later PR binding" "before PR binding #46" \
    rr alice promote --check --run-id run-a --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:09:00Z
diff -r "$state" "$tmp/state-before-promote-check" >/dev/null ||
    fail "a refused promotion precheck changed durable state"
no_candidates "refused chronology promotion precheck"
cp -R "$state" "$tmp/state-before-unsettled-promote-check"
expect_refused "precheck promotion over an unsettled deferred finding" "has no settlement" \
    rr alice promote --check --run-id run-c --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:10:00Z
diff -r "$state" "$tmp/state-before-unsettled-promote-check" >/dev/null ||
    fail "an unsettled promotion precheck changed durable state"
no_candidates "refused unsettled promotion precheck"
promotion_parity() {
    local label="$1" expected="$2" pattern="$3"
    shift 3
    local normal check normal_rc=0 check_rc=0
    cp -R "$state" "$tmp/state-before-$label"
    normal="$(rr alice promote --run-id run-a "$@" 2>&1)" || normal_rc=$?
    check="$(rr alice promote --check --run-id run-a "$@" 2>&1)" || check_rc=$?
    [ "$normal_rc" -eq "$expected" ] || fail "$label: promote exit $normal_rc, expected $expected: $normal"
    [ "$check_rc" -eq "$expected" ] || fail "$label: promote --check exit $check_rc, expected $expected: $check"
    grep -qF -- "$pattern" <<<"$normal" || fail "$label: promote omitted $pattern: $normal"
    grep -qF -- "$pattern" <<<"$check" || fail "$label: promote --check omitted $pattern: $check"
    diff -r "$state" "$tmp/state-before-$label" >/dev/null || fail "$label changed durable state"
    no_candidates "$label promotion precheck"
}
promotion_parity invalid-head 2 '--head must be a 40-hex SHA' --head nope --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:10:00Z
promotion_parity missing-fingerprint 2 '--fingerprint is required' --head "$head_sha" --at 2026-01-01T00:10:00Z
promotion_parity invalid-at 2 '--at must be a UTC timestamp' --head "$head_sha" --fingerprint fp --gate "$gate_document" --at nope
promotion_parity wrong-token 1 'owner token does not match' --owner-token wrong --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:10:00Z
# Missing, unreadable, malformed, failed and mismatched evidence refuses both paths.
promotion_parity absent-gate 1 '--gate readiness pass document is required' --head "$head_sha" --fingerprint fp --at 2026-01-01T00:10:00Z
promotion_parity unreadable-gate 1 'readiness gate document not found' --head "$head_sha" --fingerprint fp --gate "$tmp/missing.json" --at 2026-01-01T00:10:00Z
invalid_gate_index=0
for invalid_gate in 'null' '[]' '{' \
    '{"status":"fail","condition":"ready","head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fingerprint":"fp"}' \
    '{"status":"pass","condition":"ready","head":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","fingerprint":"fp"}' \
    '{"status":"pass","condition":"ready","head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fingerprint":"other"}' \
    '{"status":"pass","condition":"fingerprint","head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fingerprint":"fp"}'; do
    printf '%s\n' "$invalid_gate" >"$tmp/invalid-gate.json"
    invalid_gate_index=$((invalid_gate_index + 1))
    promotion_parity "invalid-gate-$invalid_gate_index" 1 'readiness gate document' --head "$head_sha" --fingerprint fp --gate "$tmp/invalid-gate.json" --at 2026-01-01T00:10:00Z
done
jq '.condition = "promoted"' "$gate_document" >"$tmp/promoted-pass.json"
rr alice promote --check --run-id run-a --head "$head_sha" --fingerprint fp --gate "$tmp/promoted-pass.json" --at 2026-01-01T00:10:00Z >/dev/null
pass "full promoted-mode pass supports reconciliation with the same document checks"
cp "$run" "$tmp/run-before-invalid-schema.json"
jq '.schema = 99' "$run" >"$tmp/run-invalid-schema.json"
mv "$tmp/run-invalid-schema.json" "$run"
promotion_parity invalid-existing-schema 1 'failed `run` validation' --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:10:00Z
cp "$tmp/run-before-invalid-schema.json" "$run"
pass "promotion precheck validates the same candidate and leaves durable state byte-identical"

# A non-ENOENT candidate-cleanup failure must refuse the actual read-only
# promote command. Preload node:fs before the ESM writer imports it so the
# fixture is deterministic and does not need a permission-racing process.
cleanup_preload="$tmp/deny-candidate-unlink.cjs"
printf '%s\n' \
    'const fs = require("node:fs")' \
    'const { syncBuiltinESMExports } = require("node:module")' \
    'const unlinkSync = fs.unlinkSync' \
    'fs.unlinkSync = (file, ...args) => {' \
    '  if (String(file).includes(".candidate.")) {' \
    '    const error = new Error("injected candidate cleanup failure")' \
    '    error.code = "EACCES"' \
    '    throw error' \
    '  }' \
    '  return unlinkSync(file, ...args)' \
    '}' \
    'syncBuiltinESMExports()' >"$cleanup_preload"
cp -R "$state" "$tmp/state-before-cleanup-failure-precheck"
expect_refused "precheck candidate cleanup failure" "EACCES" \
    bash -c "cd '$repo' && RUN_RECORD_OWNER_TOKEN='$(token_for s1)' node --require '$cleanup_preload' '$writer' promote --check --slate s1 --session alice --run-id run-a --head '$head_sha' --fingerprint fp --gate \"$gate_document\" --at 2026-01-01T00:10:00Z"
candidate_count="$(find "$state" -name '*.candidate.*' -type f | wc -l | tr -d ' ')"
[ "$candidate_count" = 1 ] || fail "cleanup-failure precheck left $candidate_count candidates, expected 1"
find "$state" -name '*.candidate.*' -type f -delete
diff -r "$state" "$tmp/state-before-cleanup-failure-precheck" >/dev/null ||
    fail "a cleanup-failure promotion precheck changed durable state"
no_candidates "refused cleanup-failure promotion precheck"
pass "promotion precheck propagates non-ENOENT candidate cleanup failures"

# Execute the command actually documented in integrate's promotion step,
# rather than a second hand-maintained version of that recipe. The fixture
# confirms that equal promotion/binding times are allowed.
awk '
    /<!-- promotion-record-command -->/ { marker = 1; next }
    marker && /```sh/ { code = 1; next }
    code && /```/ { exit }
    code { sub(/^   /, ""); gsub(/<token>/, "\"$owner_token\""); print }
' "$asset_dir/../../integrate/SKILL.md" >"$tmp/documented-promote.sh"
[ -s "$tmp/documented-promote.sh" ] || fail "integrate promotion command is missing"
(cd "$repo" && support_dir="$asset_dir" slate=s1 session=alice run_id=run-a \
    owner_token="$(token_for s1)" head="$head_sha" gate_document="$gate_document" gate_fingerprint=fp promoted_at=2026-01-01T00:10:00Z \
    bash -eu "$tmp/documented-promote.sh") >/dev/null
node "$asset_dir/validate-result-schemas.mjs" run "$run" --receipts "$run" --no-adjudications >/dev/null ||
    fail "the documented promotion command did not produce a strict-valid run"
[ "$(jq -r '.outcome + ":" + .promotion.promoted_at + ":" + (.outcome_transitions|length|tostring)' "$run")" = \
    "ready-for-review:2026-01-01T00:10:00Z:1" ] || fail "promotion not recorded"
[ ! -e "$(pointer_for_run run-a)" ] || fail "promotion did not retire the run's active pointer"
pass "the documented promotion command records promotion, outcome and chain and passes run --receipts"

expect_refused "intervention after promotion" "run already ended with outcome ready-for-review" \
    rr alice intervention --run-id run-a --kind other --note late --at 2026-01-01T00:11:00Z
expect_refused "pr binding after promotion" "run already ended with outcome ready-for-review" \
    rr alice bind-pr --run-id run-a --number 43 --url https://example.test/pr/43 --at 2026-01-01T00:11:00Z
expect_refused "transition after promotion" "run already ended" \
    rr alice transition --run-id run-a --stage implement --at 2026-01-01T00:11:00Z
cp -R "$state" "$tmp/state-before-ended-promote-check"
expect_refused "promotion after promotion" "run already ended with outcome ready-for-review" \
    rr alice promote --run-id run-a --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:11:00Z
expect_refused "promotion precheck after promotion" "run already ended with outcome ready-for-review" \
    rr alice promote --check --run-id run-a --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:11:00Z
diff -r "$state" "$tmp/state-before-ended-promote-check" >/dev/null ||
    fail "an ended-run promotion precheck changed durable state"
pass "every entry dated after the promotion is refused"

expect_refused "backfill after promotion" "run already ended with outcome ready-for-review" \
    rr alice intervention --run-id run-a --kind asked --note "backfilled answer" --at 2026-01-01T00:09:00Z
pass "once promoted, even a backfill dated before the promotion is refused: an ended run takes no entries"

# -- lock contention ---------------------------------------------------------
expect_refused "same slate, other session" "locked by session alice" \
    rr bob intervention --run-id run-a --kind other --note x --at 2026-01-01T00:09:30Z
expect_refused "same milestone, other slate" "milestone 7 is already locked by session alice" \
    bash -c "cd '$repo' && node '$writer' lock acquire --slate s2 --session bob --owner-token \"$(token_for s2)\" --milestone 7 --issues 99"
expect_refused "shared issue, other slate" "issue(s) 12, 13 are already locked by session alice" \
    bash -c "cd '$repo' && node '$writer' lock acquire --slate s3 --session bob --owner-token \"$(token_for s3)\" --issues 12,13"
write_plan s5 12:run-x
expect_refused "plans sharing an issue" "issue(s) 12 are already locked by session alice" \
    bash -c "cd '$repo' && node '$writer' lock acquire --slate s5 --session bob --owner-token \"$(token_for s5)\""
acquire s4 bob --milestone 8 --issues 15
expect_refused "release by non-holder" "locked by session alice" \
    bash -c "cd '$repo' && node '$writer' lock release --slate s1 --session bob --owner-token \"$(token_for s1)\""
pass "the slate lock refuses another session by slate id, milestone and issue set, whatever flags it passes"

# The documented unexplained-promotion reconciliation is a mutating write,
# using the promoted-mode gate pass and retaining the original event in --exit.
reconcile_started_at="$(date -u +%s)"
new_run run-d
rr alice transition --run-id run-d --stage claim --exit fixture --at 2026-01-01T00:01:00Z >/dev/null
walk run-d
rr alice bind-pr --run-id run-d --number 47 --url https://example.test/pr/47 --at 2026-01-01T00:05:00Z >/dev/null
rr alice promote --run-id run-d --head "$head_sha" --fingerprint fp --gate "$tmp/promoted-pass.json" \
    --exit "reconciled ready_for_review event 123 at 2026-01-01T00:06:00Z" >/dev/null
jq -e --arg head "$head_sha" '.outcome == "ready-for-review" and .promotion.head == $head and .promotion.gate_fingerprint == "fp"' \
    "$state/runs/run-d/run.json" >/dev/null || fail "documented promoted-pass reconciliation did not close the run"
jq -e '.stage_transitions[-1].exit == "reconciled ready_for_review event 123 at 2026-01-01T00:06:00Z"' \
    "$state/runs/run-d/run.json" >/dev/null || fail "reconciliation did not retain the recipe exit text"
jq -e --argjson started "$reconcile_started_at" '
    (.promotion.promoted_at | type == "string" and length > 0) and
    ((.promotion.promoted_at | fromdateiso8601) >= $started)' \
    "$state/runs/run-d/run.json" >/dev/null || fail "reconciliation without --at did not record the write time"
pass "the documented non-check reconciliation records a promoted pass and ends the run ready-for-review"

# -- run validated before writing ---------------------------------------------
new_run run-b
cp "$state/runs/run-b/run.json" "$tmp/run-b.json"
jq '.stage_transitions[0].stage = "claim"' "$tmp/run-b.json" >"$state/runs/run-b/run.json"
expect_refused "invalid existing record" "failed \`run\` validation" \
    rr alice transition --run-id run-b --stage explore --exit x --at 2026-01-01T00:01:00Z
cp "$tmp/run-b.json" "$state/runs/run-b/run.json"
pass "an existing record that fails validation is refused before any write"

# -- close and archive -------------------------------------------------------
printf 'dispatch\n' >"$state/slates/s1/orchestrator/run-a/a1/dispatch.md"
mkdir -p "$state/slates/s1/orchestrator/run-a/a2"
printf '{}\n' >"$state/slates/s1/orchestrator/run-a/a2/watch.json"
rr alice close --run-id run-a >/dev/null
expect_usage "closed run bad date" "calendar" rr alice "${escape_args[@]}" --at 2026-02-30T00:03:43Z
expect_usage "closed run bad PR" "introducing-pr" rr alice escaped-defect --run-id run-a \
    --introducing-pr 0 --missed-stage challenge --finder bot --class test
[ ! -e "$state/slates/s1/orchestrator/run-a" ] || fail "orchestrator files left in the slate directory"
for archived in a1/dispatch.md a1/ruling-1.md a2/watch.json; do
    [ -f "$state/runs/run-a/orchestrator/$archived" ] || fail "orchestrator file $archived not archived into the run directory"
done
[ "$(cat "$state/runs/run-a/orchestrator/a1/ruling-1.md")" = 'Later working-file edit.' ] || fail "archive changed the working ruling"
[ "$(sha256_file "$snapshot")" = "$digest" ] || fail "close broke the ruling reference"
[ "$(jq -r '.interventions[] | select(.note | startswith("scope ruling")) | .note' "$run")" = "$note" ] ||
    fail "close rewrote a historical intervention note"
pass "closing a promoted run moves its orchestrator files into the run directory"

out="$(rr alice close --run-id run-a)"
grep -qF 'archived 0' <<<"$out" || fail "a repeated close was not idempotent: $out"
pass "a repeated close is an idempotent no-op"

mkdir -p "$state/slates/s1/orchestrator/run-b/a1"
printf 'dispatch\n' >"$state/slates/s1/orchestrator/run-b/a1/dispatch.md"
mkdir -p "$state/runs/run-b/orchestrator/a1"
expect_refused "archive clash" "refusing to overwrite" \
    rr alice close --run-id run-b --outcome abandoned --exit "operator stopped" --at 2026-01-01T00:02:00Z
[ "$(jq -r '.outcome' "$state/runs/run-b/run.json")" = "abandoned" ] || fail "abandoned outcome not recorded"
[ -f "$state/slates/s1/orchestrator/run-b/a1/dispatch.md" ] || fail "a refused archive moved files"
rmdir "$state/runs/run-b/orchestrator/a1"
rr alice close --run-id run-b >/dev/null
[ -f "$state/runs/run-b/orchestrator/a1/dispatch.md" ] || fail "retried close did not archive"
[ ! -e "$(pointer_for_run run-b)" ] || fail "close did not retire the abandoned run's active pointer"
pass "closing an open run records its outcome, refuses to overwrite an archive, and archives on retry"

for outcome in capped escalated; do
    run_id="run-$outcome"
    slate="s-$outcome"
    issue=201
    [ "$outcome" = escalated ] && issue=202
    new_run "$run_id"
    write_plan "$slate" "$issue:$run_id"
    acquire "$slate" alice
    (cd "$repo" && node "$writer" close --slate "$slate" --session alice --owner-token "$(token_for "$slate")" \
        --run-id "$run_id" --outcome "$outcome" --exit "test $outcome" --at 2026-01-01T00:02:00Z) >/dev/null
    [ "$(jq -r '.outcome' "$state/runs/$run_id/run.json")" = "$outcome" ] || fail "$outcome outcome was not recorded"
    [ ! -e "$(pointer_for_run "$run_id")" ] || fail "$outcome close did not retire the active pointer"
    (cd "$repo" && node "$writer" lock release --slate "$slate" --session alice --owner-token "$(token_for "$slate")") >/dev/null
done
pass "close retires active pointers for capped and escalated outcomes"

terminal_pointer="$(pointer_for_run run-capped)"
registry_revision="$(git -C "$repo" rev-parse HEAD)"
# Model a stale terminal pointer left behind when retirement could not remove it.
jq -n --arg run run-capped --arg branch fixture-run-capped --arg registry "$registry_revision" \
    '{version: 1, run_id: $run, branch: $branch, generation: 1, registry_revision: $registry}' \
    >"$terminal_pointer"
prune_dry_run="$(cd "$tmp" && node "$writer" prune --dry-run --repo-root repo)"
grep -qF "would remove ${terminal_pointer##*/} (run run-capped" <<<"$prune_dry_run" ||
    fail "run-record prune --dry-run did not report a terminal pointer: $prune_dry_run"
[ -e "$terminal_pointer" ] || fail "run-record prune --dry-run removed a pointer"
prune_output="$(cd "$tmp" && node "$writer" prune --repo-root repo)"
grep -qF "removed ${terminal_pointer##*/} (run run-capped" <<<"$prune_output" ||
    fail "run-record prune did not report its terminal removal: $prune_output"
[ ! -e "$terminal_pointer" ] || fail "run-record prune left the terminal pointer"
for open_run in run-z run-u run-t; do
    open_pointer="$(pointer_for_run "$open_run")"
    [ -e "$open_pointer" ] || fail "run-record prune removed open-run pointer for $open_run"
    grep -qF "prune: skipped ${open_pointer##*/}: run record is invalid or still open" <<<"$prune_output" ||
        fail "run-record prune did not report open-run pointer $open_run as skipped: $prune_output"
done
pass "run-record prune resolves relative roots and removes only terminal pointers"

# A cleanup error cannot refuse a validated terminal outcome. close can be
# retried after the binding is restored and removes the still-live pointer.
new_run run-retirement-recovery
write_plan s-retirement-recovery 203:run-retirement-recovery
acquire s-retirement-recovery alice
recovery_binding="$state/runs/run-retirement-recovery/branch.json"
cp "$recovery_binding" "$tmp/recovery-binding.json"
rm "$recovery_binding"
recovery_rc=0
(cd "$repo" && node "$writer" close --slate s-retirement-recovery --session alice \
    --owner-token "$(token_for s-retirement-recovery)" --run-id run-retirement-recovery \
    --outcome abandoned --exit 'retirement retry fixture' --at 2026-01-01T00:02:00Z) \
    >"$tmp/retirement-recovery.out" 2>"$tmp/retirement-recovery.err" || recovery_rc=$?
[ "$recovery_rc" -eq 0 ] || fail "retirement failure refused close: $(cat "$tmp/retirement-recovery.err")"
grep -qF 'active pointer retirement' "$tmp/retirement-recovery.err" || fail "retirement failure was not reported"
[ "$(jq -r '.outcome' "$state/runs/run-retirement-recovery/run.json")" = abandoned ] || fail "close outcome was lost after retirement failure"
cp "$tmp/recovery-binding.json" "$recovery_binding"
(cd "$repo" && node "$writer" close --slate s-retirement-recovery --session alice \
    --owner-token "$(token_for s-retirement-recovery)" --run-id run-retirement-recovery) >/dev/null
[ ! -e "$(pointer_for_run run-retirement-recovery)" ] || fail "close retry did not retire the deferred pointer"
(cd "$repo" && node "$writer" lock release --slate s-retirement-recovery --session alice \
    --owner-token "$(token_for s-retirement-recovery)") >/dev/null
pass "a retirement failure is reported without refusing close, and a close retry retires the pointer"

# Fail the second attempt's rename after the first one actually moved. A
# retry must preserve the terminal record and the archived first attempt,
# move the remainder, and still refuse genuine destination conflicts above.
new_run run-partial
write_plan s-partial 101:run-partial
acquire s-partial alice
partial_source="$state/slates/s-partial/orchestrator/run-partial"
partial_target="$state/runs/run-partial/orchestrator"
mkdir -p "$partial_source/a1" "$partial_source/a2"
printf 'first\n' >"$partial_source/a1/dispatch.md"
printf 'second\n' >"$partial_source/a2/dispatch.md"
cat >"$tmp/fail-second-archive.mjs" <<'JS'
import fs from 'node:fs'
import { syncBuiltinESMExports } from 'node:module'
const readdir = fs.readdirSync
fs.readdirSync = (source, ...args) => {
  const entries = readdir(source, ...args)
  if (source.endsWith('/orchestrator/run-partial')) {
    return process.env.REVERSE_ARCHIVE_ORDER === '1' ? entries.sort().reverse() : entries.sort()
  }
  return entries
}
const rename = fs.renameSync
let archiveRenameCount = 0
fs.renameSync = (source, target) => {
  if (source.includes('/orchestrator/run-partial/')) {
    archiveRenameCount += 1
    if (archiveRenameCount === 2) throw new Error('injected second archive failure')
  }
  return rename(source, target)
}
syncBuiltinESMExports()
JS
partial_rc=0
(cd "$repo" && node --import "$tmp/fail-second-archive.mjs" "$writer" close \
    --slate s-partial --session alice --owner-token "$(token_for s-partial)" --run-id run-partial --outcome abandoned \
    --exit 'operator stopped' --at 2026-01-01T00:02:00Z) >"$tmp/partial.log" 2>&1 || partial_rc=$?
[ "$partial_rc" -ne 0 ] || fail "injected partial archive unexpectedly succeeded"
grep -qF 'injected second archive failure' "$tmp/partial.log" || fail "partial archive did not reach injected failure"
[ ! -e "$partial_source/a1" ] && [ -f "$partial_target/a1/dispatch.md" ] && [ -f "$partial_source/a2/dispatch.md" ] ||
    fail "fixture did not stop after exactly one attempt moved"
cp "$state/runs/run-partial/run.json" "$tmp/partial-closed.json"
(cd "$repo" && node "$writer" close --slate s-partial --session alice --owner-token "$(token_for s-partial)" --run-id run-partial) >/dev/null
cmp -s "$state/runs/run-partial/run.json" "$tmp/partial-closed.json" || fail "archive retry changed the terminal record"
[ ! -e "$partial_source" ] || fail "retry left the partial source behind"
[ "$(cat "$partial_target/a1/dispatch.md")" = first ] && [ "$(cat "$partial_target/a2/dispatch.md")" = second ] ||
    fail "retry lost or changed an archived attempt"
(cd "$repo" && node "$writer" lock release --slate s-partial --session alice --owner-token "$(token_for s-partial)") >/dev/null
pass "close resumes after an actual partial archive without overwriting attempts or rewriting the terminal record"

# Repeat the same run-partial fixture in a second temporary repository, with
# readdirSync returning the attempt names in reverse order. Keeping the source
# suffix identical exercises the second-rename counter fault with a2 first.
(
    repo="$tmp/reversed-repo"
    git init -q -b main "$repo"
    git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
    printf '{"trusted_orchestrator_actor_ids": [12345]}\n' >"$repo/agent-registry.json"
    git -C "$repo" add agent-registry.json
    git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m registry
    # Guarded activation requires the default tip in this independent fixture too.
    git -C "$repo" update-ref refs/remotes/origin/main HEAD
    git -C "$repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    state="$repo/.git/dev-flow-v2"
    new_run run-partial
    write_plan s-partial 102:run-partial
    rm -f "$tmp/token-s-partial"
    acquire s-partial alice
    partial_reversed_source="$state/slates/s-partial/orchestrator/run-partial"
    partial_reversed_target="$state/runs/run-partial/orchestrator"
    mkdir -p "$partial_reversed_source/a1" "$partial_reversed_source/a2"
    printf 'first\n' >"$partial_reversed_source/a1/dispatch.md"
    printf 'second\n' >"$partial_reversed_source/a2/dispatch.md"
    partial_rc=0
    (cd "$repo" && REVERSE_ARCHIVE_ORDER=1 node --import "$tmp/fail-second-archive.mjs" "$writer" close \
        --slate s-partial --session alice --owner-token "$(token_for s-partial)" --run-id run-partial --outcome abandoned \
        --exit 'operator stopped' --at 2026-01-01T00:02:00Z) >"$tmp/partial-reversed.log" 2>&1 || partial_rc=$?
    [ "$partial_rc" -ne 0 ] || fail "reversed injected partial archive unexpectedly succeeded"
    grep -qF 'injected second archive failure' "$tmp/partial-reversed.log" || fail "reversed partial archive did not reach injected failure"
    [ ! -e "$partial_reversed_source/a2" ] && [ -f "$partial_reversed_target/a2/dispatch.md" ] && [ -f "$partial_reversed_source/a1/dispatch.md" ] ||
        fail "reversed fixture did not stop after exactly one attempt moved"
    cp "$state/runs/run-partial/run.json" "$tmp/partial-reversed-closed.json"
    (cd "$repo" && node "$writer" close --slate s-partial --session alice --owner-token "$(token_for s-partial)" --run-id run-partial) >/dev/null
    cmp -s "$state/runs/run-partial/run.json" "$tmp/partial-reversed-closed.json" || fail "reversed archive retry changed the terminal record"
    [ ! -e "$partial_reversed_source" ] || fail "reversed retry left the partial source behind"
    [ "$(cat "$partial_reversed_target/a1/dispatch.md")" = first ] && [ "$(cat "$partial_reversed_target/a2/dispatch.md")" = second ] ||
        fail "reversed retry lost or changed an archived attempt"
    (cd "$repo" && node "$writer" lock release --slate s-partial --session alice --owner-token "$(token_for s-partial)") >/dev/null
    pass "close resumes after a reversed-order partial archive and preserves both attempts"
)

cp "$state/runs/run-b/run.json" "$tmp/run-b-closed.json"
expect_refused "intervention after abandon" "run already ended with outcome abandoned" \
    rr alice intervention --run-id run-b --kind other --note late --at 2026-01-01T00:03:00Z
expect_refused "pr binding after abandon" "run already ended with outcome abandoned" \
    rr alice bind-pr --run-id run-b --number 45 --url https://example.test/pr/45 --at 2026-01-01T00:03:00Z
cmp -s "$state/runs/run-b/run.json" "$tmp/run-b-closed.json" || fail "a write after a non-promotion close changed run.json"
pass "after a non-promotion close, every write is refused and the record is unchanged"

new_run run-e
write_plan s12 19:run-e
acquire s12 alice
(cd "$repo" && node "$writer" transition --slate s12 --session alice --owner-token "$(token_for s12)" --run-id run-e --stage claim --exit k --at 2026-01-01T00:05:00Z) >/dev/null
cp "$state/runs/run-e/run.json" "$tmp/run-e.json"
expect_refused "close before the active stage" "before the active stage claim began" \
    bash -c "cd '$repo' && node '$writer' close --slate s12 --session alice --owner-token \"$(token_for s12)\" --run-id run-e --outcome abandoned --exit x --at 2026-01-01T00:04:00Z"
cmp -s "$state/runs/run-e/run.json" "$tmp/run-e.json" || fail "a close dated before the active stage changed run.json"
(cd "$repo" && node "$writer" lock release --slate s12 --session alice --owner-token "$(token_for s12)") >/dev/null
pass "a close dated before the active stage began is refused"

# -- remediation push record (harmon-devkit#1386) ------------------------------
new_run run-f
write_plan s13 20:run-f
acquire s13 alice
rf() { (cd "$repo" && node "$writer" transition --slate s13 --session alice --owner-token "$(token_for s13)" --run-id run-f "$@"); }
for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
    bound=()
    [ "${step%%:*}" != security ] || bound=(advance_bound run-f challenge)
    ${bound[@]+"${bound[@]}"} rf --stage "${step%%:*}" --exit "${step#*:}" --at 2026-01-01T00:06:00Z >/dev/null
done
fix_head=cccccccccccccccccccccccccccccccccccccccc
expect_refused "remediation outside an integration re-entry" "only on a transition that re-enters integration" \
    rf --stage implement --exit remediating --at 2026-01-01T00:07:00Z --remediation-head "$fix_head" --remediation-findings integration-r1-codex-cloud-1
# A remediation transition needs the original PR and a real branch worktree.
printf '{"branch":"main"}\n' >"$state/runs/run-f/branch.json"
(cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s13)" node "$writer" bind-pr --slate s13 --session alice --run-id run-f --number 493 --url https://github.com/example/repo/pull/493 --at 2026-01-01T00:06:30Z) >/dev/null
rf --stage implement --exit remediating --at 2026-01-01T00:07:00Z >/dev/null
rf --stage integration --exit fixed --at 2026-01-01T00:08:00Z \
    --remediation-head "$fix_head" --remediation-findings integration-r1-codex-cloud-1,challenge-r1-codex-adversarial-2 >/dev/null
[ "$(jq -c '.stage_transitions[-1].remediation' "$state/runs/run-f/run.json")" = \
    "{\"head\":\"$fix_head\",\"findings\":[\"integration-r1-codex-cloud-1\",\"challenge-r1-codex-adversarial-2\"]}" ] ||
    fail "the integration re-entry did not record the remediation push"
(cd "$repo" && node "$writer" lock release --slate s13 --session alice --owner-token "$(token_for s13)") >/dev/null
pass "a remediation push is recorded on the integration re-entry, and refused anywhere else"

# Start just before the omitted transition, then replay its historical result.
recovery_id=run-integration-recovered-reentry-accepted
recovery_fixture="$tool_root/ai/schemas/fixtures/exit/integration-recovered-reentry-accepted/run"
recovery_dir="$state/runs/$recovery_id"
new_run "$recovery_id"
write_plan s-recovery "2458:$recovery_id"
acquire s-recovery alice
recovery_write() {
    (cd "$repo" && RUN_RECORD_OWNER_TOKEN="${recovery_token:-$(token_for s-recovery)}" node "$writer" "$@" \
        --slate s-recovery --session alice --run-id "$recovery_id")
}
printf '{"branch":"main"}\n' >"$recovery_dir/branch.json"
recovery_head="$(git -C "$repo" rev-parse main)"
mkdir -p "$recovery_dir/passes"
jq '.interventions = [] | .stage_transitions |= .[:-1] | del(.stage_transitions[-1].exit) | .receipts |= .[:-2]' \
    "$recovery_fixture/run.json" >"$tmp/before-return.json"
cp "$tmp/before-return.json" "$recovery_dir/run.json"
for reviewed_head in 0101010101010101010101010101010101010101 "$recovery_head"; do
    jq --arg head "$reviewed_head" '(.head, .payload.codex_cycle.head, .payload.codex_cycle.accepted.reviewed_commit) = $head' \
        "$recovery_fixture/passes/integration-r1-integrator.json" >"$recovery_dir/passes/integration-r1-integrator.json"
    expect_refused "bare re-entry after review" "$recovery_head" recovery_write transition --stage integration --exit fixed
    expect_refused "missing flags" "--remediation-head and --remediation-findings" recovery_write transition --stage integration --exit fixed
    cmp "$tmp/before-return.json" "$recovery_dir/run.json" || fail "bare return modified history"
done
pass "a reviewed loop refuses a bare re-entry on both changed and unchanged heads"

cp -R "$recovery_fixture/." "$recovery_dir/"
jq '.interventions = []' "$recovery_fixture/run.json" >"$tmp/missing.json"
cp "$tmp/missing.json" "$recovery_dir/run.json"
recovery_fix=0202020202020202020202020202020202020202
recovery_finding=integration-r1-codex-cloud-1
recover_loop() {
    recovery_write recover-remediation --transition-index "$1" --remediation-head "$2" \
        --remediation-findings "$3" --at 2026-10-08T00:11:00Z
}
recovery_token=wrong expect_refused "non-owner repair" "owner token does not match" recover_loop 7 "$recovery_fix" "$recovery_finding"
expect_refused "ordinary note cannot bypass recovery" "use recover-remediation" recovery_write intervention --kind other \
    --note "$(jq -r '.interventions[0].note' "$recovery_fixture/run.json")"
for bad_repair in \
    "5|$recovery_fix|$recovery_finding|re-entry index" \
    "7|$recovery_head|$recovery_finding|head must match" \
    "7|$recovery_fix|integration-r2-codex-cloud-1|finding ids" \
    "7|$recovery_fix|$recovery_finding,$recovery_finding|finding ids" \
    "7|$recovery_fix||finding ids"; do
    IFS='|' read -r index head ids reason <<<"$bad_repair"
    expect_refused "bad repair $bad_repair" "$reason" recover_loop "$index" "$head" "$ids"
done
cmp "$tmp/missing.json" "$recovery_dir/run.json" || fail "refused recovery changed history"
recover_loop 7 "$recovery_fix" "$recovery_finding" >/dev/null
expect_refused "duplicate repair" "re-entry index" recover_loop 7 "$recovery_fix" "$recovery_finding"
jq -e --slurpfile expected "$recovery_fixture/run.json" '. == $expected[0]' "$recovery_dir/run.json" >/dev/null ||
    fail "recovery must append only the intervention pinned by the exit fixture"

# A full verification loop returns from security instead of directly from implement.
jq '[
    {stage:"verify",entered_at:"2026-10-08T00:07:00Z"},
    {stage:"security",entered_at:"2026-10-08T00:07:30Z"}
] as $path |
    .stage_transitions |= (.[:-1] + ($path | map(. + {exit:"done"})) + .[-1:]) |
    .receipts |= (.[:-2] + ($path | map(. + {kind:"transition"})) + .[-2:])' \
    "$tmp/missing.json" >"$tmp/security-return.json"
jq '.stage_transitions |= .[:-1] | del(.stage_transitions[-1].exit) | .receipts |= .[:-2]' \
    "$tmp/security-return.json" >"$recovery_dir/run.json"
expect_refused "bare return through security" "$recovery_head" recovery_write transition --stage integration --exit fixed
cp "$tmp/security-return.json" "$recovery_dir/run.json"
# A fix-only subset must not hide other code changes in the same round.
jq '.payload.findings += [
    {id:"integration-r1-codex-cloud-2",body:"restructure",source_id:"9011"},
    {id:"integration-r1-codex-cloud-3",body:"delete",source_id:"9012"}
]' "$recovery_fixture/passes/integration-r1-integrator.json" >"$recovery_dir/passes/integration-r1-integrator.json"
jq '.adjudications += [
    (.adjudications[0] + {finding_id:"integration-r1-codex-cloud-2",disposition:"restructure"}),
    (.adjudications[0] + {finding_id:"integration-r1-codex-cloud-3",disposition:"delete"})
]' "$recovery_fixture/adjudications/integration-r1.json" >"$recovery_dir/adjudications/integration-r1.json"
expect_refused "incomplete mixed round" "finding ids" recover_loop 9 "$recovery_fix" "$recovery_finding"
recover_loop 9 "$recovery_fix" "$recovery_finding,integration-r1-codex-cloud-2,integration-r1-codex-cloud-3" >/dev/null
jq -e --slurpfile original "$tmp/security-return.json" '(.interventions = []) == $original[0] and
    (.interventions[0].note | split(" v1 ")[1] | fromjson | .index == 9)' "$recovery_dir/run.json" >/dev/null ||
    fail "recovery through security must bind the original integration return"
pass "a return through security requires a record and recovers all fix, restructure and delete IDs"
(cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-recovery)" node "$writer" lock release --slate s-recovery --session alice) >/dev/null
pass "owner recovery proves position, reviewed head and fix IDs without changing the original loop"

# Integration results use the same immutable writer as confidence passes, but
# their coordinates are payload.integration_round plus the stable integrator
# producer name.  This covers a recovery where a producer and an empty
# adjudication already exist on disk: identical bytes are adopted only after
# the fresh stage/head/time/schema checks, and a changed replay is refused.
new_run run-integrator
write_plan s-integrator 21:run-integrator
acquire s-integrator alice
ri() { (cd "$repo" && node "$writer" transition --slate s-integrator --session alice --owner-token "$(token_for s-integrator)" --run-id run-integrator "$@"); }
rri() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$writer" "$@" --slate s-integrator --session alice); }
for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
    bound=()
    [ "${step%%:*}" != security ] || bound=(advance_bound run-integrator challenge)
    ${bound[@]+"${bound[@]}"} ri --stage "${step%%:*}" --exit "${step#*:}" --at 2026-01-01T00:06:00Z >/dev/null
done
integration_branch="fixture-run-integrator"
integration_base="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" branch "$integration_branch" "$integration_base"
git -C "$repo" checkout -q "$integration_branch"
printf 'reviewed carry fixture\n' >"$repo/reviewed-carry.txt"
git -C "$repo" add reviewed-carry.txt
git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "reviewed carry fixture"
mkdir -p "$state/runs/run-integrator/passes" "$state/runs/run-integrator/adjudications"
printf '{"branch":"%s"}\n' "$integration_branch" >"$state/runs/run-integrator/branch.json"
resolve_fixture_policy "$state/runs/run-integrator/policy.json" 0
integration_head="$(git -C "$repo" rev-parse "$integration_branch")"
integration_pass="$tmp/integration-r1-integrator.json"
jq --arg head "$integration_head" '
  .run = {run_id:"run-integrator",initiated_by:"human"}
  | .head = $head
  | .produced_at = "2026-10-01T00:00:00Z"
  | .payload.settled_at = "2026-10-01T00:00:00Z"
  | .payload.codex_cycle = null
' "$asset_dir/../../../../schemas/fixtures/result.integrator.schema/valid/verdict-clean.json" >"$integration_pass"
jq '.payload.checks[0].bucket = "pending"' \
    "$integration_pass" >"$tmp/integration-pending.json"
expect_refused "integrator receipt with pending checks" "pending checks cannot be admitted as an integrator receipt" \
    rri receipt --run-id run-integrator --pass "$tmp/integration-pending.json"
jq '.payload.checks[0].bucket = "pass" | .payload.verdict = "pending" |
    .payload.codex_cycle = {head:.head,cycle:1,attempt:1,trigger_comment_id:"1001",exit_code:11} |
    del(.payload.applied_dispositions)' \
    "$integration_pass" >"$tmp/integration-pending-review.json"
expect_refused "integrator receipt with a pending review after CI settled" "is not a completed observation" \
    rri receipt --run-id run-integrator --pass "$tmp/integration-pending-review.json"
jq '.payload.checks[0].bucket = "pass" | .payload.verdict = "pending" |
    .payload.codex_cycle = {head:.head,cycle:1,attempt:2,trigger_comment_id:"1001",exit_code:12} |
    del(.payload.applied_dispositions)' \
    "$integration_pass" >"$tmp/integration-retrying-review.json"
expect_refused "integrator receipt while a review retry is pending" "is not a completed observation" \
    rri receipt --run-id run-integrator --pass "$tmp/integration-retrying-review.json"
# An integrator may report findings while one finder is still pending, or while
# the Codex reader has a transient failure.  Those are useful live diagnostics,
# but neither is a completed observation that the public writer may retain.
jq '.payload.verdict = "findings" | .payload.findings = [{id:"integration-r1-human-1",body:"human finding",source_id:"1004"}] |
    .payload.finder_cycles = [{finder:"coderabbit-cloud",head:.head,cycle:1,attempt:1,exit_code:11}] |
    del(.payload.applied_dispositions)' \
    "$integration_pass" >"$tmp/integration-pending-finder.json"
expect_refused "integrator receipt with a pending finder after CI settled" "finder_cycles[0] (coderabbit-cloud): checker exit_code 11 is not a completed observation" \
    rri receipt --run-id run-integrator --pass "$tmp/integration-pending-finder.json"
jq '.payload.verdict = "findings" | .payload.findings = [{id:"integration-r1-human-1",body:"human finding",source_id:"1004"}] |
    .payload.codex_cycle = {head:.head,cycle:1,attempt:1,trigger_comment_id:"1001",exit_code:16} |
    del(.payload.applied_dispositions)' \
    "$integration_pass" >"$tmp/integration-transient-codex.json"
expect_refused "integrator receipt with a transient Codex read after CI settled" "codex_cycle: checker exit_code 16 is not a completed observation" \
    rri receipt --run-id run-integrator --pass "$tmp/integration-transient-codex.json"
[ ! -e "$state/runs/run-integrator/passes/integration-r1-integrator.json" ] ||
    fail "an incomplete observation consumed the immutable integration receipt slot"
jq '.payload.codex_cycle={head:.head,cycle:3,attempt:1,trigger_comment_id:"200",exit_code:0}' "$integration_pass" >"$tmp/integration-gap.json"
expect_refused "uncaptured cycle/carry/released reservation cannot silently skip ordinal history" "integration-history-incomplete" \
    rri receipt --run-id run-integrator --pass "$tmp/integration-gap.json"
rri receipt --run-id run-integrator --pass "$integration_pass" >/dev/null
[ -f "$state/runs/run-integrator/passes/integration-r1-integrator.json" ] ||
    fail "integrator receipt was not published under its stable coordinates"
rri receipt --run-id run-integrator --pass "$integration_pass" >/dev/null
jq '.producer.model = "different-producer-bytes"' "$integration_pass" >"$tmp/integration-replay-changed.json"
expect_refused "integrator receipt changed replay" "already receipted with different content" \
    rri receipt --run-id run-integrator --pass "$tmp/integration-replay-changed.json"
jq -n --arg head "$integration_head" '{schema:2,run_id:"run-integrator",stage:"integration",round:1,reviewed_head:$head,adjudications:[]}' \
    >"$tmp/integration-r1-adjudication.json"
rri adjudicate --run-id run-integrator --file "$tmp/integration-r1-adjudication.json" >/dev/null
[ -f "$state/runs/run-integrator/adjudications/integration-r1.json" ] ||
    fail "integration adjudication was not published with its receipted pass"

# harmon-devkit#1897: the receipt owns de-duplication. A collector result that
# observed exactly what the latest receipted pass of this integration entry
# observed is a duplicate wakeup: it publishes nothing and no second pass is
# counted. A byte-identical replay stays a silent no-op, different state under
# a receipted ordinal stays refused, and any real change is a real pass.
# Cap 0 keeps the cycle null, so no live review authority is involved.
new_run run-collector
write_plan s-collector 1897:run-collector
acquire s-collector alice
collector() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-collector)" node "$writer" "$@" --slate s-collector --session alice --run-id run-collector); }
for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
    bound=()
    [ "${step%%:*}" != security ] || bound=(advance_bound run-collector challenge)
    ${bound[@]+"${bound[@]}"} collector transition --stage "${step%%:*}" --exit "${step#*:}" --at 2026-01-01T00:06:00Z >/dev/null
done
collector_dir="$state/runs/run-collector"
git -C "$repo" branch fixture-run-collector "$integration_head"
printf '{"branch":"fixture-run-collector"}\n' >"$collector_dir/branch.json"
resolve_fixture_policy "$collector_dir/policy.json" 0
jq --arg head "$integration_head" '
  .run.run_id = "run-collector" | .head = $head | .payload.codex_cycle = null
  | .payload.collection.snapshot.head = $head
  | .produced_at = "2026-10-01T00:00:00Z" | .payload.settled_at = .produced_at
' "$asset_dir/../../../../schemas/fixtures/result.integrator.schema/valid/collection-clean-stable-head.json" >"$tmp/collector-r1.json"
collector receipt --pass "$tmp/collector-r1.json" >/dev/null
# collector_case LABEL EXPECTED RECEIPTS MUTATION — apply MUTATION to the
# receipted round-1 result, submit it, and require EXPECTED in the answer and
# RECEIPTS pass receipts. `refused` is exit 1 naming the immutable pass, and
# `refused: TEXT` is exit 1 naming TEXT and never a duplicate wakeup.
collector_case() {
    local label="$1" expected="$2" receipts="$3" mutation="$4" answer status=0
    jq "$mutation" "$tmp/collector-r1.json" >"$tmp/collector-case.json"
    answer="$(collector receipt --pass "$tmp/collector-case.json" 2>&1)" || status=$?
    if [ "$expected" = refused ]; then
        [ "$status" -eq 1 ] && grep -qF 'already receipted with different content' <<<"$answer" ||
            fail "collector receipt, $label: expected the immutable-pass refusal, got $status: $answer"
    elif [ "${expected#refused: }" != "$expected" ]; then
        [ "$status" -eq 1 ] && grep -qF -- "${expected#refused: }" <<<"$answer" && ! grep -qF 'duplicate wakeup' <<<"$answer" ||
            fail "collector receipt, $label: expected the refusal '${expected#refused: }', got $status: $answer"
    else
        [ "$status" -eq 0 ] && grep -qF -- "$expected" <<<"$answer" ||
            fail "collector receipt, $label: expected '$expected', got $status: $answer"
    fi
    [ "$(jq '[.receipts[] | select(.kind == "pass")] | length' "$collector_dir/run.json")" -eq "$receipts" ] ||
        fail "collector receipt, $label: expected $receipts pass receipt(s) in run.json"
    [ "$(find "$collector_dir/passes" -name 'integration-r*-integrator.json' | wc -l)" -eq "$receipts" ] ||
        fail "collector receipt, $label: expected $receipts published pass file(s)"
}
collector_adjudicate() {
    jq -n --arg head "$2" --argjson round "$1" '{schema:2,run_id:"run-collector",stage:"integration",round:$round,reviewed_head:$head,adjudications:[]}' \
        >"$tmp/collector-adjudication.json"
    collector adjudicate --file "$tmp/collector-adjudication.json" >/dev/null
}
collector_again='.produced_at = "2026-10-01T00:05:00Z" | .payload.settled_at = .produced_at'
collector_case "byte-identical replay" "no change (already recorded)" 1 '.'
collector_case "unchanged state re-collected under the receipted ordinal" "duplicate wakeup" 1 "$collector_again"
collector_case "changed checks under the receipted ordinal" refused 1 "$collector_again | .payload.checks[0].run_id = \"2001\""
collector_adjudicate 1 "$integration_head"
collector_case "unchanged state re-collected as the next pass by a second wakeup" "duplicate wakeup: the head, review cycle and review activity are unchanged since integration-r1-integrator" 1 \
    "$collector_again | .payload.integration_round = 2 | .payload.collection.trigger = \"pending-result\""
collector_case "review activity moved" "pass receipt integration-r2-integrator" 2 \
    "$collector_again | .payload.integration_round = 2 | .payload.collection.trigger = \"late-review\" | .payload.collection.snapshot.activity = (\"f\" * 64)"
collector_adjudicate 2 "$integration_head"
collector_head="$(git -C "$repo" -c user.name=t -c user.email=t@t commit-tree -p "$integration_head" -m "base catch-up fixture" "$integration_head^{tree}")"
git -C "$repo" branch -f fixture-run-collector "$collector_head"
collector_case "the head moved under a base catch-up with fresh CI" "pass receipt integration-r3-integrator" 3 \
    "$collector_again | .payload.integration_round = 3 | .payload.collection.trigger = \"base-catch-up\" | .head = \"$collector_head\" | .payload.collection.snapshot = {head: \"$collector_head\", activity: (\"f\" * 64)} | .payload.checks[0].run_id = \"2002\""
# challenge-r1-codex-adversarial-3: admission comes before de-duplication. The
# round-3 state resubmitted after the branch moved, under a wrong ordinal, or
# by a producer below the tier floor is refused exactly as before, never
# answered as a duplicate; the same state on the live head is still one.
collector_r3="$collector_again | .payload.integration_round = 4 | .head = \"$collector_head\" | .payload.collection.snapshot = {head: \"$collector_head\", activity: (\"f\" * 64)} | .payload.checks[0].run_id = \"2002\""
collector_adjudicate 3 "$collector_head"
collector_case "the round-3 state re-collected as the next pass is still a duplicate" "duplicate wakeup" 3 "$collector_r3"
collector_case "the round-3 state under a wrong ordinal" "refused: the next unadjudicated integration round is 4" 3 \
    "$collector_r3 | .payload.integration_round = 9"
collector_case "the round-3 state from a producer below the tier floor" "refused: is below the run's resolved integrator tier" 3 \
    "$collector_r3 | .producer.tier = \"local\""
collector_moved="$(git -C "$repo" -c user.name=t -c user.email=t@t commit-tree -p "$collector_head" -m "remediation fixture" "$integration_head^{tree}")"
git -C "$repo" branch -f fixture-run-collector "$collector_moved"
collector_case "the round-3 state resubmitted after the branch moved" "refused: it reviewed $collector_head, not fixture-run-collector's head $collector_moved" 3 \
    "$collector_r3 | .payload.collection.trigger = \"remediation-push\""
(cd "$repo" && node "$writer" lock release --slate s-collector --session alice --owner-token "$(token_for s-collector)") >/dev/null
pass "a duplicate wakeup over unchanged state records no second collector pass; replay, changed state, genuine movement and inadmissible results keep their outcomes"

# The public owner-only capture command must retain a complete reserve/attach
# chain as immutable rulings; receipt authentication reads those bytes rather
# than mutable checker state. Stub only the live observations this command owns.
capture_bin="$tmp/capture-bin"
mkdir -p "$capture_bin"
cat >"$capture_bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *'repos/example/repo/issues/comments/'*'/reactions?per_page=100'*)
    if [ "${CAPTURE_CLEAN:-}" = 1 ]; then
      printf '[[{"id":901,"content":"+1","created_at":"%s","user":{"id":199175422,"login":"chatgpt-codex-connector[bot]","type":"Bot"}}]]\n' "${CAPTURE_REACTION_AT:-2026-10-01T00:22:00Z}"
    else
      printf '%s\n' '[[]]'
    fi ;;
  *'pr view 493 --repo example/repo --json baseRefOid --jq .baseRefOid'*)
    printf '%s\n' "${CAPTURE_BASE:?}" ;;
  *'pr view 493 --repo example/repo --json state,isDraft,headRefOid,headRefName'*)
    printf '{"state":"%s","isDraft":%s,"headRefOid":"%s","headRefName":"%s"}\n' "${CAPTURE_PR_STATE:-OPEN}" "${CAPTURE_DRAFT:-true}" "${CAPTURE_HEAD:?}" "${CAPTURE_BRANCH:-fixture-run-integrator}" ;;
  *'pr view 493 --repo example/repo --json state,isDraft,headRefOid'*)
    printf '{"state":"%s","isDraft":%s,"headRefOid":"%s"}\n' "${CAPTURE_PR_STATE:-OPEN}" "${CAPTURE_DRAFT:-true}" "${CAPTURE_HEAD:?}" ;;
  *'pr view 493 --repo example/repo --json headRefOid,state'*)
    printf '{"state":"OPEN","headRefOid":"%s"}\n' "${CAPTURE_HEAD:?}" ;;
  *'contents/agent-registry.json?ref='*)
    if [ "${CAPTURE_CUSTOM:-}" = 1 ] && [ "${CAPTURE_CODEX_SETTLEMENT:-}" != 1 ]; then cat "$(dirname "$0")/custom-registry.b64"; else cat "$(dirname "$0")/registry.b64"; fi ;;
  *'repos/example/repo/issues/comments/902'*)
    jq -n --arg head "${CAPTURE_HEAD:?}" --argjson actor "${CAPTURE_CUSTOM_ACTOR:-175728472}" --arg suffix "${CAPTURE_CUSTOM_SUFFIX:-}" \
      --arg at "${CAPTURE_CUSTOM_AT:-2026-10-01T00:22:00Z}" \
      '{id:902,body:("**P2** custom finding" + $suffix + "\n\n**Reviewed commit:** `" + $head + "`"),issue_url:"https://api.github.com/repos/example/repo/issues/493",created_at:$at,updated_at:$at,user:{id:$actor,login:(if $actor == 199175422 then "chatgpt-codex-connector[bot]" else "Copilot" end),type:"Bot"}}' ;;
  *'repos/example/repo/issues/comments/200'*)
    printf '%s\n' '{"id":200,"body":"@codex review","issue_url":"https://api.github.com/repos/example/repo/issues/493","created_at":"2026-10-01T00:07:00Z","user":{"id":37220977,"login":"fixture-owner","type":"User"}}' ;;
  *'repos/example/repo/issues/comments/201'*)
    printf '%s\n' '{"id":201,"body":"@codex review","issue_url":"https://api.github.com/repos/example/repo/issues/493","created_at":"2026-10-01T00:21:00Z","user":{"id":37220977,"login":"fixture-owner","type":"User"}}' ;;
  *'repos/example/repo/issues/comments/202'*)
    printf '{"id":202,"body":"@codex review","issue_url":"https://api.github.com/repos/example/repo/issues/493","created_at":"%s","user":{"id":37220977,"login":"fixture-owner","type":"User"}}\n' "${CAPTURE_TRIGGER_AT:-2026-10-01T00:24:00Z}" ;;
  *'users/chatgpt-codex-connector[bot]'*)
    printf '%s\n' '{"id":199175422,"login":"chatgpt-codex-connector[bot]","type":"Bot"}' ;;
  *'users/copilot-pull-request-reviewer[bot]'*)
    printf '%s\n' '{"id":175728472,"login":"copilot-pull-request-reviewer[bot]","type":"Bot"}' ;;
  *'users/Copilot'*)
    printf '%s\n' '{"id":175728472,"login":"Copilot","type":"Bot"}' ;;
  *'repos/example/repo/issues/493/timeline'*)
    # The canonical checker reads ordinary timeline evidence through gh's
    # paginated slurp form, while the public writer requests individual,
    # projected pages.  Model both transports: returning a raw writer page to
    # the checker would turn this fixture mismatch into a false regression.
    if [[ "$*" == *'--paginate'* && "$*" == *'--slurp'* ]]; then
      printf '%s\n' '[[]]'
    elif [ "${CAPTURE_REQUESTED_REVIEWER:-}" = large ] || [ "${CAPTURE_REQUESTED_REVIEWER:-}" = paginated-ambiguous ]; then
      timeline_query="${*#*timeline\?}"
      timeline_page="${timeline_query##*&page=}"
      timeline_page="${timeline_page%% *}"
      # `gh --jq` projects the useful event shape before Node receives a page.
      # Deliberately return a >1 MiB raw body without that projection: a raw
      # timeline collector must fail instead of masking the regression.
      if [[ "$*" != *'--jq'* ]]; then
        printf '{"event":"commented","body":"['
        head -c 1200000 /dev/zero | tr '\0' x
        printf ']"}\n'
      elif [ "$timeline_page" = 1 ]; then
        printf '['
        if [ "${CAPTURE_REQUESTED_REVIEWER:-}" = paginated-ambiguous ]; then
          printf '%s' '{"event":"review_requested","created_at":"2026-10-01T00:07:00Z","actor":{"id":37220977},"review_requester":{"id":37220977},"requested_reviewer":{"id":175728472}}'
        else
          printf '%s' '{"event":"commented"}'
        fi
        for _ in $(seq 1 99); do printf ',{"event":"commented"}'; done
        printf ']\n'
      elif [ "$timeline_page" = 2 ]; then
        if [ "${CAPTURE_REQUESTED_REVIEWER:-}" = paginated-ambiguous ]; then
          printf '%s\n' '[{"event":"review_requested","created_at":"2026-10-01T00:07:01Z","actor":{"id":37220977},"review_requester":{"id":37220977},"requested_reviewer":{"id":175728472}}]'
        else
          printf '%s\n' '[{"event":"review_requested","created_at":"2026-10-01T00:07:00Z","actor":{"id":37220977},"review_requester":{"id":37220977},"requested_reviewer":{"id":175728472}}]'
        fi
      else
        printf '%s\n' '[]'
      fi
    elif [ "${CAPTURE_REQUESTED_REVIEWER:-}" = 1 ]; then
      printf '%s\n' '[{"event":"review_requested","created_at":"2026-10-01T00:07:00Z","actor":{"id":37220977},"review_requester":{"id":37220977},"requested_reviewer":{"id":175728472,"login":"copilot-pull-request-reviewer[bot]"}}]'
    elif [ "${CAPTURE_REQUESTED_REVIEWER:-}" = absent ]; then
      printf '%s\n' '[]'
    elif [ "${CAPTURE_REQUESTED_REVIEWER:-}" = ambiguous ]; then
      printf '%s\n' '[{"event":"review_requested","created_at":"2026-10-01T00:07:00Z","actor":{"id":37220977},"review_requester":{"id":37220977},"requested_reviewer":{"id":175728472}},{"event":"review_requested","created_at":"2026-10-01T00:07:01Z","actor":{"id":37220977},"review_requester":{"id":37220977},"requested_reviewer":{"id":175728472}}]'
    elif [ "${CAPTURE_REQUESTED_REVIEWER:-}" = wrong-reviewer ]; then
      printf '%s\n' '[{"event":"review_requested","created_at":"2026-10-01T00:07:00Z","actor":{"id":37220977},"review_requester":{"id":37220977},"requested_reviewer":{"id":42}}]'
    elif [ "${CAPTURE_REQUESTED_REVIEWER:-}" = retry-too-short ]; then
      printf '%s\n' '[{"event":"review_requested","created_at":"2026-10-01T00:08:00Z","actor":{"id":37220977},"review_requester":{"id":37220977},"requested_reviewer":{"id":175728472}}]'
    elif [ "${CAPTURE_REQUESTED_REVIEWER:-}" = retry-valid ]; then
      printf '%s\n' '[{"event":"review_requested","created_at":"2026-10-01T00:21:00Z","actor":{"id":37220977},"review_requester":{"id":37220977},"requested_reviewer":{"id":175728472}}]'
    elif [ "${CAPTURE_REQUESTED_REVIEWER:-}" = malformed-owner ]; then
      printf '%s\n' '[{"event":"review_requested","created_at":"2026-10-01T00:07:00Z","actor":{},"review_requester":{},"requested_reviewer":{"id":175728472}}]'
    else
      printf '%s\n' '[]'
    fi ;;
  *'repos/example/repo/pulls/493/reviews?per_page=100'*)
    if [ "${CAPTURE_INLINE:-}" = 1 ]; then
      jq -cn --arg h "$CAPTURE_HEAD" '[[{id:904,submitted_at:"2026-10-01T00:23:00Z",commit_id:$h,
        body:("### Codex Review\n\nHere are some automated review suggestions for this pull request.\n\n**Reviewed commit:** `" + $h + "`"),
        user:{id:199175422,login:"chatgpt-codex-connector[bot]",type:"Bot"}}]]'
    elif [ "${CAPTURE_REQUESTED_REVIEWER:-}" = 1 ] || [ "${CAPTURE_REQUESTED_REVIEWER:-}" = large ] || [ "${CAPTURE_REQUESTED_REVIEWER:-}" = retry-valid ]; then
      printf '[[{"id":903,"submitted_at":"2026-10-01T00:22:00Z","commit_id":"%s","user":{"id":175728472,"login":"Copilot","type":"Bot"}}]]\n' "${CAPTURE_HEAD:?}"
    else
      printf '%s\n' '[[]]'
    fi ;;
  *'repos/example/repo/pulls/493/comments?per_page=100'*)
    comment_jq=
    comment_slurp=no
    comment_template=no
    while [ "$#" -gt 0 ]; do
      case "$1" in
      --jq) shift; comment_jq="${1:-}" ;;
      --slurp) comment_slurp=yes ;;
      --template) comment_template=yes ;;
      esac
      shift
    done
    if [ "$comment_slurp" = yes ] && { [ -n "$comment_jq" ] || [ "$comment_template" = yes ]; }; then
      echo 'the `--slurp` option is not supported with `--jq` or `--template`' >&2
      exit 1
    fi
    if [ "${CAPTURE_PRE_CYCLE:-}" = 1 ]; then
      comment_pages="$(jq -cn --arg source "${CAPTURE_PRE_CYCLE_SOURCE:?}" --arg reply "${CAPTURE_PRE_CYCLE_REPLY:?}" \
        --arg source_updated_at "${CAPTURE_PRE_CYCLE_SOURCE_UPDATED_AT:-2026-10-01T00:01:00Z}" \
        --arg reply_updated_at "${CAPTURE_PRE_CYCLE_REPLY_UPDATED_AT:-2026-10-01T00:02:00Z}" \
        --argjson source_root "${CAPTURE_PRE_CYCLE_SOURCE_ROOT:-null}" \
        --argjson reply_root "${CAPTURE_PRE_CYCLE_REPLY_ROOT:-4483086823}" \
        --arg batch_reply "${CAPTURE_PRE_CYCLE_BATCH_REPLY:-}" '[[
        {id:4483086823,body:"<!-- CodeRabbit -->\n\n**Minor** registry-path defect",original_commit_id:$source,commit_id:$source,
          created_at:"2026-10-01T00:01:00Z",updated_at:$source_updated_at,
          user:{id:136622811,login:"coderabbitai[bot]",type:"Bot"}} + (if $source_root == null then {} else {in_reply_to_id:$source_root} end),
        {id:4483740368,in_reply_to_id:$reply_root,body:$reply,
          created_at:"2026-10-01T00:02:00Z",updated_at:$reply_updated_at,
          user:{id:37220977,login:"fixture-owner",type:"User"}}
      ] + (if $batch_reply == "" then [] else [
        {id:4483086824,body:"<!-- CodeRabbit -->\n\n**Minor** second registry-path defect",original_commit_id:$source,commit_id:$source,
          created_at:"2026-10-01T00:01:30Z",updated_at:"2026-10-01T00:01:30Z",
          user:{id:136622811,login:"coderabbitai[bot]",type:"Bot"}},
        {id:4483740369,in_reply_to_id:4483086824,body:$batch_reply,
          created_at:"2026-10-01T00:02:30Z",updated_at:"2026-10-01T00:02:30Z",
          user:{id:37220977,login:"fixture-owner",type:"User"}}
      ] end)]')"
    elif [ "${CAPTURE_INLINE:-}" = 1 ]; then
      comment_pages="$(jq -cn --arg h "$CAPTURE_HEAD" --arg reply "${CAPTURE_INLINE_REPLIED:-}" '[[
        {id:905,body:"**P2** inline finding",original_commit_id:$h,commit_id:$h,pull_request_review_id:904,
          created_at:"2026-10-01T00:23:00Z",updated_at:"2026-10-01T00:23:00Z",
          user:{id:199175422,login:"chatgpt-codex-connector[bot]",type:"Bot"}},
        (if $reply == "1" then {id:906,in_reply_to_id:905,body:"Declined with fixture evidence",author_association:"OWNER",
          created_at:"2026-10-01T00:24:00Z",user:{id:37220977,type:"User"}} else empty end)]]')"
    else comment_pages='[[]]'; fi
    if [ -n "$comment_jq" ]; then
      while IFS= read -r comment_page; do
        printf '%s\n' "$comment_page" | jq -c "$comment_jq"
      done < <(printf '%s\n' "$comment_pages" | jq -c '.[]')
    else
      printf '%s\n' "$comment_pages"
    fi ;;
  *'repos/example/repo/pulls/493'*)
    printf '{"base":{"sha":"%s"},"head":{"sha":"%s"},"user":{"id":37220977}}\n' "${CAPTURE_BASE:?}" "${CAPTURE_HEAD:?}" ;;
  *'repos/example/repo/commits/'*'/check-suites?per_page=100'*)
    printf '%s\n' '[{"check_suites":[]}]' ;;
  *"repos/example/repo/commits/${CAPTURE_ORIGIN_HEAD:-__missing__}"*)
    printf '{"sha":"%s","commit":{"author":{"date":"2026-10-01T00:00:00Z"},"committer":{"date":"2026-10-01T00:00:00Z"}}}\n' "${CAPTURE_ORIGIN_HEAD:?}" ;;
  *'repos/example/repo/commits/'*)
    printf '%s\n' "{\"sha\":\"${CAPTURE_HEAD:?}\",\"commit\":{\"author\":{\"date\":\"2026-10-01T00:00:00Z\"},\"committer\":{\"date\":\"2026-10-01T00:00:00Z\"}}}" ;;
  *'repos/example/repo/issues/493/comments?per_page=100'*)
    if [ "${CAPTURE_CUSTOM:-}" = 1 ]; then
      "$0" api repos/example/repo/issues/comments/902 | jq -s '[.]'
    elif [ "${CAPTURE_FINDING:-}" = 1 ]; then
      printf '[[{"id":902,"created_at":"2026-10-01T00:24:00Z","body":"**P1** late finding\\n\\n**Reviewed commit:** `%s`","user":{"id":199175422,"login":"chatgpt-codex-connector[bot]","type":"Bot"}}]]\n' "${CAPTURE_ORIGIN_HEAD:?}"
    elif [ "${CAPTURE_QUOTA_REPLY:-}" = 1 ]; then
      printf '[[{"id":907,"created_at":"2026-10-01T00:08:00Z","body":"You have reached your Codex usage limits for code reviews.","user":{"id":199175422,"login":"chatgpt-codex-connector[bot]","type":"Bot"}}]]\n'
    else
      printf '%s\n' '[[]]'
    fi ;;
  *'api user'*) printf '%s\n' '{"id":37220977}' ;;
  *) printf 'unexpected gh command: %s\n' "$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$capture_bin/gh"
cat >"$capture_bin/date" <<'EOF'
#!/usr/bin/env bash
# The retry reserve must create its own canonical reservation timestamp before
# the fixture's second owner request.  Keep that clock local to the checker
# invocation; source.reserved_at is deliberately unrelated and untrusted.
case "$*" in
  '-u +%s')
    if [ -n "${CAPTURE_EPOCH:-}" ]; then printf '%s\n' "$CAPTURE_EPOCH"; else exec /bin/date "$@"; fi
    ;;
  '-u +%Y-%m-%dT%H:%M:%SZ')
    if [ -n "${CAPTURE_NOW:-}" ]; then printf '%s\n' "$CAPTURE_NOW"; else exec /bin/date "$@"; fi
    ;;
  *) exec /bin/date "$@" ;;
esac
EOF
chmod +x "$capture_bin/date"
base64 <"$asset_dir/../../../../../agent-registry.json" >"$capture_bin/registry.b64"

# #1861: a reviewer can find a P1 after integration begins but before any
# Codex cycle exists (for example while initial CI/base reconciliation is
# pending). Exercise the public writer, its real authenticated comment reader,
# and the documented CLI flags rather than constructing run.json by hand.
# The source/fix commits are real local objects so the writer also proves the
# remediation head descends from the reviewed head.
pre_cycle_source="$(git -C "$repo" rev-parse HEAD)"
pre_cycle_fixed="$(git -C "$repo" commit-tree "${pre_cycle_source}^{tree}" -p "$pre_cycle_source" -m 'pre-cycle remediation fixture')"
pre_cycle_branch="fixture-run-pre-cycle"
git -C "$repo" branch -f "$pre_cycle_branch" "$pre_cycle_fixed"
pre_cycle_lane="$tmp/pre-cycle-bound-lane"
git -C "$repo" worktree add -q "$pre_cycle_lane" "$pre_cycle_branch"
pre_cycle_lane_git="$(git -C "$pre_cycle_lane" rev-parse --path-format=absolute --git-dir)"
[ "$pre_cycle_lane_git" != "$repo/.git" ] || fail "pre-cycle remediation fixture is not a linked worktree"
pre_cycle_source_digest="sha256:$(printf '%s' $'<!-- CodeRabbit -->\n\n**Minor** registry-path defect' | sha256sum | awk '{print $1}')"
pre_cycle_attestation="{\"disposition\":\"fix\",\"finding_id\":\"pre-cycle-coderabbit-4483086823\",\"source_comment_id\":4483086823,\"fixed_head\":\"$pre_cycle_fixed\",\"original_priority\":\"P1\",\"adjudicated_priority\":\"P1\"}"
pre_cycle_reply="<!-- dev-flow-pre-cycle-remediation: $pre_cycle_attestation -->"
pre_cycle_reply_digest="sha256:$(printf '%s' "$pre_cycle_reply" | sha256sum | awk '{print $1}')"
new_run run-pre-cycle
write_plan s-pre-cycle 1861:run-pre-cycle
acquire s-pre-cycle alice --issues 1861
printf '{"branch":"%s"}\n' "$pre_cycle_branch" >"$state/runs/run-pre-cycle/branch.json"
pre_write() {
    (cd "$pre_cycle_lane" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$pre_cycle_fixed" CAPTURE_BASE="$integration_base" \
        CAPTURE_PRE_CYCLE=1 CAPTURE_PRE_CYCLE_SOURCE="$pre_cycle_source" CAPTURE_PRE_CYCLE_REPLY="${CAPTURE_PRE_CYCLE_REPLY:-$pre_cycle_reply}" \
        RUN_RECORD_OWNER_TOKEN="$(token_for s-pre-cycle)" node "$writer" "$@" --slate s-pre-cycle --session alice --run-id run-pre-cycle)
}
for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
    bound=()
    [ "${step%%:*}" != security ] || bound=(advance_bound run-pre-cycle challenge)
    ${bound[@]+"${bound[@]}"} pre_write transition --stage "${step%%:*}" --exit "${step#*:}" --at 2026-10-01T00:00:00Z >/dev/null
done
pre_write bind-pr --number 493 --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:00:30Z >/dev/null
pre_cycle_args=(
    --remediation-head "$pre_cycle_fixed" --remediation-findings ''
    --pre-cycle-finding-id pre-cycle-coderabbit-4483086823
    --pre-cycle-original-priority P1 --pre-cycle-adjudicated-priority P1
    --pre-cycle-source-head "$pre_cycle_source" --pre-cycle-source-comment-id 4483086823
    --pre-cycle-source-actor-id 136622811 --pre-cycle-source-created-at 2026-10-01T00:01:00Z
    --pre-cycle-source-updated-at 2026-10-01T00:01:00Z
    --pre-cycle-source-digest "$pre_cycle_source_digest"
    --pre-cycle-verification-head "$pre_cycle_fixed" --pre-cycle-verification-reply-id 4483740368
    --pre-cycle-verification-actor-id 37220977 --pre-cycle-verification-created-at 2026-10-01T00:02:00Z
    --pre-cycle-verification-updated-at 2026-10-01T00:02:00Z
    --pre-cycle-verification-digest "$pre_cycle_reply_digest"
)
pre_cycle_run="$state/runs/run-pre-cycle/run.json"
# Recovery does not require a disabled Codex finder merely to read the
# independent orchestrator allowlist. A finding nested below an older thread
# root still receives its verification reply at that root.
printf '%s\n' '{"trusted_orchestrator_actor_ids":[37220977]}' >"$tmp/pre-cycle-trust-registry.json"
base64 <"$tmp/pre-cycle-trust-registry.json" >"$capture_bin/custom-registry.b64"
if ! (cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_PRE_CYCLE=1 \
    CAPTURE_PRE_CYCLE_SOURCE="$pre_cycle_source" CAPTURE_PRE_CYCLE_REPLY="$pre_cycle_reply" \
    CAPTURE_PRE_CYCLE_SOURCE_ROOT=4483000000 CAPTURE_PRE_CYCLE_REPLY_ROOT=4483000000 \
    CAPTURE_HEAD="$pre_cycle_fixed" CAPTURE_BASE="$integration_base" PRE_SOURCE="$pre_cycle_source" \
    PRE_FIXED="$pre_cycle_fixed" PRE_REPLY="$pre_cycle_reply" node --input-type=module -e '
      import { createHash } from "node:crypto";
      import { pathToFileURL } from "node:url";
      const { authenticatePreCycleRemediation } = await import(pathToFileURL(process.argv[1]).href);
      const digest = (body) => `sha256:${createHash("sha256").update(body, "utf8").digest("hex")}`;
      const errors = authenticatePreCycleRemediation({
        finding_id:"pre-cycle-coderabbit-4483086823", original_priority:"P1", adjudicated_priority:"P1",
        source:{comment_id:4483086823,author_actor_id:136622811,created_at:"2026-10-01T00:01:00Z",updated_at:"2026-10-01T00:01:00Z",head:process.env.PRE_SOURCE,body_digest:digest("<!-- CodeRabbit -->\n\n**Minor** registry-path defect")},
        verification:{head:process.env.PRE_FIXED,reply_id:4483740368,author_actor_id:37220977,created_at:"2026-10-01T00:02:00Z",updated_at:"2026-10-01T00:02:00Z",body_digest:digest(process.env.PRE_REPLY)}
      }, {record:{pr_bindings:[{number:493,url:"https://github.com/example/repo/pull/493"}]},repoDir:process.cwd()});
      if (errors.length) console.error(JSON.stringify(errors));
      process.exit(errors.length === 0 ? 0 : 1);
    ' "$asset_dir/lib/integrator-receipt-auth.mjs"); then
    fail "pre-cycle recovery rejected a trusted reply at a follow-up thread root or required an omitted Codex finder"
fi
pass "pre-cycle recovery reads trust independently and matches follow-up replies to their thread root"
# The authenticated source and remediation commits can belong to a foreign
# lane clone. The conductor has no copy of these objects, so only the recorded
# lane repository can prove ancestry.
foreign_pre_cycle="$tmp/pre-cycle-foreign"
git init -q -b main "$foreign_pre_cycle"
git -C "$foreign_pre_cycle" config user.name t
git -C "$foreign_pre_cycle" config user.email t@t
git -C "$foreign_pre_cycle" -c user.name=t -c user.email=t@t commit -q --allow-empty -m source
foreign_source="$(git -C "$foreign_pre_cycle" rev-parse HEAD)"
git -C "$foreign_pre_cycle" -c user.name=t -c user.email=t@t commit -q --allow-empty -m fixed
foreign_fixed="$(git -C "$foreign_pre_cycle" rev-parse HEAD)"
foreign_attestation="{\"disposition\":\"fix\",\"finding_id\":\"pre-cycle-coderabbit-4483086823\",\"source_comment_id\":4483086823,\"fixed_head\":\"$foreign_fixed\",\"original_priority\":\"P1\",\"adjudicated_priority\":\"P1\"}"
foreign_reply="<!-- dev-flow-pre-cycle-remediation: $foreign_attestation -->"
if ! (cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_PRE_CYCLE=1 CAPTURE_PRE_CYCLE_SOURCE="$foreign_source" \
    CAPTURE_PRE_CYCLE_REPLY="$foreign_reply" CAPTURE_HEAD="$foreign_fixed" CAPTURE_BASE="$integration_base" \
    PRE_SOURCE="$foreign_source" PRE_FIXED="$foreign_fixed" PRE_REPLY="$foreign_reply" PRE_REPO="$foreign_pre_cycle" node --input-type=module -e '
      import { createHash } from "node:crypto";
      import { pathToFileURL } from "node:url";
      const { authenticatePreCycleRemediation } = await import(pathToFileURL(process.argv[1]).href);
      const digest = (body) => `sha256:${createHash("sha256").update(body, "utf8").digest("hex")}`;
      const errors = authenticatePreCycleRemediation({
        finding_id:"pre-cycle-coderabbit-4483086823", original_priority:"P1", adjudicated_priority:"P1",
        source:{comment_id:4483086823,author_actor_id:136622811,created_at:"2026-10-01T00:01:00Z",updated_at:"2026-10-01T00:01:00Z",head:process.env.PRE_SOURCE,body_digest:digest("<!-- CodeRabbit -->\n\n**Minor** registry-path defect")},
        verification:{head:process.env.PRE_FIXED,reply_id:4483740368,author_actor_id:37220977,created_at:"2026-10-01T00:02:00Z",updated_at:"2026-10-01T00:02:00Z",body_digest:digest(process.env.PRE_REPLY)}
      }, {record:{pr_bindings:[{number:493,url:"https://github.com/example/repo/pull/493"}]},repoDir:process.env.PRE_REPO});
      process.exit(errors.length === 0 ? 0 : 1);
    ' "$asset_dir/lib/integrator-receipt-auth.mjs"); then
    fail "pre-cycle recovery did not use the supplied foreign repository for ancestry"
fi
pass "pre-cycle ancestry verification accepts commits only present in the recorded lane clone"
# Authentication must prove ancestry from the real graph, not a locally
# replaced one.  This replacement would make the unrelated source appear to
# be the remediation's parent to an unguarded `git merge-base` call.
pre_cycle_fake_source="$(git -C "$repo" commit-tree "${pre_cycle_source}^{tree}" -m 'unrelated pre-cycle source')"
pre_cycle_fake_attestation="{\"disposition\":\"fix\",\"finding_id\":\"pre-cycle-coderabbit-4483086823\",\"source_comment_id\":4483086823,\"fixed_head\":\"$pre_cycle_fixed\",\"original_priority\":\"P1\",\"adjudicated_priority\":\"P1\"}"
pre_cycle_fake_reply="<!-- dev-flow-pre-cycle-remediation: $pre_cycle_fake_attestation -->"
git -C "$repo" replace --graft "$pre_cycle_fixed" "$pre_cycle_fake_source"
if (cd "$pre_cycle_lane" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$pre_cycle_fixed" CAPTURE_BASE="$integration_base" \
    CAPTURE_PRE_CYCLE=1 CAPTURE_PRE_CYCLE_SOURCE="$pre_cycle_fake_source" CAPTURE_PRE_CYCLE_REPLY="$pre_cycle_fake_reply" \
    PRE_SOURCE="$pre_cycle_fake_source" PRE_FIXED="$pre_cycle_fixed" PRE_REPLY="$pre_cycle_fake_reply" node --input-type=module -e '
      import { createHash } from "node:crypto";
      import { pathToFileURL } from "node:url";
      const { authenticatePreCycleRemediation } = await import(pathToFileURL(process.argv[1]).href);
      const digest = (body) => `sha256:${createHash("sha256").update(body, "utf8").digest("hex")}`;
      const source = process.env.PRE_SOURCE;
      const fixed = process.env.PRE_FIXED;
      const errors = authenticatePreCycleRemediation({
        finding_id: "pre-cycle-coderabbit-4483086823", original_priority: "P1", adjudicated_priority: "P1",
        source: { comment_id: 4483086823, author_actor_id: 136622811, created_at: "2026-10-01T00:01:00Z", updated_at: "2026-10-01T00:01:00Z", head: source, body_digest: digest("<!-- CodeRabbit -->\\n\\n**Minor** registry-path defect") },
        verification: { head: fixed, reply_id: 4483740368, author_actor_id: 37220977, created_at: "2026-10-01T00:02:00Z", updated_at: "2026-10-01T00:02:00Z", body_digest: digest(process.env.PRE_REPLY) },
      }, { record: { pr_bindings: [{ number: 493, url: "https://github.com/example/repo/pull/493" }] }, repoDir: process.cwd() });
      process.exit(errors.some((error) => error.includes("is not a descendant")) ? 0 : 1);
    ' "$asset_dir/lib/integrator-receipt-auth.mjs"); then
    :
else
    fail "replace-ref fake ancestry was accepted for pre-cycle remediation"
fi
git -C "$repo" replace -d "$pre_cycle_fixed" >/dev/null
# Unlike replace refs, graft files have no command-line opt-out.  Their mere
# presence therefore refuses even otherwise valid ancestry evidence.
pre_cycle_grafts="$(git -C "$pre_cycle_lane" rev-parse --path-format=absolute --git-path info/grafts)"
mkdir -p "$(dirname "$pre_cycle_grafts")"
printf '%s %s\n' "$pre_cycle_fixed" "$pre_cycle_source" >"$pre_cycle_grafts"
if (cd "$pre_cycle_lane" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$pre_cycle_fixed" CAPTURE_BASE="$integration_base" \
    CAPTURE_PRE_CYCLE=1 CAPTURE_PRE_CYCLE_SOURCE="$pre_cycle_source" CAPTURE_PRE_CYCLE_REPLY="$pre_cycle_reply" \
    PRE_SOURCE="$pre_cycle_source" PRE_FIXED="$pre_cycle_fixed" PRE_REPLY="$pre_cycle_reply" node --input-type=module -e '
      import { createHash } from "node:crypto";
      import { pathToFileURL } from "node:url";
      const { authenticatePreCycleRemediation } = await import(pathToFileURL(process.argv[1]).href);
      const digest = (body) => `sha256:${createHash("sha256").update(body, "utf8").digest("hex")}`;
      const source = process.env.PRE_SOURCE;
      const fixed = process.env.PRE_FIXED;
      const errors = authenticatePreCycleRemediation({
        finding_id: "pre-cycle-coderabbit-4483086823", original_priority: "P1", adjudicated_priority: "P1",
        source: { comment_id: 4483086823, author_actor_id: 136622811, created_at: "2026-10-01T00:01:00Z", updated_at: "2026-10-01T00:01:00Z", head: source, body_digest: digest("<!-- CodeRabbit -->\\n\\n**Minor** registry-path defect") },
        verification: { head: fixed, reply_id: 4483740368, author_actor_id: 37220977, created_at: "2026-10-01T00:02:00Z", updated_at: "2026-10-01T00:02:00Z", body_digest: digest(process.env.PRE_REPLY) },
      }, { record: { pr_bindings: [{ number: 493, url: "https://github.com/example/repo/pull/493" }] }, repoDir: process.cwd() });
      process.exit(errors.some((error) => error.includes("is not a descendant")) ? 0 : 1);
    ' "$asset_dir/lib/integrator-receipt-auth.mjs"); then
    :
else
    rm -f "$pre_cycle_grafts"
    fail "grafted ancestry was accepted for pre-cycle remediation"
fi
rm -f "$pre_cycle_grafts"
pass "pre-cycle ancestry ignores replace refs and refuses grafted history"
# The first attempted admission is a direct integration → integration
# transition. It reaches the new deferred-publication path, then fails complete
# candidate validation. Neither its run projection nor a ruling may survive.
cp "$pre_cycle_run" "$tmp/pre-cycle-before-invalid-reentry.json"
if [ -d "$state/runs/run-pre-cycle/rulings" ]; then
    find "$state/runs/run-pre-cycle/rulings" -type f -print -exec sha256sum {} \; | sort >"$tmp/pre-cycle-rulings-before-invalid-reentry.txt"
else
    : >"$tmp/pre-cycle-rulings-before-invalid-reentry.txt"
fi
expect_refused "invalid direct pre-cycle integration re-entry leaves no admission" \
    "not a valid transition from integration" \
    pre_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z "${pre_cycle_args[@]}"
cmp -s "$pre_cycle_run" "$tmp/pre-cycle-before-invalid-reentry.json" || fail "an invalid pre-cycle re-entry changed run.json"
if [ -d "$state/runs/run-pre-cycle/rulings" ]; then
    find "$state/runs/run-pre-cycle/rulings" -type f -print -exec sha256sum {} \; | sort >"$tmp/pre-cycle-rulings-after-invalid-reentry.txt"
else
    : >"$tmp/pre-cycle-rulings-after-invalid-reentry.txt"
fi
cmp -s "$tmp/pre-cycle-rulings-before-invalid-reentry.txt" "$tmp/pre-cycle-rulings-after-invalid-reentry.txt" || fail "an invalid pre-cycle re-entry published an orphan admission"
# The ordinary remediation path remains able to make its first admission.
pre_write transition --stage implement --exit remediating --at 2026-10-01T00:00:40Z >/dev/null
pre_write transition --stage verify --exit fixed --at 2026-10-01T00:00:45Z >/dev/null
pre_write transition --stage security --exit clean --at 2026-10-01T00:00:50Z >/dev/null
cp "$pre_cycle_run" "$tmp/pre-cycle-before.json"
expect_usage "pre-cycle evidence cannot omit a required receipt field" "pre-cycle remediation evidence requires every" \
    pre_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z \
    --remediation-head "$pre_cycle_fixed" --remediation-findings '' \
    --pre-cycle-finding-id pre-cycle-coderabbit-4483086823
cmp -s "$pre_cycle_run" "$tmp/pre-cycle-before.json" || fail "a missing pre-cycle evidence field changed run.json"
pre_cycle_untrusted_args=("${pre_cycle_args[@]}")
for index in "${!pre_cycle_untrusted_args[@]}"; do
    if [ "${pre_cycle_untrusted_args[$index]}" = --pre-cycle-verification-actor-id ]; then
        pre_cycle_untrusted_args[$((index + 1))]=1
        break
    fi
done
expect_refused "pre-cycle verification actor must be trusted" "must be by a trusted orchestrator" \
    pre_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z "${pre_cycle_untrusted_args[@]}"
cmp -s "$pre_cycle_run" "$tmp/pre-cycle-before.json" || fail "an unauthenticated pre-cycle reply changed run.json"
pre_cycle_not_fixed="not fixed at $pre_cycle_fixed"
pre_cycle_not_fixed_args=("${pre_cycle_args[@]}")
for index in "${!pre_cycle_not_fixed_args[@]}"; do
    if [ "${pre_cycle_not_fixed_args[$index]}" = --pre-cycle-verification-digest ]; then
        pre_cycle_not_fixed_args[$((index + 1))]="sha256:$(printf '%s' "$pre_cycle_not_fixed" | sha256sum | awk '{print $1}')"
        break
    fi
done
CAPTURE_PRE_CYCLE_REPLY="$pre_cycle_not_fixed" expect_refused "pre-cycle reply must explicitly attest a fix" "canonical fix attestation" \
    pre_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z "${pre_cycle_not_fixed_args[@]}"
cmp -s "$pre_cycle_run" "$tmp/pre-cycle-before.json" || fail "a non-fix pre-cycle reply changed run.json"
pre_cycle_misprioritized_attestation="{\"disposition\":\"fix\",\"finding_id\":\"pre-cycle-coderabbit-4483086823\",\"source_comment_id\":4483086823,\"fixed_head\":\"$pre_cycle_fixed\",\"original_priority\":\"P2\",\"adjudicated_priority\":\"P2\"}"
pre_cycle_misprioritized_reply="<!-- dev-flow-pre-cycle-remediation: $pre_cycle_misprioritized_attestation -->"
pre_cycle_misprioritized_args=("${pre_cycle_args[@]}")
for index in "${!pre_cycle_misprioritized_args[@]}"; do
    if [ "${pre_cycle_misprioritized_args[$index]}" = --pre-cycle-verification-digest ]; then
        pre_cycle_misprioritized_args[$((index + 1))]="sha256:$(printf '%s' "$pre_cycle_misprioritized_reply" | sha256sum | awk '{print $1}')"
        break
    fi
done
CAPTURE_PRE_CYCLE_REPLY="$pre_cycle_misprioritized_reply" expect_refused "pre-cycle attestation cannot rescore the original priority" "canonical fix attestation" \
    pre_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z "${pre_cycle_misprioritized_args[@]}"
cmp -s "$pre_cycle_run" "$tmp/pre-cycle-before.json" || fail "a misprioritized pre-cycle reply changed run.json"
# GitHub keeps an edited reply's original created_at. The body is valid only
# at its authenticated updated_at, so current text cannot be backdated.
CAPTURE_PRE_CYCLE_REPLY_UPDATED_AT=2026-10-01T00:10:00Z expect_refused \
    "an edited pre-cycle reply cannot be backdated with its original created_at" \
    "paginated source-thread reply" \
    pre_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z "${pre_cycle_args[@]}"
cmp -s "$pre_cycle_run" "$tmp/pre-cycle-before.json" || fail "a backdated edited reply changed run.json"
# An edited source revision before the trusted reply is valid. The real
# admission below uses this exact evidence and its retry repeats it unchanged.
pre_cycle_edited_source_args=("${pre_cycle_args[@]}")
for index in "${!pre_cycle_edited_source_args[@]}"; do
    if [ "${pre_cycle_edited_source_args[$index]}" = --pre-cycle-source-updated-at ]; then
        pre_cycle_edited_source_args[$((index + 1))]=2026-10-01T00:01:30Z
        break
    fi
done
# But a current source revision after the trusted reply is not covered by it,
# even when the live object and CLI evidence agree on that edited timestamp.
pre_cycle_stale_source_args=("${pre_cycle_args[@]}")
for index in "${!pre_cycle_stale_source_args[@]}"; do
    if [ "${pre_cycle_stale_source_args[$index]}" = --pre-cycle-source-updated-at ]; then
        pre_cycle_stale_source_args[$((index + 1))]=2026-10-01T00:02:30Z
        break
    fi
done
CAPTURE_PRE_CYCLE_SOURCE_UPDATED_AT=2026-10-01T00:02:30Z expect_refused \
    "an edited pre-cycle source cannot rely on an earlier trusted reply" \
    "chronologically ordered" \
    pre_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z "${pre_cycle_stale_source_args[@]}"
cmp -s "$pre_cycle_run" "$tmp/pre-cycle-before.json" || fail "an edited source changed run.json"
# Simulate interruption after the deterministic ruling published but before
# run.json did: restore the exact pre-call record and retry the same command.
cp "$pre_cycle_run" "$tmp/pre-cycle-before-admission.json"
CAPTURE_PRE_CYCLE_SOURCE_UPDATED_AT=2026-10-01T00:01:30Z \
    pre_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z "${pre_cycle_edited_source_args[@]}" >/dev/null
find "$state/runs/run-pre-cycle/rulings" -type f -print | sort >"$tmp/pre-cycle-rulings-after-admission.txt"
cp "$tmp/pre-cycle-before-admission.json" "$pre_cycle_run"
CAPTURE_PRE_CYCLE_SOURCE_UPDATED_AT=2026-10-01T00:01:30Z \
    pre_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z "${pre_cycle_edited_source_args[@]}" >/dev/null
find "$state/runs/run-pre-cycle/rulings" -type f -print | sort >"$tmp/pre-cycle-rulings-after-retry.txt"
cmp -s "$tmp/pre-cycle-rulings-after-admission.txt" "$tmp/pre-cycle-rulings-after-retry.txt" || fail "an exact pre-cycle retry changed the deterministic admission set"
node "$asset_dir/validate-result-schemas.mjs" run "$pre_cycle_run" --no-adjudications >/dev/null ||
    fail "authenticated pre-cycle remediation record failed strict validation"
jq -e --arg source "$pre_cycle_source" --arg fixed "$pre_cycle_fixed" '
  [.stage_transitions[] | select(any(.remediation?.pre_cycle?.findings[]?; .finding_id == "pre-cycle-coderabbit-4483086823"))] | .[0].remediation as $r |
  $r.head == $fixed and $r.findings == [] and
  ($r.pre_cycle.admission_digest | test("^[0-9a-f]{64}$")) and
  ($r.pre_cycle.findings | length) == 1 and
  $r.pre_cycle.findings[0].finding_id == "pre-cycle-coderabbit-4483086823" and
  $r.pre_cycle.findings[0].original_priority == "P1" and $r.pre_cycle.findings[0].adjudicated_priority == "P1" and
  $r.pre_cycle.findings[0].source.head == $source and $r.pre_cycle.findings[0].verification.head == $fixed and
  $r.pre_cycle.findings[0].seq == 0 and $r.pre_cycle.findings[0].prev_digest == "genesis" and
  ($r.pre_cycle.findings[0].digest | test("^[0-9a-f]{64}$"))' "$pre_cycle_run" >/dev/null ||
    fail "writer did not retain authenticated pre-cycle evidence with original P1 and exact fix head"
pass "public writer authenticates and chains a pre-cycle P1 remediation without inventing a cycle"

# Multiple independently authenticated findings fixed by the same commit stay
# in one remediation transition. The batch is evidence, not a synthetic cycle.
pre_cycle_batch_attestation="{\"disposition\":\"fix\",\"finding_id\":\"pre-cycle-coderabbit-4483086824\",\"source_comment_id\":4483086824,\"fixed_head\":\"$pre_cycle_fixed\",\"original_priority\":\"P1\",\"adjudicated_priority\":\"P1\"}"
pre_cycle_batch_reply="<!-- dev-flow-pre-cycle-remediation: $pre_cycle_batch_attestation -->"
pre_cycle_batch_source_digest="sha256:$(printf '%s' $'<!-- CodeRabbit -->\n\n**Minor** second registry-path defect' | sha256sum | awk '{print $1}')"
pre_cycle_batch_reply_digest="sha256:$(printf '%s' "$pre_cycle_batch_reply" | sha256sum | awk '{print $1}')"
new_run run-pre-cycle-batch
write_plan s-pre-cycle-batch 1862:run-pre-cycle-batch
acquire s-pre-cycle-batch alice --issues 1862
printf '{"branch":"%s"}\n' "$pre_cycle_branch" >"$state/runs/run-pre-cycle-batch/branch.json"
pre_batch_write() {
    (cd "$pre_cycle_lane" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$pre_cycle_fixed" CAPTURE_BASE="$integration_base" \
        CAPTURE_PRE_CYCLE=1 CAPTURE_PRE_CYCLE_SOURCE="$pre_cycle_source" CAPTURE_PRE_CYCLE_REPLY="$pre_cycle_reply" \
        CAPTURE_PRE_CYCLE_BATCH_REPLY="$pre_cycle_batch_reply" RUN_RECORD_OWNER_TOKEN="$(token_for s-pre-cycle-batch)" \
        node "$writer" "$@" --slate s-pre-cycle-batch --session alice --run-id run-pre-cycle-batch)
}
for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
    bound=()
    [ "${step%%:*}" != security ] || bound=(advance_bound run-pre-cycle-batch challenge)
    ${bound[@]+"${bound[@]}"} pre_batch_write transition --stage "${step%%:*}" --exit "${step#*:}" --at 2026-10-01T00:00:00Z >/dev/null
done
pre_batch_write bind-pr --number 493 --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:00:30Z >/dev/null
pre_batch_write transition --stage implement --exit remediating --at 2026-10-01T00:00:40Z >/dev/null
pre_batch_write transition --stage verify --exit fixed --at 2026-10-01T00:00:45Z >/dev/null
pre_batch_write transition --stage security --exit clean --at 2026-10-01T00:00:50Z >/dev/null
pre_cycle_batch_file="$tmp/pre-cycle-batch.json"
jq -n --arg source "$pre_cycle_source" --arg fixed "$pre_cycle_fixed" --arg source_digest "$pre_cycle_batch_source_digest" --arg reply_digest "$pre_cycle_batch_reply_digest" '[{
  finding_id:"pre-cycle-coderabbit-4483086824", original_priority:"P1", adjudicated_priority:"P1",
  source:{comment_id:4483086824,author_actor_id:136622811,created_at:"2026-10-01T00:01:30Z",updated_at:"2026-10-01T00:01:30Z",head:$source,body_digest:$source_digest},
  verification:{head:$fixed,reply_id:4483740369,author_actor_id:37220977,created_at:"2026-10-01T00:02:30Z",updated_at:"2026-10-01T00:02:30Z",body_digest:$reply_digest}
}]' >"$pre_cycle_batch_file"
pre_cycle_batch_run="$state/runs/run-pre-cycle-batch/run.json"
# A batch supplements the primary evidence; by itself it must be refused
# before candidate validation or retained-admission publication.
cp "$pre_cycle_batch_run" "$tmp/pre-cycle-batch-only-before.json"
if [ -d "$state/runs/run-pre-cycle-batch/rulings" ]; then
    find "$state/runs/run-pre-cycle-batch/rulings" -type f -print | sort >"$tmp/pre-cycle-batch-only-rulings-before.txt"
else
    : >"$tmp/pre-cycle-batch-only-rulings-before.txt"
fi
expect_usage "pre-cycle batch cannot be supplied without its primary evidence" "pre-cycle-batch requires the complete primary" \
    pre_batch_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z \
    --remediation-head "$pre_cycle_fixed" --remediation-findings '' --pre-cycle-batch "$pre_cycle_batch_file"
cmp -s "$pre_cycle_batch_run" "$tmp/pre-cycle-batch-only-before.json" || fail "a batch-only pre-cycle request changed run.json"
if [ -d "$state/runs/run-pre-cycle-batch/rulings" ]; then
    find "$state/runs/run-pre-cycle-batch/rulings" -type f -print | sort >"$tmp/pre-cycle-batch-only-rulings-after.txt"
else
    : >"$tmp/pre-cycle-batch-only-rulings-after.txt"
fi
cmp -s "$tmp/pre-cycle-batch-only-rulings-before.txt" "$tmp/pre-cycle-batch-only-rulings-after.txt" || fail "a batch-only pre-cycle request published a retained admission"
pass "batch-only pre-cycle evidence is refused without changing public run state"
pre_batch_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z "${pre_cycle_args[@]}" --pre-cycle-batch "$pre_cycle_batch_file" >/dev/null
node "$asset_dir/validate-result-schemas.mjs" run "$pre_cycle_batch_run" --no-adjudications >/dev/null ||
    fail "two-finding pre-cycle remediation record failed strict validation"
jq -e '[.stage_transitions[] | select(.remediation? != null)] as $pushes |
  ($pushes | length) == 1 and ($pushes[0].remediation.pre_cycle.findings | length) == 2 and
  ([.receipts[] | select(.kind == "pass")] | length) == 0' "$pre_cycle_batch_run" >/dev/null ||
    fail "batch evidence did not retain two findings in one remediation entry without a fake review"
pass "public writer authenticates two distinct source/reply pairs in one pre-cycle remediation push"

capture_state="$tmp/capture-state.json"
capture_base="$integration_base"
capture_finder="$(jq -c '
  .finders[] | select(.slug == "codex-cloud") | {
    slug, actor_id:(.trusted_actor_id|tostring), actor_login:.trusted_actor_login,
    trigger_mechanism:.collection.trigger.mechanism, trigger_body:.collection.trigger.body,
    reviewer_login:.collection.trigger.reviewer_login, surfaces:.collection.terminal_signals.surfaces,
    head_binding:.collection.terminal_signals.head_binding, verdict_mode:.collection.terminal_signals.verdict_mode,
    clean_verdict:.collection.terminal_signals.clean_verdict, actionable_pattern:.collection.terminal_signals.actionable_pattern,
    severity_marker:.collection.terminal_signals.severity_marker, metadata_line:.collection.terminal_signals.metadata_line,
    about_summary:.collection.terminal_signals.about_summary, heading:.collection.terminal_signals.heading,
    carrier_sentence:.collection.terminal_signals.carrier_sentence, success_reaction:.collection.terminal_signals.success_reaction,
    pending_reaction:.collection.terminal_signals.pending_reaction
  }' "$asset_dir/../../../../../agent-registry.json")"
# A retained reservation is the first real review-request authority, not a
# later receipt or settlement.  The public writer must refuse an attempt to
# record a new pre-cycle attestation after that immutable boundary.
pre_cycle_reserve_state="$tmp/pre-cycle-reserve-state.json"
jq -n --arg head "$pre_cycle_fixed" --argjson finder "$capture_finder" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",trigger_comment_id:null,
  charged_cycles:1,exempt_cycles:0,attempt:1,run_id:"run-pre-cycle",timeout_min:10,reserved_at:"2026-10-01T00:03:15Z",finder:$finder}' >"$pre_cycle_reserve_state"
pre_write integration-review-capture --state "$pre_cycle_reserve_state" --authority-kind reserve --at 2026-10-01T00:03:30Z >/dev/null
pre_cycle_late_args=("${pre_cycle_args[@]}")
for index in "${!pre_cycle_late_args[@]}"; do
    if [ "${pre_cycle_late_args[$index]}" = --pre-cycle-finding-id ]; then
        pre_cycle_late_args[$((index + 1))]=pre-cycle-coderabbit-4483086824
        break
    fi
done
expect_refused "pre-cycle writer refuses a retained reservation before verification admission" \
    "before the first retained review reservation" \
    pre_write transition --stage integration --exit fixed --at 2026-10-01T00:04:00Z "${pre_cycle_late_args[@]}"
pass "a real retained reserve authority blocks late pre-cycle recovery before any settlement"

git -C "$repo" branch -f fixture-run-pre-cycle-bound "$pre_cycle_fixed"
git -C "$pre_cycle_lane" checkout -q fixture-run-pre-cycle-bound
new_run run-pre-cycle-bound
write_plan s-pre-cycle-bound 1881:run-pre-cycle-bound
acquire s-pre-cycle-bound alice
pre_bound_write() {
    (cd "$pre_cycle_lane" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$pre_cycle_fixed" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-pre-cycle-bound)" node "$asset_dir/run-record.mjs" "$@" --slate s-pre-cycle-bound --session alice --run-id run-pre-cycle-bound)
}
pre_bound_write transition --stage claim --exit clean --at 2026-10-01T00:00:10Z >/dev/null
pre_bound_write transition --stage implement --exit clean --at 2026-10-01T00:00:20Z >/dev/null
pre_bound_write transition --stage verify --exit clean --at 2026-10-01T00:00:30Z >/dev/null
pre_bound_write transition --stage security --exit clean --at 2026-10-01T00:00:40Z >/dev/null
pre_bound_write transition --stage integration --exit clean --at 2026-10-01T00:01:00Z >/dev/null
pre_bound_write bind-pr --number 493 --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:01:05Z >/dev/null
pre_bound_write transition --stage implement --exit clean --at 2026-10-01T00:02:40Z >/dev/null
pre_bound_write transition --stage integration --exit clean --at 2026-10-01T00:03:00Z >/dev/null
for case_spec in \
    "source 1s before latest integration entry|2026-10-01T00:02:59Z|2026-10-01T00:03:10Z" \
    "verification 1s before latest integration entry|2026-10-01T00:03:00Z|2026-10-01T00:02:59Z"; do
    IFS='|' read -r case_label src_ts ver_ts <<<"$case_spec"
    expect_refused "pre-cycle writer rejects $case_label" \
        "applicable integration entry" \
        pre_bound_write transition --stage integration --exit fixed --at 2026-10-01T00:03:30Z \
        --remediation-head "$pre_cycle_fixed" --remediation-findings "" \
        --pre-cycle-finding-id pre-cycle-coderabbit-4483086831 \
        --pre-cycle-original-priority P1 \
        --pre-cycle-adjudicated-priority P1 \
        --pre-cycle-source-head "$pre_cycle_source" \
        --pre-cycle-source-comment-id 4483086831 \
        --pre-cycle-source-actor-id 136622811 \
        --pre-cycle-source-created-at "$src_ts" \
        --pre-cycle-source-updated-at "$src_ts" \
        --pre-cycle-source-digest "$pre_cycle_source_digest" \
        --pre-cycle-verification-head "$pre_cycle_fixed" \
        --pre-cycle-verification-reply-id 4483086901 \
        --pre-cycle-verification-actor-id 136622811 \
        --pre-cycle-verification-created-at "$ver_ts" \
        --pre-cycle-verification-updated-at 2026-10-01T00:03:15Z \
        --pre-cycle-verification-digest "$pre_cycle_reply_digest"
done
pass "pre-cycle writer rejects prior-entry source or verification timestamps on a later integration entry"

node --input-type=module - "$state/runs/run-pre-cycle" "$asset_dir/dev-flow-exit.mjs" "$tmp" <<'JS'
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const [preCycleDir, exitPath, tmpDir] = process.argv.slice(2);
const { integrationExitForRunDir, ExitIndeterminate } = await import(exitPath);

// (a) Unmodified run-pre-cycle
const copy = path.join(tmpDir, "pre-cycle-copy-a");
fs.cpSync(preCycleDir, copy, { recursive: true });
fs.writeFileSync(path.join(copy, "policy.json"), JSON.stringify({ rounds: { integration: 5, remediation: 5 } }));
const res = await integrationExitForRunDir(copy, { integrationCap: 5 });
assert.equal(res.outcome, "continue", "pre-cycle-copy-a resolves");

// Helper to load, mutate run.json on a copy of run-pre-cycle, and run integrationExitForRunDir
const runMutated = async (name, mutate) => {
  const dir = path.join(tmpDir, name);
  fs.cpSync(preCycleDir, dir, { recursive: true });
  fs.writeFileSync(path.join(dir, "policy.json"), JSON.stringify({ rounds: { integration: 5, remediation: 5 } }));
  const runPath = path.join(dir, "run.json");
  const run = JSON.parse(fs.readFileSync(runPath, "utf8"));
  mutate(run);
  fs.writeFileSync(runPath, JSON.stringify(run, null, 2));
  return integrationExitForRunDir(dir, { integrationCap: 5 });
};

// (c) Moving the applicable integration entry's entered_at later than the retained evidence is rejected with pre-cycle-chronology
await assert.rejects(
  () => runMutated("pre-cycle-copy-c", (run) => {
    const idx = run.stage_transitions.findIndex((t) => t.stage === "integration");
    run.stage_transitions[idx].entered_at = "2026-10-01T00:02:30Z";
  }),
  (err) => err instanceof ExitIndeterminate && err.code === "pre-cycle-chronology",
  "applicable integration entry later than retained evidence is rejected with pre-cycle-chronology",
);

// (d) Unreadable applicable entered_at (2026-02-30T00:00:00Z) fails closed with remediation-malformed
await assert.rejects(
  () => runMutated("pre-cycle-copy-d", (run) => {
    const idx = run.stage_transitions.findIndex((t) => t.stage === "integration");
    run.stage_transitions[idx].entered_at = "2026-02-30T00:00:00Z";
  }),
  (err) => err instanceof ExitIndeterminate && err.code === "remediation-malformed",
  "unreadable applicable entered_at fails closed with remediation-malformed",
);
JS
pass "exit reader validates retained run-pre-cycle and fails closed on invalid entered_at"

git -C "$repo" branch -f fixture-run-pre-cycle-entry "$pre_cycle_fixed"
git -C "$pre_cycle_lane" checkout -q fixture-run-pre-cycle-entry
new_run run-pre-cycle-entry
write_plan s-pre-cycle-entry 1882:run-pre-cycle-entry
acquire s-pre-cycle-entry alice
pre_entry_write() {
    (cd "$pre_cycle_lane" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$pre_cycle_fixed" CAPTURE_BASE="$integration_base" \
        CAPTURE_PRE_CYCLE=1 CAPTURE_PRE_CYCLE_SOURCE="$pre_cycle_source" CAPTURE_PRE_CYCLE_REPLY="${CAPTURE_PRE_CYCLE_REPLY:-$pre_cycle_reply}" \
        RUN_RECORD_OWNER_TOKEN="$(token_for s-pre-cycle-entry)" node "$asset_dir/run-record.mjs" "$@" --slate s-pre-cycle-entry --session alice --run-id run-pre-cycle-entry)
}
pre_entry_write transition --stage claim --exit clean --at 2026-10-01T00:00:00Z >/dev/null
pre_entry_write transition --stage implement --exit clean --at 2026-10-01T00:00:00Z >/dev/null
pre_entry_write transition --stage verify --exit clean --at 2026-10-01T00:00:00Z >/dev/null
pre_entry_write transition --stage challenge --exit clean --at 2026-10-01T00:00:00Z >/dev/null
advance_bound run-pre-cycle-entry challenge pre_entry_write transition --stage security --exit clean --at 2026-10-01T00:00:00Z >/dev/null
pre_entry_write transition --stage integration --exit clean --at 2026-10-01T00:00:30Z >/dev/null
pre_entry_write bind-pr --number 493 --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:00:35Z >/dev/null
pre_entry_write transition --stage implement --exit clean --at 2026-10-01T00:00:40Z >/dev/null
pre_entry_write transition --stage integration --exit clean --at 2026-10-01T00:01:00Z >/dev/null
pre_entry_write transition --stage implement --exit clean --at 2026-10-01T00:02:30Z >/dev/null
pre_entry_write transition --stage integration --exit fixed --at 2026-10-01T00:03:00Z "${pre_cycle_args[@]}" >/dev/null

node --input-type=module - "$state/runs/run-pre-cycle-entry" "$asset_dir/dev-flow-exit.mjs" "$tmp" <<'JS'
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const [entryDir, exitPath, tmpDir] = process.argv.slice(2);
const { integrationExitForRunDir, ExitIndeterminate } = await import(exitPath);

// Case A: unmodified run-pre-cycle-entry resolves
const copyA = path.join(tmpDir, "pre-cycle-entry-copy-a");
fs.cpSync(entryDir, copyA, { recursive: true });
fs.writeFileSync(path.join(copyA, "policy.json"), JSON.stringify({ rounds: { integration: 5, remediation: 5 } }));
const resA = await integrationExitForRunDir(copyA, { integrationCap: 5 });
assert.equal(resA.outcome, "continue", "case A: unmodified run-pre-cycle-entry resolves");

// Case B: set second integration entry's entered_at to 2026-10-01T00:01:01Z -> pre-cycle-chronology
const copyB = path.join(tmpDir, "pre-cycle-entry-copy-b");
fs.cpSync(entryDir, copyB, { recursive: true });
fs.writeFileSync(path.join(copyB, "policy.json"), JSON.stringify({ rounds: { integration: 5, remediation: 5 } }));
const runBPath = path.join(copyB, "run.json");
const runB = JSON.parse(fs.readFileSync(runBPath, "utf8"));
const integrationIndices = runB.stage_transitions.map((t, i) => (t.stage === "integration" ? i : -1)).filter((i) => i !== -1);
assert.equal(integrationIndices.length, 3, "expected 3 integration transitions before continuing");
runB.stage_transitions[integrationIndices[1]].entered_at = "2026-10-01T00:01:01Z";
fs.writeFileSync(runBPath, JSON.stringify(runB, null, 2));
await assert.rejects(
  () => integrationExitForRunDir(copyB, { integrationCap: 5 }),
  (err) => err instanceof ExitIndeterminate && err.code === "pre-cycle-chronology",
  "case B: second integration entry at 00:01:01Z rejects with pre-cycle-chronology",
);
JS

pre_entry_write transition --stage implement --exit clean --at 2026-10-01T00:04:00Z >/dev/null
pre_entry_write transition --stage integration --exit clean --at 2026-10-01T00:05:00Z >/dev/null

node --input-type=module - "$state/runs/run-pre-cycle-entry" "$asset_dir/dev-flow-exit.mjs" "$tmp" <<'JS'
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const [entryDir, exitPath, tmpDir] = process.argv.slice(2);
const { integrationExitForRunDir } = await import(exitPath);

// Case C: after later implement + integration at 00:05:00Z, copy still resolves
const copyC = path.join(tmpDir, "pre-cycle-entry-copy-c");
fs.cpSync(entryDir, copyC, { recursive: true });
fs.writeFileSync(path.join(copyC, "policy.json"), JSON.stringify({ rounds: { integration: 5, remediation: 5 } }));
const resC = await integrationExitForRunDir(copyC, { integrationCap: 5 });
assert.equal(resC.outcome, "continue", "case C: later integration entry does not invalidate earlier admission");
JS
pass "run-pre-cycle-entry proves writer boundary acceptance and reader selection between integration entries"

for batch_case in \
    "batch member source 1s before entry|2026-10-01T00:04:59Z|2026-10-01T00:05:10Z" \
    "batch member verification 1s before entry|2026-10-01T00:05:00Z|2026-10-01T00:04:59Z"; do
    IFS='|' read -r batch_label b_src b_ver <<<"$batch_case"
    batch_file="$tmp/pre-cycle-batch-bound.json"
    jq -n --arg src_head "$pre_cycle_source" --arg ver_head "$pre_cycle_fixed" \
        --arg src_digest "$pre_cycle_source_digest" --arg ver_digest "$pre_cycle_reply_digest" \
        --arg src_ts "$b_src" --arg ver_ts "$b_ver" \
        '[{finding_id:"pre-cycle-coderabbit-4483086824",original_priority:"P1",adjudicated_priority:"P1",
           source:{head:$src_head,comment_id:4483086824,author_actor_id:136622811,created_at:$src_ts,updated_at:$src_ts,body_digest:$src_digest},
           verification:{head:$ver_head,reply_id:4483086901,author_actor_id:136622811,created_at:$ver_ts,updated_at:"2026-10-01T00:05:15Z",body_digest:$ver_digest}}]' >"$batch_file"
    expect_refused "pre-cycle writer rejects $batch_label" \
        "applicable integration entry" \
        pre_entry_write transition --stage integration --exit fixed --at 2026-10-01T00:05:30Z \
        --remediation-head "$pre_cycle_fixed" --remediation-findings "" \
        --pre-cycle-finding-id pre-cycle-coderabbit-4483086825 \
        --pre-cycle-original-priority P1 \
        --pre-cycle-adjudicated-priority P1 \
        --pre-cycle-source-head "$pre_cycle_source" \
        --pre-cycle-source-comment-id 4483086825 \
        --pre-cycle-source-actor-id 136622811 \
        --pre-cycle-source-created-at 2026-10-01T00:05:00Z \
        --pre-cycle-source-updated-at 2026-10-01T00:05:00Z \
        --pre-cycle-source-digest "$pre_cycle_source_digest" \
        --pre-cycle-verification-head "$pre_cycle_fixed" \
        --pre-cycle-verification-reply-id 4483086902 \
        --pre-cycle-verification-actor-id 136622811 \
        --pre-cycle-verification-created-at 2026-10-01T00:05:10Z \
        --pre-cycle-verification-updated-at 2026-10-01T00:05:10Z \
        --pre-cycle-verification-digest "$pre_cycle_reply_digest" \
        --pre-cycle-batch "$batch_file"
done
pass "pre-cycle writer rejects batch members predating the applicable integration entry"
# The fixture GH endpoint supplies the trusted registry at the retained base;
# that base itself must be on the reviewed branch so the real carry proof can
# derive both canonical three-dot identities from one local graph.
jq -n --arg head "$integration_head" --argjson finder "$capture_finder" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",trigger_comment_id:null,
  charged_cycles:1,exempt_cycles:0,attempt:1,run_id:"run-integrator",timeout_min:10,post_intent:false,reserved_at:"2026-09-30T23:55:00Z",finder:$finder}' >"$capture_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$capture_state" --authority-kind reserve --at 2026-09-30T23:55:30Z) >/dev/null
# A broker POST intent is a later fact and must not invalidate reserve replay.
jq '.post_intent=true' "$capture_state" >"$capture_state.next"
mv "$capture_state.next" "$capture_state"
resume_out="$(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$capture_state" --authority-kind reserve --at 2026-09-30T23:55:30Z)" || fail "reserve replay after POST intent refused: $resume_out"
[[ "$resume_out" == *"no change"* ]] || fail "reserve replay did not adopt the existing capture: $resume_out"
if (cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:05:00Z CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    bash "$fixture_integrate/assets/check-codex-cloud-review.sh" release --state "$capture_state" --note 'uncertain POST' --now 2026-10-01T00:05:00Z) >"$tmp/intent-release.out" 2>&1; then
    fail "release accepted a reservation with POST intent"
fi
grep -qF 'POST intent' "$tmp/intent-release.out" || fail "release refusal did not name POST intent"
jq '.post_intent=false' "$capture_state" >"$capture_state.next"
mv "$capture_state.next" "$capture_state"
# A changed reserve at the same coordinates must prove the predecessor was released.
cp "$capture_state" "$tmp/forged-replacement.json"
jq '.reserved_at="2026-10-01T00:00:00Z" | .timeout_min=11 | .superseded_reservations=[]' \
    "$tmp/forged-replacement.json" >"$capture_state"
expect_refused "same-coordinate replacement without release" "predecessor" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-integrator --session alice --run-id run-integrator --state "$7" --authority-kind reserve --at 2026-10-01T00:01:00Z' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-integrator)" "$capture_writer" "$capture_state"
cp "$tmp/forged-replacement.json" "$capture_state"
# Release a never-triggered capture, then reserve the refunded same cycle.
# Keep the old ruling: downstream attachment replay and receipt must select
# the replacement by its reservation time, not become ambiguous.
recovery_checker="$fixture_integrate/assets/check-codex-cloud-review.sh"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:05:00Z CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    bash "$recovery_checker" release --state "$capture_state" --note 'trigger POST failed' \
    --now 2026-10-01T00:05:00Z) >/dev/null
jq -e '.phase == "released" and .charged_cycles == 0 and .exempt_cycles == 0' "$capture_state" >/dev/null ||
    fail "release did not refund the untriggered reservation"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:06:00Z CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    bash "$recovery_checker" reserve --state "$capture_state" --repo example/repo --pr 493 \
    --head "$integration_head" --attempt 1 --run-id run-integrator --timeout-min 10 --finder codex-cloud) >/dev/null
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$capture_state" --authority-kind reserve --at 2026-10-01T00:06:30Z) >/dev/null
jq -e '.phase == "reserved" and .charged_cycles == 1 and .exempt_cycles == 0 and .attempt == 1 and
    (.superseded_reservations | length) == 1' "$capture_state" >/dev/null ||
    fail "re-reservation lost the refunded cycle or release history"
cp "$capture_state" "$tmp/recovery-reserve.json"
jq '.timeout_min = 15' "$capture_state" >"$capture_state.next"
mv "$capture_state.next" "$capture_state"
expect_refused "same reservation identity with changed controls still refuses" "conflicts with a retained transition capture" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-integrator --session alice --run-id run-integrator --state "$7" --authority-kind reserve --at 2026-10-01T00:06:30Z' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-integrator)" "$capture_writer" "$capture_state"
cp "$tmp/recovery-reserve.json" "$capture_state"
rri bind-pr --run-id run-integrator --number 493 --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:06:30Z >/dev/null
# The capture input is still the integrator-owned mutable state file.  Rewrite
# every source-only control we can without changing the coordinate needed to
# locate the retained reservation.  The public writer must rebuild from that
# reservation and retain the checker transition, never merge these keys back.
jq '.phase="attached" | .trigger_comment_id="200" |
    .run_id="foreign-run" | .reserved_at="2026-09-01T00:00:00Z" |
    .timeout_min=1 | .finder={slug:"foreign"} |
    .carry={from_head:("f" * 40),attests_head:("e" * 40)}' "$capture_state" >"$capture_state.next"
mv "$capture_state.next" "$capture_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$capture_state" --authority-kind attach --at 2026-10-01T00:07:30Z) >/dev/null
# A replay after a crash observes the same transition. It adopts the retained
# capture without appending another authority that would make receipt lookup
# ambiguous.
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$capture_state" --authority-kind attach --at 2026-10-01T00:08:00Z) >/dev/null
AUTH_COMMON="$repo/.git" AUTH_RUN=run-integrator AUTH_RECORD="$state/runs/run-integrator/run.json" node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const { retainedAuthorities } = await import(process.argv[1]);
  const record = JSON.parse(readFileSync(process.env.AUTH_RECORD));
  const retained = retainedAuthorities(record, { common: process.env.AUTH_COMMON, runId: process.env.AUTH_RUN });
  if (retained.length !== 3) process.exit(1);
  const attached = retained.find((entry) => entry.kind === "attach")?.authority.snapshot;
  if (!attached || attached.carry !== undefined || attached.run_id !== "run-integrator" ||
      attached.reserved_at !== "2026-10-01T00:06:00Z" || attached.timeout_min === 1 ||
      attached.finder?.slug !== "codex-cloud" || attached.last_reviewed_verdict === "clean") process.exit(1);
' "$asset_dir/lib/integrator-review-authority.mjs" || fail "public capture command did not retain a validated reserve/attach ruling chain"
pass "owner attachment replay rechecks live evidence without enriching the retained immutable capture"

# Remediation must consume the live frontier before any head move. These use
# the public writer and real checker with the authenticated offline GH fixture.
new_run run-remediation
write_plan s-remediation 181043:run-remediation
acquire s-remediation alice --issues 181043
rem_dir="$state/runs/run-remediation"
printf '{"branch":"%s"}\n' "$integration_branch" >"$rem_dir/branch.json"
resolve_fixture_policy "$rem_dir/policy.json" 1
rem_write() {
    (cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
        RUN_RECORD_OWNER_TOKEN="$(token_for s-remediation)" node "$capture_writer" "$@" \
        --slate s-remediation --session alice --run-id run-remediation)
}
for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
    bound=()
    [ "${step%%:*}" != security ] || bound=(advance_bound run-remediation challenge)
    ${bound[@]+"${bound[@]}"} rem_write transition --stage "${step%%:*}" --exit "${step#*:}" --at 2026-10-01T00:05:00Z >/dev/null
done
rem_transition() { rem_write transition --stage implement --exit remediating --at 2026-10-01T00:40:00Z "$@"; }
cp "$rem_dir/run.json" "$tmp/rem-unbound.json"
expect_refused "unbound remediation names bind-pr recovery" "use bind-pr" rem_transition
cmp -s "$rem_dir/run.json" "$tmp/rem-unbound.json" || fail "unbound refusal changed run"
rem_write bind-pr --number 493 --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:05:30Z >/dev/null
cp "$rem_dir/run.json" "$tmp/rem-no-reservation.json"
rem_transition >/dev/null
cp "$tmp/rem-no-reservation.json" "$rem_dir/run.json"
pass "unbound remediation fails closed and bind-pr recovers without inventing a reservation"
# A configured positive-cap finder never reserved is not pending.
rem_transition >/dev/null
cp "$tmp/rem-no-reservation.json" "$rem_dir/run.json"
pass "configured but never-reserved finder permits remediation after first-head CI failure"
cp "$rem_dir/policy.json" "$tmp/rem-policy.json"
resolve_fixture_policy "$rem_dir/policy.json" 0
rem_transition >/dev/null
cp "$tmp/rem-no-reservation.json" "$rem_dir/run.json"
cp "$tmp/rem-policy.json" "$rem_dir/policy.json"
pass "cap-zero never-reserved finder permits remediation"
rem_state="$repo/.git/integrate-codex/example/repo/493.json"
mkdir -p "$(dirname "$rem_state")"
jq --arg run run-remediation '.run_id=$run' "$tmp/recovery-reserve.json" >"$rem_state"
rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:06:30Z >/dev/null
cp "$rem_dir/run.json" "$tmp/rem-reserved.json"
cp "$rem_state" "$tmp/rem-reserve-state.json"
CAPTURE_CLEAN=1 expect_refused "reserve-only frontier blocks even when reviewer has finished" "integration-receipt-required" rem_transition
cmp -s "$rem_dir/run.json" "$tmp/rem-reserved.json" || fail "reserve-only refusal changed run"
pass "reserve-only frontier cannot skip terminal attach capture"
# Settlement is a spent ordinal, not a fabricated historical review. Drive both
# first-attempt and retry recovery through the real checker, writer and gate.
cp "$rem_dir/policy.json" "$tmp/spent-policy-before.json"
resolve_fixture_policy "$rem_dir/policy.json" 5
jq '.rigor.source = (.rigor.chosen_by // "default_rigor")' "$rem_dir/policy.json" >"$rem_dir/policy.json.next"
mv "$rem_dir/policy.json.next" "$rem_dir/policy.json"
spent_old_head="$integration_head"
spent_new_head="$(printf 'settlement replacement\n' | git -C "$repo" commit-tree "$integration_head^{tree}" -p "$integration_head")"
spent_remote="$tmp/spent-origin.git"
git init -q --bare "$spent_remote"
spent_checker() {
    (cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW="${CAPTURE_NOW:-2026-10-01T00:20:00Z}" \
        CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" bash "$recovery_checker" "$@")
}
for spent_case in 1:clean 2:clean 1:findings; do
    spent_attempt="${spent_case%%:*}"
    spent_finding=0
    [ "${spent_case#*:}" != findings ] || spent_finding=1
    cp "$tmp/rem-reserved.json" "$rem_dir/run.json"
    cp "$tmp/rem-reserve-state.json" "$rem_state"
    rm -f "${rem_state%.json}.spend.json"
    if [ "$spent_attempt" -eq 2 ]; then
        jq '.phase="attached" | .trigger_comment_id="200"' "$rem_state" >"$rem_state.next"
        mv "$rem_state.next" "$rem_state"
        rem_write integration-review-capture --state "$rem_state" --authority-kind attach --at 2026-10-01T00:08:00Z >/dev/null
        spent_attach="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
        jq '.snapshot' "$rem_dir/rulings/$spent_attach" >"$rem_state"
        CAPTURE_NOW=2026-10-01T00:19:00Z spent_checker reserve --state "$rem_state" --repo example/repo --pr 493 \
            --head "$integration_head" --attempt 2 --run-id run-remediation --timeout-min 10 --finder codex-cloud --record "$rem_dir" >/dev/null
        cp "$rem_state" "$tmp/spent-retry-live.json"
        for spent_retry_change in '.timeout_min=11' '.reserved_at="2026-10-01T00:06:59Z"' \
            '.phase="attached"' '.reserved_at="2099-01-01T00:00:00Z"' '.reservation_id="invalid"'; do
            jq "$spent_retry_change" "$tmp/spent-retry-live.json" >"$rem_state"
            expect_refused "retry refuses $spent_retry_change" "live identity or controls differ" \
                rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:19:30Z
        done
        cp "$tmp/spent-retry-live.json" "$rem_state"
        rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:19:30Z >/dev/null
        spent_retry="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
        jq -e --slurpfile live "$rem_state" '.snapshot.reservation_id == $live[0].reservation_id and
          .snapshot.reserved_at == $live[0].reserved_at' "$rem_dir/rulings/$spent_retry" >/dev/null ||
            fail 'retry capture replaced the real reservation identity'
    fi
    jq '.post_intent=true' "$rem_state" >"$rem_state.next"
    mv "$rem_state.next" "$rem_state"
    git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_new_head" "$spent_old_head"
    integration_head="$spent_new_head"
    expect_refused "uncertain attempt $spent_attempt without settlement still owes debt" "integration-receipt-required" rem_transition
    spent_checker settle-reservation --state "$rem_state" --note 'uncertain POST after head change' >/dev/null
    expect_refused "mutable spent history alone is not owner evidence" "integration-receipt-required" rem_transition
    cp "$rem_state" "$tmp/spent-live.json"
    for spent_bad in reservation_id run_id; do
        jq --arg field "$spent_bad" '.[$field]="foreign"' "$tmp/spent-live.json" >"$rem_state"
        expect_refused "foreign settlement $spent_bad" "exact retained reservation identity" \
            rem_write integration-review-capture --state "$rem_state" --authority-kind settle --at 2026-10-01T00:20:30Z
        expect_refused "foreign settlement $spent_bad cannot clear debt" "integration-receipt-required" rem_transition
    done
    cp "$tmp/spent-live.json" "$rem_state"
    CAPTURE_DRAFT=false expect_refused 'settlement requires the moved PR to remain draft' 'requires an open draft' \
        rem_write integration-review-capture --state "$rem_state" --authority-kind settle --at 2026-10-01T00:20:30Z
    integration_head="$spent_old_head"
    expect_refused 'settlement refuses a PR still on the reserved head' 'requires an open draft whose head moved' \
        rem_write integration-review-capture --state "$rem_state" --authority-kind settle --at 2026-10-01T00:20:30Z
    integration_head="$spent_new_head"
    for spent_pr_state in CLOSED MERGED; do
        CAPTURE_PR_STATE="$spent_pr_state" expect_refused "settlement refuses a $spent_pr_state PR" 'requires an open draft' \
            rem_write integration-review-capture --state "$rem_state" --authority-kind settle --at 2026-10-01T00:20:30Z
    done
    # Historical entries with the same head but another attempt or clock do
    # not belong to this settlement; owner capture retains only its exact one.
    jq '.spent_reservations += [.spent_reservations[0] | .attempt=(3-.attempt),.reserved_at="2026-10-01T00:00:01Z"]' \
        "$tmp/spent-live.json" >"$rem_state"
    rem_write integration-review-capture --state "$rem_state" --authority-kind settle --at 2026-10-01T00:20:30Z >/dev/null
    spent_captures="$(jq '.interventions|length' "$rem_dir/run.json")"
    rem_write integration-review-capture --state "$rem_state" --authority-kind settle --at 2026-10-01T00:20:31Z >/dev/null
    [ "$(jq '.interventions|length' "$rem_dir/run.json")" -eq "$spent_captures" ] || fail 'settlement replay added evidence twice'
    rem_write transition --stage implement --exit remediating --at 2026-10-01T00:21:00Z >/dev/null
    # Commit and push a distinct remediation head to an offline bare remote,
    # then record that exact push through the production re-entry command.
    printf 'fixed attempt %s\n' "$spent_attempt" >"$repo/settled-remediation.txt"
    git -C "$repo" add settled-remediation.txt
    git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m 'settlement remediation fixture'
    integration_head="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" push -q "$spent_remote" "HEAD:refs/heads/attempt-$spent_attempt-$spent_finding"
    rem_write transition --stage integration --exit recovered --at 2026-10-01T00:22:00Z \
        --remediation-head "$integration_head" --remediation-findings '' >/dev/null
    [ "$(git --git-dir="$spent_remote" rev-parse "refs/heads/attempt-$spent_attempt-$spent_finding")" = "$integration_head" ] || fail 'fixture push head differs'
    jq -e --arg head "$integration_head" '.stage_transitions[-1].remediation.head==$head' "$rem_dir/run.json" >/dev/null ||
        fail 'remediation push was not durably recorded'
    CAPTURE_NOW=2026-10-01T00:23:00Z spent_checker reserve --state "$rem_state" --repo example/repo --pr 493 \
        --head "$integration_head" --attempt 1 --run-id run-remediation --timeout-min 10 --finder codex-cloud \
        --record "$rem_dir" --integration-cap 5 >/dev/null
    expect_refused "spent attempt $spent_attempt cannot hide uncaptured replacement" "uncaptured reservation" rem_transition
    rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:23:30Z >/dev/null
    expect_refused "spent attempt $spent_attempt cannot pay retained replacement" "integration-receipt-required" rem_transition
    jq '.phase="attached" | .trigger_comment_id="202"' "$rem_state" >"$rem_state.next"
    mv "$rem_state.next" "$rem_state"
    CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:25:00Z CAPTURE_CUSTOM="$spent_finding" \
        CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_CUSTOM_ACTOR=199175422 CAPTURE_CUSTOM_AT=2026-10-01T00:25:00Z \
        rem_write integration-review-capture --state "$rem_state" --authority-kind attach --at 2026-10-01T00:25:30Z >/dev/null
    spent_attach="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
    jq '.snapshot' "$rem_dir/rulings/$spent_attach" >"$rem_state"
    jq --arg head "$integration_head" '.run.run_id="run-remediation" | .head=$head | .produced_at="2026-10-01T00:35:00Z" |
      .payload.settled_at=.produced_at | .payload.integration_round=1 |
      .payload.codex_cycle={head:$head,cycle:2,charged:2,exempt:0,attempt:1,trigger_comment_id:"202",exit_code:0,
        accepted:{surface:"reaction",id:"901",reviewed_commit:$head}}' "$integration_pass" >"$tmp/spent-replacement-pass.json"
    if [ "$spent_finding" -eq 1 ]; then
        spent_check_exit=0
        spent_checked="$(CAPTURE_CLEAN=1 CAPTURE_CUSTOM=1 CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_CUSTOM_ACTOR=199175422 \
            CAPTURE_CUSTOM_AT=2026-10-01T00:25:00Z spent_checker check --state "$rem_state" --run-id run-remediation --repo-dir "$repo" --read-only)" || spent_check_exit=$?
        [ "$spent_check_exit" -eq 10 ] || fail "replacement did not carry findings: $spent_checked"
        jq --arg head "$integration_head" --argjson checked "$spent_checked" '.payload.verdict="findings" |
          .payload.codex_cycle.exit_code=10 | .payload.codex_cycle.accepted=$checked.accepted |
          .payload.findings=[{id:"integration-r1-codex-cloud-1",source_id:"902",body:("**P2** custom finding\n\n**Reviewed commit:** `"+$head+"`")}] |
          del(.payload.applied_dispositions)' "$tmp/spent-replacement-pass.json" >"$tmp/spent-findings-pass.json"
        mv "$tmp/spent-findings-pass.json" "$tmp/spent-replacement-pass.json"
    fi
    CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:25:00Z CAPTURE_CUSTOM="$spent_finding" \
        CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_CUSTOM_ACTOR=199175422 CAPTURE_CUSTOM_AT=2026-10-01T00:25:00Z \
        rem_write receipt --pass "$tmp/spent-replacement-pass.json" --codex-state "$rem_state" --codex-repo-dir "$repo" >/dev/null
    jq -n --arg head "$integration_head" '{schema:2,run_id:"run-remediation",stage:"integration",round:1,reviewed_head:$head,adjudications:[]}' \
        >"$tmp/spent-replacement-adjudication.json"
    if [ "$spent_finding" -eq 1 ]; then
        jq '.adjudications=[{finding_id:"integration-r1-codex-cloud-1",reviewer_priority:null,adjudicated_priority:"P2",disposition:"decline",
          reason:"fixture finding adjudicated independently",evidence:"exact owner-captured finding retained",override:null}]' \
            "$tmp/spent-replacement-adjudication.json" >"$tmp/spent-findings-adjudication.json"
        mv "$tmp/spent-findings-adjudication.json" "$tmp/spent-replacement-adjudication.json"
        # harmon-devkit#2432: against this receipted findings round, a P2
        # `file` that names its follow-up issue publishes. adjudicate writes
        # no run.json state, so the file is withdrawn before the case goes on.
        jq '.adjudications[0] += {disposition:"file",reference:{type:"issue_number",value:"12",priority_ai:"p2"}}' \
            "$tmp/spent-replacement-adjudication.json" >"$tmp/spent-filed-adjudication.json"
        rem_write adjudicate --file "$tmp/spent-filed-adjudication.json" >/dev/null ||
            fail "a referenced P2 file adjudication did not publish"
        cmp -s "$tmp/spent-filed-adjudication.json" "$rem_dir/adjudications/integration-r1.json" ||
            fail "the referenced P2 file adjudication was not published byte-identically"
        rm "$rem_dir/adjudications/integration-r1.json"
    fi
    rem_write adjudicate --file "$tmp/spent-replacement-adjudication.json" >/dev/null
    node --input-type=module -e '
      const { integrationExitForRunDir } = await import(process.argv[2]);
      const result = await integrationExitForRunDir(process.argv[1], { integrationCap:5 });
      if (result.rounds_counted !== 1 || result.clean_streak !== 1 || result.cycles[0].cycle !== 2 || result.action !== "settle")
        throw new Error(JSON.stringify(result));
    ' "$rem_dir" "$asset_dir/dev-flow-exit.mjs" || fail 'settlement counted as a completed or clean review'
    if [ "$spent_finding" -eq 0 ]; then
        MIXED_REAL_CHECKER="$recovery_checker" MIXED_CHECKER_PATH="$capture_bin:$PATH" \
            CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" CAPTURE_CLEAN=1 \
            CAPTURE_REACTION_AT=2026-10-01T00:25:00Z \
            bash "$source_root/scripts/test-integrate-readiness.sh" --checker-history-record "$rem_dir" "$rem_state" "$repo" \
            >"$tmp/spent-readiness-$spent_attempt.log" 2>&1 || fail "settled attempt $spent_attempt handoff: $(cat "$tmp/spent-readiness-$spent_attempt.log")"
    fi
    git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_old_head" "$integration_head"
    git -C "$repo" reset -q "$spent_old_head" -- settled-remediation.txt
    rm -f "$repo/settled-remediation.txt"
    integration_head="$spent_old_head"
    rm -f "$rem_dir/passes/integration-r1-integrator.json" "$rem_dir/adjudications/integration-r1.json"
    pass "settled attempt $spent_case retains spend and reaches replacement receipt and normal exit"
done
# harmon-devkit#1928: sanctioned owner recovery (`settle-retained-review`) for a
# live, unhanded-off integration run whose single-attempt clean, terminal Codex
# review was retained (reserve + terminal attach) before the PR head moved
# without an admitted receipt. Accounts for that exact cycle as spent history
# only; never backfills a pass/receipt, never resets spend, never grants carry
# or exemption, and requires a current live plan lane + valid active pointer.
rtr_plan_file="$state/slates/s-remediation/plan.json"
cp "$rtr_plan_file" "$tmp/rtr-orig-plan.json"
rtr_pointer="$("$monitor" active-path --branch "$integration_branch" --repo-root "$repo")"
rtr_pointer_existed=0
if [ -f "$rtr_pointer" ]; then
    rtr_pointer_existed=1
    cp "$rtr_pointer" "$tmp/rtr-orig-pointer.json"
fi
rtr_write_plan() {
    local mode="$1"
    PLAN_FILE="$rtr_plan_file" PLAN_WRITER="$writer" PLAN_BRANCH="$integration_branch" PLAN_MODE="$mode" \
        node --input-type=module -e '
          import { writeFileSync } from "node:fs"
          const { chainDigest } = await import(process.env.PLAN_WRITER)
          const policy = {
            rigor: "deep", rigor_source: "default",
            caps: { challenge: 1, review: 1, integration: 5, remediation: 5, min_rounds: 1, wall_clock_min: 60 },
            breadth: { max_agent_runs: 20, max_parallel_agents: 1 },
            strategy: "plan", strategy_source: "default",
            role_tiers: { orchestrator: "apex", implementer: "frontier", challenger: "apex", reviewer: "frontier", integrator: "economy" },
            operator_pins: [],
          }
          const mkPlan = (runId, branch) => ({
            base_sha: "a".repeat(40), policy,
            dispatcher: { kind: "interactive", parallel_cap: 1, foreman_max_parallel: null },
            issues: [{ number: 181043, title: "Issue 181043", url: "https://example.test/issues/181043",
              verdict: "valid", candidate_files: ["f/181043.txt"], blocked_by: [] }],
            overlaps: [],
            waves: [{ number: 1, issues: [181043] }],
            lanes: [{ lane: "l181043", issue: 181043, wave: 1, branch, run_id: runId,
              fence: [{ path: "f/181043.txt" }], expansions: [] }],
          })
          const r0 = { seq: 0, at: "2026-01-01T00:00:00Z", reason: "fixture current plan",
            plan: mkPlan("run-remediation", process.env.PLAN_BRANCH) }
          const rev0 = { ...r0, prev_digest: "genesis", digest: chainDigest(r0, "genesis") }
          const revisions = [rev0]
          if (process.env.PLAN_MODE === "historical-lane") {
            const r1 = { seq: 1, at: "2026-01-01T00:01:00Z", reason: "superseded lane",
              plan: mkPlan("run-remediation-v2", process.env.PLAN_BRANCH) }
            revisions.push({ ...r1, prev_digest: rev0.digest, digest: chainDigest(r1, rev0.digest) })
          }
          writeFileSync(process.env.PLAN_FILE, `${JSON.stringify({ schema: 1, slate_id: "s-remediation", revisions }, null, 2)}\n`)
        '
}
rtr_write_plan current
mkdir -p "$(dirname "$rtr_pointer")"
jq -n --arg run run-remediation --arg branch "$integration_branch" --arg reg "$(git -C "$repo" rev-parse HEAD)" \
    '{version: 1, run_id: $run, branch: $branch, generation: 1, registry_revision: $reg}' >"$rtr_pointer"
cp "$rtr_pointer" "$tmp/rtr-valid-pointer.json"
cp "$tmp/rem-reserved.json" "$rem_dir/run.json"
cp "$tmp/rem-reserve-state.json" "$rem_state"
rm -f "${rem_state%.json}.spend.json"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_new_head" "$spent_old_head"
integration_head="$spent_new_head"
expect_refused "settle-retained-review refuses reserve-only frontier" "unattached reservation" \
    rem_write settle-retained-review --reason 'reserve only' --at 2026-10-01T00:24:00Z
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_old_head" "$spent_new_head"
integration_head="$spent_old_head"
# Nonterminal attach frontier must be refused.
jq '.phase="attached" | .trigger_comment_id="200"' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
rem_write integration-review-capture --state "$rem_state" --authority-kind attach --at 2026-10-01T00:08:00Z >/dev/null
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_new_head" "$spent_old_head"
integration_head="$spent_new_head"
expect_refused "settle-retained-review refuses nonterminal attach" "not a clean, terminal single-attempt Codex" \
    rem_write settle-retained-review --reason 'nonterminal attach' --at 2026-10-01T00:24:00Z
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_old_head" "$spent_new_head"
integration_head="$spent_old_head"
# Multi-attempt (attempt 2) clean terminal Codex attach must be refused.
rtr_a1_digest="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.snapshot' "$rem_dir/rulings/$rtr_a1_digest" >"$rem_state"
CAPTURE_NOW=2026-10-01T00:19:00Z spent_checker reserve --state "$rem_state" --repo example/repo --pr 493 \
    --head "$spent_old_head" --attempt 2 --run-id run-remediation --timeout-min 10 --finder codex-cloud --record "$rem_dir" >/dev/null
rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:19:30Z >/dev/null
jq '.phase="attached" | .trigger_comment_id="201"' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:22:00Z \
    rem_write integration-review-capture --state "$rem_state" --authority-kind attach --at 2026-10-01T00:22:30Z >/dev/null
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_new_head" "$spent_old_head"
integration_head="$spent_new_head"
expect_refused "settle-retained-review refuses multi-attempt (attempt 2) attach" "single-attempt (attempt 1)" \
    rem_write settle-retained-review --reason 'attempt 2 unsupported' --at 2026-10-01T00:24:00Z
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_old_head" "$spent_new_head"
integration_head="$spent_old_head"
# Findings attach frontier must be refused.
cp "$tmp/rem-reserved.json" "$rem_dir/run.json"
cp "$tmp/rem-reserve-state.json" "$rem_state"
jq '.phase="attached" | .trigger_comment_id="200"' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
CAPTURE_CLEAN=1 CAPTURE_CUSTOM=1 CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_CUSTOM_ACTOR=199175422 \
    CAPTURE_CUSTOM_AT=2026-10-01T00:08:00Z CAPTURE_REACTION_AT=2026-10-01T00:08:00Z \
    rem_write integration-review-capture --state "$rem_state" --authority-kind attach --at 2026-10-01T00:08:30Z >/dev/null
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_new_head" "$spent_old_head"
integration_head="$spent_new_head"
expect_refused "settle-retained-review refuses findings attach" "recorded findings" \
    rem_write settle-retained-review --reason 'findings attach' --at 2026-10-01T00:24:00Z
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_old_head" "$spent_new_head"
integration_head="$spent_old_head"
# Capture a real single-attempt clean terminal Codex attach on spent_old_head (no receipt).
cp "$tmp/rem-reserved.json" "$rem_dir/run.json"
cp "$tmp/rem-reserve-state.json" "$rem_state"
jq '.phase="attached" | .trigger_comment_id="200"' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:08:00Z \
    rem_write integration-review-capture --state "$rem_state" --authority-kind attach --at 2026-10-01T00:08:30Z >/dev/null
rtr_clean_digest="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.snapshot' "$rem_dir/rulings/$rtr_clean_digest" >"$rem_state"
cp "$rem_dir/run.json" "$tmp/rtr-clean-attached.json"
cp "$rem_state" "$tmp/rtr-clean-state.json"
# Refusals on absent or stale active pointer / current plan bindings.
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_new_head" "$spent_old_head"
integration_head="$spent_new_head"
rm -f "$rtr_pointer"
expect_refused "settle-retained-review refuses absent active pointer" "no active run pointer" \
    rem_write settle-retained-review --reason 'missing pointer' --at 2026-10-01T00:24:00Z
jq '.run_id="other-run"' "$tmp/rtr-valid-pointer.json" >"$rtr_pointer"
expect_refused "settle-retained-review refuses stale active pointer run_id" "active pointer is invalid or stale" \
    rem_write settle-retained-review --reason 'stale pointer run' --at 2026-10-01T00:24:00Z
jq '.branch="other-branch"' "$tmp/rtr-valid-pointer.json" >"$rtr_pointer"
expect_refused "settle-retained-review refuses stale active pointer branch" "active pointer is invalid or stale" \
    rem_write settle-retained-review --reason 'stale pointer branch' --at 2026-10-01T00:24:00Z
jq '.generation=0' "$tmp/rtr-valid-pointer.json" >"$rtr_pointer"
expect_refused "settle-retained-review refuses invalid active pointer generation" "active pointer is invalid or stale" \
    rem_write settle-retained-review --reason 'invalid pointer generation' --at 2026-10-01T00:24:00Z
cp "$tmp/rtr-valid-pointer.json" "$rtr_pointer"
mv "$rtr_plan_file" "$tmp/rtr-current-plan.json"
expect_refused "settle-retained-review refuses absent slate plan" "current validated plan" \
    rem_write settle-retained-review --reason 'missing plan' --at 2026-10-01T00:24:00Z
cp "$tmp/rtr-orig-plan.json" "$rtr_plan_file"
expect_refused "settle-retained-review refuses stale plan lane branch" "binds branch" \
    rem_write settle-retained-review --reason 'stale plan branch' --at 2026-10-01T00:24:00Z
rtr_write_plan historical-lane
expect_refused "settle-retained-review refuses historical-only lane not in latest plan" "current live lane" \
    rem_write settle-retained-review --reason 'historical lane only' --at 2026-10-01T00:24:00Z
cp "$tmp/rtr-current-plan.json" "$rtr_plan_file"
# Refusals on the retained clean attach before/after head move.
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_old_head" "$spent_new_head"
integration_head="$spent_old_head"
expect_refused "settle-retained-review refuses when branch has not moved" "still at retained reviewed head" \
    rem_write settle-retained-review --reason 'branch unmoved' --at 2026-10-01T00:24:00Z
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_new_head" "$spent_old_head"
integration_head="$spent_new_head"
expect_usage "settle-retained-review requires --reason" "--reason is required" \
    rem_write settle-retained-review --at 2026-10-01T00:24:00Z
expect_usage "settle-retained-review refuses blank --reason" "--reason is required" \
    rem_write settle-retained-review --reason '   ' --at 2026-10-01T00:24:00Z
expect_refused "settle-retained-review requires valid slate owner token" "owner token does not match" \
    rem_write settle-retained-review --owner-token wrong-token --reason 'bad token' --at 2026-10-01T00:24:00Z
expect_refused "settle-retained-review refuses wrong parent digest" "does not match the current Codex retained frontier" \
    rem_write settle-retained-review --reason 'wrong parent' --parent-authority-digest "0000000000000000000000000000000000000000000000000000000000000000" --at 2026-10-01T00:24:00Z
CAPTURE_DRAFT=false expect_refused "settle-retained-review refuses non-draft PR" "must be an open draft" \
    rem_write settle-retained-review --reason 'promoted pr' --at 2026-10-01T00:24:00Z
for rtr_pr_state in CLOSED MERGED; do
    CAPTURE_PR_STATE="$rtr_pr_state" expect_refused "settle-retained-review refuses $rtr_pr_state PR" "must be an open draft" \
        rem_write settle-retained-review --reason 'closed pr' --at 2026-10-01T00:24:00Z
done
CAPTURE_BRANCH=other-branch expect_refused "settle-retained-review refuses wrong PR headRefName" "does not match bound branch" \
    rem_write settle-retained-review --reason 'wrong branch' --at 2026-10-01T00:24:00Z
integration_head="$spent_old_head"
expect_refused "settle-retained-review refuses live PR still on retained head" "still on retained reviewed head" \
    rem_write settle-retained-review --reason 'live pr unmoved' --at 2026-10-01T00:24:00Z
integration_head="$spent_new_head"
rtr_other_head="$(printf 'unsynced local head\n' | git -C "$repo" commit-tree "$spent_new_head^{tree}" -p "$spent_new_head")"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$rtr_other_head" "$spent_new_head"
expect_refused "settle-retained-review refuses unsynced local branch" "does not match live PR" \
    rem_write settle-retained-review --reason 'local unsynced' --at 2026-10-01T00:24:00Z
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_new_head" "$rtr_other_head"
# Closed run must be refused (restore valid pointer after close retires it).
rem_write close --outcome escalated --exit stuck --at 2026-10-01T00:23:00Z >/dev/null
cp "$tmp/rtr-valid-pointer.json" "$rtr_pointer"
expect_refused "settle-retained-review refuses closed run" "live, unpromoted run" \
    rem_write settle-retained-review --reason 'closed run' --at 2026-10-01T00:24:00Z
cp "$tmp/rtr-clean-attached.json" "$rem_dir/run.json"
# Already-receipted cycle must be refused.
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_old_head" "$spent_new_head"
integration_head="$spent_old_head"
jq --arg head "$spent_old_head" '.run.run_id="run-remediation" | .head=$head | .produced_at="2026-10-01T00:09:00Z" |
  .payload.settled_at=.produced_at | .payload.integration_round=1 |
  .payload.codex_cycle={head:$head,cycle:1,charged:1,exempt:0,attempt:1,trigger_comment_id:"200",exit_code:0,
    accepted:{surface:"reaction",id:"901",reviewed_commit:$head}}' "$integration_pass" >"$tmp/rtr-already-receipted-pass.json"
CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:08:00Z \
    rem_write receipt --pass "$tmp/rtr-already-receipted-pass.json" --codex-state "$rem_state" --codex-repo-dir "$repo" >/dev/null
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_new_head" "$spent_old_head"
integration_head="$spent_new_head"
expect_refused "settle-retained-review refuses already-receipted cycle" "already has an admitted receipt" \
    rem_write settle-retained-review --reason 'already receipted' --at 2026-10-01T00:24:00Z
rm -f "$rem_dir/passes/integration-r1-integrator.json"
pass "settle-retained-review fails closed on multi-attempt, absent/stale bindings, nonterminal, findings, unmoved, non-draft, closed, and receipted evidence"
# End-to-end single-attempt (attempt 1) recovery path: settle -> block carry ->
# preserve spend -> force fresh charged cycle 2 -> receipt -> handoff readiness.
rm -f "${rem_state%.json}.spend.json" "$rem_dir/passes/integration-r1-integrator.json" "$rem_dir/adjudications/integration-r1.json"
cp "$tmp/rtr-clean-attached.json" "$rem_dir/run.json"
cp "$tmp/rtr-clean-state.json" "$rem_state"
rtr_frontier_digest="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
rtr_receipts_before="$(jq '.receipts | length' "$rem_dir/run.json")"
# Before recovery, reserve --record and remediation both block on the unreceipted terminal review.
expect_refused "unrecovered attempt 1 blocks remediation" "integration-receipt-required" rem_transition
if CAPTURE_NOW=2026-10-01T00:23:30Z spent_checker reserve --state "$rem_state" --repo example/repo --pr 493 \
    --head "$spent_new_head" --attempt 1 --run-id run-remediation --timeout-min 10 --finder codex-cloud \
    --record "$rem_dir" --integration-cap 5 >"$tmp/rtr-pre-reserve.out" 2>&1; then
    fail "reserve succeeded before settle-retained-review"
fi
grep -qF 'prior terminal review must be receipted' "$tmp/rtr-pre-reserve.out" ||
    fail "pre-recovery reserve refusal did not name receipt requirement: $(cat "$tmp/rtr-pre-reserve.out")"
# Run sanctioned owner recovery.
rem_write settle-retained-review --reason "signed base merge advanced PR head before receipt" \
    --parent-authority-digest "$rtr_frontier_digest" --at 2026-10-01T00:24:00Z >/dev/null
[ "$(jq '.receipts | length' "$rem_dir/run.json")" -eq "$rtr_receipts_before" ] ||
    fail "settle-retained-review fabricated a receipt"
rtr_settle_digest="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq -e --arg head "$spent_new_head" --arg old "$spent_old_head" \
    '.kind == "settle" and .snapshot.settlement_kind == "retained-terminal-review" and
     .snapshot.phase == "spent" and .snapshot.head == $old and .snapshot.settlement_head == $head and
     .snapshot.attempt == 1 and .snapshot.charged_cycles == 1 and .snapshot.exempt_cycles == 0' \
    "$rem_dir/rulings/$rtr_settle_digest" >/dev/null ||
    fail "retained settlement ruling did not record exact spent history"
# Replay of settle-retained-review refuses (already settled).
expect_refused "replaying settle-retained-review refuses" "already settled" \
    rem_write settle-retained-review --reason 'duplicate settlement' --at 2026-10-01T00:24:05Z
# Remediation transition is now unblocked without fabricating a pass.
cp "$rem_dir/run.json" "$tmp/rtr-post-settle.json"
rem_transition >/dev/null
cp "$tmp/rtr-post-settle.json" "$rem_dir/run.json"
# Even though spent_new_head has an identical tree to spent_old_head, carry MUST refuse (exit 17)
# both with --record and when auto-discovering the run record via --repo-dir.
rtr_carry_rc=0
rtr_carry_out="$(spent_checker carry --state "$rem_state" --head "$spent_new_head" --run-id run-remediation --record "$rem_dir" --repo-dir "$repo" 2>&1)" || rtr_carry_rc=$?
[ "$rtr_carry_rc" -eq 17 ] || fail "carry after settled review (--record) expected exit 17, got $rtr_carry_rc: $rtr_carry_out"
grep -qF 'settled as spent history' <<<"$rtr_carry_out" || fail "carry (--record) exited 17 for unexpected reason: $rtr_carry_out"
rtr_carry_rc=0
rtr_carry_out="$(spent_checker carry --state "$rem_state" --head "$spent_new_head" --run-id run-remediation --repo-dir "$repo" 2>&1)" || rtr_carry_rc=$?
[ "$rtr_carry_rc" -eq 17 ] || fail "carry after settled review (auto-discovered) expected exit 17, got $rtr_carry_rc: $rtr_carry_out"
grep -qF 'settled as spent history' <<<"$rtr_carry_out" || fail "carry (auto-discovered) exited 17 for unexpected reason: $rtr_carry_out"
# A stale pre-verdict checker copy cannot retry a settled cycle even if the
# provider reports the original head again and --record is omitted.
jq 'del(.last_reviewed_head, .last_reviewed_verdict)' "$rem_state" >"$tmp/rtr-stale-retry.json"
if rtr_retry_out="$(integration_head="$spent_old_head" CAPTURE_NOW=2026-10-01T00:24:30Z \
    spent_checker reserve --state "$tmp/rtr-stale-retry.json" --repo example/repo --pr 493 \
    --head "$spent_old_head" --attempt 2 --run-id run-remediation --timeout-min 10 \
    --finder codex-cloud --repo-dir "$repo" 2>&1)"; then
    fail "retry reused an auto-discovered settled review"
fi
grep -qF 'this review cycle was settled as spent history' <<<"$rtr_retry_out" ||
    fail "auto-discovered retry refused for unexpected reason: $rtr_retry_out"
# Cap enforcement remains intact: cycle 1 is spent, so --integration-cap 1 refuses cycle 2.
if CAPTURE_NOW=2026-10-01T00:24:30Z spent_checker reserve --state "$rem_state" --repo example/repo --pr 493 \
    --head "$spent_new_head" --attempt 1 --run-id run-remediation --timeout-min 10 --finder codex-cloud \
    --record "$rem_dir" --integration-cap 1 --integration-exempt-cap 1 >"$tmp/rtr-cap1-reserve.out" 2>&1; then
    fail "reserve allowed cycle 2 under cap 1 after retained settlement"
fi
# Reserve fresh cycle 2 under cap 5 (even with exempt cap 5): MUST be charged, NEVER exempt.
CAPTURE_NOW=2026-10-01T00:24:30Z spent_checker reserve --state "$rem_state" --repo example/repo --pr 493 \
    --head "$spent_new_head" --attempt 1 --run-id run-remediation --timeout-min 10 --finder codex-cloud \
    --record "$rem_dir" --integration-cap 5 --integration-exempt-cap 5 >/dev/null
jq -e --arg head "$spent_new_head" \
    '.head == $head and .phase == "reserved" and .charged_cycles == 2 and .exempt_cycles == 0 and .attempt == 1' \
    "$rem_state" >/dev/null ||
    fail "cycle 2 after retained settlement did not charge properly: $(cat "$rem_state")"
rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:24:35Z >/dev/null
jq '.phase="attached" | .trigger_comment_id="202"' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
CAPTURE_CLEAN=1 CAPTURE_TRIGGER_AT=2026-10-01T00:24:45Z CAPTURE_REACTION_AT=2026-10-01T00:25:00Z \
    rem_write integration-review-capture --state "$rem_state" --authority-kind attach --at 2026-10-01T00:25:30Z >/dev/null
rtr_c2_digest="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.snapshot' "$rem_dir/rulings/$rtr_c2_digest" >"$rem_state"
jq --arg head "$spent_new_head" '.run.run_id="run-remediation" | .head=$head | .produced_at="2026-10-01T00:35:00Z" |
  .payload.settled_at=.produced_at | .payload.integration_round=1 |
  .payload.codex_cycle={head:$head,cycle:2,charged:2,exempt:0,attempt:1,trigger_comment_id:"202",exit_code:0,
    accepted:{surface:"reaction",id:"901",reviewed_commit:$head}}' "$integration_pass" >"$tmp/rtr-c2-pass.json"
CAPTURE_CLEAN=1 CAPTURE_TRIGGER_AT=2026-10-01T00:24:45Z CAPTURE_REACTION_AT=2026-10-01T00:25:00Z \
    rem_write receipt --pass "$tmp/rtr-c2-pass.json" --codex-state "$rem_state" --codex-repo-dir "$repo" >/dev/null
jq -n --arg head "$spent_new_head" '{schema:2,run_id:"run-remediation",stage:"integration",round:1,reviewed_head:$head,adjudications:[]}' \
    >"$tmp/rtr-c2-adj.json"
rem_write adjudicate --file "$tmp/rtr-c2-adj.json" >/dev/null
node --input-type=module -e '
  const { integrationExitForRunDir } = await import(process.argv[2]);
  const result = await integrationExitForRunDir(process.argv[1], { integrationCap: 5 });
  if (result.rounds_counted !== 1 || result.clean_streak !== 1 || result.cycles[0].cycle !== 2 || result.action !== "settle")
    throw new Error(JSON.stringify(result));
' "$rem_dir" "$asset_dir/dev-flow-exit.mjs" || fail "retained settlement counted toward clean streak"
MIXED_REAL_CHECKER="$recovery_checker" MIXED_CHECKER_PATH="$capture_bin:$PATH" \
    CAPTURE_HEAD="$spent_new_head" CAPTURE_BASE="$capture_base" CAPTURE_CLEAN=1 \
    CAPTURE_TRIGGER_AT=2026-10-01T00:24:45Z CAPTURE_REACTION_AT=2026-10-01T00:25:00Z \
    bash "$source_root/scripts/test-integrate-readiness.sh" --checker-history-record "$rem_dir" "$rem_state" "$repo" \
    >"$tmp/rtr-readiness.log" 2>&1 || fail "retained settlement handoff: $(cat "$tmp/rtr-readiness.log")"
# Tampering with the retained settlement ruling fails replay validation.
cp "$rem_dir/rulings/$rtr_settle_digest" "$tmp/rtr-settle-backup.json"
jq '.snapshot.charged_cycles = 0' "$tmp/rtr-settle-backup.json" >"$rem_dir/rulings/$rtr_settle_digest"
if node --input-type=module -e '
  const { integrationExitForRunDir } = await import(process.argv[2]);
  await integrationExitForRunDir(process.argv[1], { integrationCap: 5 });
' "$rem_dir" "$asset_dir/dev-flow-exit.mjs" >/dev/null 2>&1; then
    mv "$tmp/rtr-settle-backup.json" "$rem_dir/rulings/$rtr_settle_digest"
    fail "tampered retained settlement ruling passed replay validation"
fi
mv "$tmp/rtr-settle-backup.json" "$rem_dir/rulings/$rtr_settle_digest"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$spent_old_head" "$spent_new_head"
integration_head="$spent_old_head"
rm -f "$rem_dir/passes/integration-r1-integrator.json" "$rem_dir/adjudications/integration-r1.json"
cp "$tmp/rtr-orig-plan.json" "$rtr_plan_file"
if [ "$rtr_pointer_existed" -eq 1 ]; then
    cp "$tmp/rtr-orig-pointer.json" "$rtr_pointer"
else
    rm -f "$rtr_pointer"
fi
pass "settle-retained-review settles single-attempt spent history, forces fresh charged cycle 2, and reaches handoff"
cp "$tmp/rem-reserved.json" "$rem_dir/run.json"
cp "$tmp/rem-reserve-state.json" "$rem_state"
cp "$tmp/spent-policy-before.json" "$rem_dir/policy.json"
rm -f "${rem_state%.json}.spend.json"
# An actual released-unused reservation keeps its immutable identity and refund.
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:20:00Z CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    bash "$recovery_checker" release --state "$rem_state" --note 'unused remediation fixture' --now 2026-10-01T00:20:00Z) >/dev/null
cp "$rem_state" "$tmp/rem-exact-released.json"
rem_transition >/dev/null
cp "$tmp/rem-reserved.json" "$rem_dir/run.json"
pass "exact released-unused reservation proof permits remediation"
# Replacing the released reservation preserves its history, even when the
# refunded ordinal is reused. Historical proof pays only the old debt.
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:21:00Z CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    bash "$recovery_checker" reserve --state "$rem_state" --repo example/repo --pr 493 \
    --head "$integration_head" --attempt 1 --run-id run-remediation --timeout-min 10 --finder codex-cloud) >/dev/null
expect_refused "released R1 cannot authorize uncaptured pending R2" "uncaptured reservation" rem_transition
rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:21:30Z >/dev/null
cp "$rem_dir/run.json" "$tmp/rem-release-r2-reserved-record.json"
expect_refused "released R1 cannot authorize retained pending R2" "integration-receipt-required" rem_transition
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:32:00Z CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    bash "$recovery_checker" release --state "$rem_state" --note 'second unused fixture' --now 2026-10-01T00:32:00Z) >/dev/null
cp "$rem_state" "$tmp/rem-release-r2-state.json"
rem_transition >/dev/null
cp "$tmp/rem-release-r2-reserved-record.json" "$rem_dir/run.json"
pass "released R1 followed by released R2 settles both retained debts"
for mutation in wrong-head wrong-time release-before-reserve release-after-replacement wrong-finder wrong-run ambiguous malformed; do
    case "$mutation" in
    wrong-head) filter='.superseded_reservations[1].head=("f" * 40)' ;;
    wrong-time) filter='.superseded_reservations[1].reserved_at="2026-10-01T00:06:01Z"' ;;
    release-before-reserve) filter='.superseded_reservations[1].released_at="2026-10-01T00:05:00Z"' ;;
    release-after-replacement) filter='.superseded_reservations[1].released_at="2026-10-01T00:22:00Z"' ;;
    wrong-finder) filter='.finder.slug="other-finder"' ;;
    wrong-run) filter='.run_id="other-run"' ;;
    ambiguous) filter='.superseded_reservations += [.superseded_reservations[1]]' ;;
    malformed) filter='.superseded_reservations[1].released_at="invalid"' ;;
    esac
    jq "$filter" "$tmp/rem-release-r2-state.json" >"$rem_state"
    expect_refused "$mutation historical release proof refuses" "integration-receipt-required" rem_transition
    cmp -s "$rem_dir/run.json" "$tmp/rem-release-r2-reserved-record.json" || fail "release proof refusal changed the record"
done
cp "$tmp/rem-exact-released.json" "$rem_state"
expect_refused "old released R1 cannot hide lost retained R2" "integration-receipt-required" rem_transition
cp "$tmp/rem-reserved.json" "$rem_dir/run.json"
pass "historical release proof binds exact identity, coherent times and owner container"
jq '.head=("f" * 40)' "$tmp/rem-exact-released.json" >"$rem_state"
expect_refused "released-unused proof must match the retained reservation identity" "integration-receipt-required" rem_transition
cp "$tmp/rem-exact-released.json" "$rem_state"
# Refunds reuse the ordinal. Only the old reservation's exact identity is paid;
# losing a new same-ordinal reservation cannot make that old release pay twice.
jq '.phase="reserved" | .charged_cycles=1 | .exempt_cycles=0 |
  .reserved_at="2026-10-01T00:20:30Z"' "$rem_state" >"$tmp/rem-after-release-reserve.json"
rem_write integration-review-capture --state "$tmp/rem-after-release-reserve.json" --authority-kind reserve --at 2026-10-01T00:20:40Z >/dev/null
rm "$tmp/rem-after-release-reserve.json"
expect_refused "older released state cannot discharge lost newer reservation debt" "integration-receipt-required" rem_transition
cp "$tmp/rem-reserved.json" "$rem_dir/run.json"
cp "$tmp/rem-reserve-state.json" "$rem_state"
pass "mismatched and older released-unused proofs cannot discharge another reservation"
# Capture at a pending exit, then make the live review terminal independently.
jq '.phase="attached" | .trigger_comment_id="200"' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
rem_write integration-review-capture --state "$rem_state" --authority-kind attach --at 2026-10-01T00:07:30Z >/dev/null
cp "$rem_dir/run.json" "$tmp/rem-pending-attach.json"
cp "$tmp/rem-release-r2-state.json" "$rem_state"
expect_refused "release history cannot contradict retained R1 attachment" "integration-receipt-required" rem_transition
cmp -s "$rem_dir/run.json" "$tmp/rem-pending-attach.json" || fail "contradictory release refusal changed the record"
# Public capture deliberately does not mutate caller input: use its retained
# controls as the canonical state the integrator would have attached itself.
rem_attach_digest="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.snapshot' "$rem_dir/rulings/$rem_attach_digest" >"$rem_state"
expect_refused "nonterminal attach cannot count as terminal" "integration-receipt-required" rem_transition
CAPTURE_CLEAN=1 expect_refused "live terminal cycle still requires receipt" "integration-receipt-required" rem_transition
pass "pending attach refuses without an admitted terminal receipt"
# An old terminal file must never replace canonical live state, even before
# the owner has captured the live newer reservation.
cp "$rem_state" "$tmp/rem-stale-state.json"
expect_refused "caller-named snapshot cannot replace canonical state" "not a supported canonical live state location" \
    rem_transition --finder-state "codex-cloud=$tmp/rem-stale-state.json"
jq '.phase="reserved" | .charged_cycles=2 | .attempt=1 | .trigger_comment_id=null | .reserved_at="2026-10-01T00:08:00Z"' \
    "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
CAPTURE_CLEAN=1 expect_refused "retained cycle debt refuses before classifying newer uncaptured live state" "integration-receipt-required" rem_transition
pass "stale caller-named state and newer unretained live reservation both refuse"
cp "$tmp/rem-stale-state.json" "$rem_state"
# #1630: genuinely admit checker-only cycle 1 before any role exists. The
# existing fixture captured a pending attachment; live authentication observes
# its later clean reaction without enriching those immutable authority bytes.
cp "$rem_dir/run.json" "$tmp/checker-before.json"
CAPTURE_CLEAN=1 rem_write checker-cycle-receipt --state "$rem_state" --repo-dir "$repo" --at 2026-10-01T00:23:00Z >/dev/null
CAPTURE_CLEAN=1 rem_write checker-cycle-receipt --state "$rem_state" --repo-dir "$repo" --at 2026-10-01T00:23:15Z >/dev/null
checker_digest="$(jq -r '.checker_cycle_receipts[0].digest' "$rem_dir/run.json")"
checker_receipt="$rem_dir/checker-cycles/$checker_digest.json"
jq -e '.kind == "checker-cycle" and .cycle.cycle == 1 and .cycle.exit_code == 0 and
  .cycle.accepted.id == "901" and (has("producer") | not) and (has("role") | not)' "$checker_receipt" >/dev/null ||
    fail 'checker history fabricated an agent result or lost accepted evidence'
[ ! -e "$rem_dir/passes/integration-r1-integrator.json" ] || fail 'checker receipt consumed an integrator round'
cp "$rem_dir/run.json" "$tmp/checker-admitted.json"
CAPTURE_CLEAN=1 rem_transition >/dev/null
cp "$tmp/checker-admitted.json" "$rem_dir/run.json"
pass "authenticated checker receipt is immutable, idempotent and discharges head-movement debt without a role pass"
# Retained receipts remain checked even by the head-movement guard. Neither
# a missing file nor altered bytes can turn historical evidence into authority.
cp "$checker_receipt" "$tmp/checker-receipt-original.json"
printf '\n' >>"$checker_receipt"
CAPTURE_CLEAN=1 expect_refused "altered historical checker bytes" "checker receipt digest mismatch" rem_transition
cp "$tmp/checker-receipt-original.json" "$checker_receipt"
mv "$checker_receipt" "$checker_receipt.missing"
CAPTURE_CLEAN=1 expect_refused "missing historical checker bytes" "checker-cycles" rem_transition
mv "$checker_receipt.missing" "$checker_receipt"
cp "$rem_dir/run.json" "$tmp/checker-mixed-start.json"
# A real new head with unavailable carry proof owes cycle 2. Preserve the
# original admitted cycle and its ordinal; the actual first role pass is r1.
cp "$rem_state" "$tmp/checker-state-before-catchup.json"
cp "${rem_state%.json}.spend.json" "$tmp/checker-spend-before-catchup.json"
cp "$rem_dir/policy.json" "$tmp/checker-policy-before-catchup.json"
resolve_fixture_policy "$rem_dir/policy.json" 5
# The owner normally retains the resolver's provenance in the run projection.
# This writer fixture used only raw resolver output until it reached readiness.
jq '.rigor.source = (.rigor.chosen_by // "default_rigor")' "$rem_dir/policy.json" >"$rem_dir/policy.json.next"
mv "$rem_dir/policy.json.next" "$rem_dir/policy.json"
checker_original_head="$integration_head"
checker_base_advance="$(printf 'fixture base advance\n' | git -C "$repo" commit-tree "$capture_base^{tree}" -p "$capture_base")"
checker_catchup="$(printf 'fixture base catch-up\n' | git -C "$repo" commit-tree "$integration_head^{tree}" -p "$integration_head" -p "$checker_base_advance")"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$checker_catchup" "$integration_head"
integration_head="$checker_catchup"
# No reviewed base identity was available to the initial checker state. The
# actual carry command must refuse, so no carried evidence is invented.
jq --arg origin "$checker_original_head" '.last_reviewed_head=$origin | .last_reviewed_verdict="clean" |
  .last_reviewed_base_sha=null' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
checker_carry_rc=0
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    bash "$recovery_checker" carry --state "$rem_state" --head "$integration_head" --run-id run-remediation --repo-dir "$repo" \
    --record "$rem_dir") >"$tmp/checker-carry.json" 2>&1 || checker_carry_rc=$?
[ "$checker_carry_rc" -eq 17 ] || fail "unavailable base proof did not refuse carry: $(cat "$tmp/checker-carry.json")"
CAPTURE_CLEAN=1 expect_refused "checker history cannot be backfilled after a head move" "checker receipt authentication failed" \
    rem_write checker-cycle-receipt --state "$rem_state" --repo-dir "$repo" --at 2026-10-01T00:32:00Z
# Use the real checker reservation and owner captures for the actual second
# review. Its clean result is a genuine dispatched integrator envelope.
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:23:30Z CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    bash "$recovery_checker" reserve --state "$rem_state" --repo example/repo --pr 493 \
    --head "$integration_head" --attempt 1 --run-id run-remediation --timeout-min 10 --finder codex-cloud \
    --record "$rem_dir" --integration-cap 5) >/dev/null
rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:23:31Z >/dev/null
jq '.phase="attached" | .trigger_comment_id="202"' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:25:00Z rem_write integration-review-capture --state "$rem_state" --authority-kind attach --at 2026-10-01T00:25:30Z >/dev/null
checker_second_digest="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.snapshot' "$rem_dir/rulings/$checker_second_digest" >"$rem_state"
checker_second_pass="$tmp/checker-second-integrator.json"
jq --arg head "$integration_head" '.run.run_id="run-remediation" | .head=$head | .produced_at="2026-10-01T00:35:00Z" |
  .payload.settled_at="2026-10-01T00:35:00Z" | .payload.integration_round=1 |
  .payload.codex_cycle={head:$head,cycle:2,charged:2,exempt:0,attempt:1,trigger_comment_id:"202",exit_code:0,
    accepted:{surface:"reaction",id:"901",reviewed_commit:$head}}' "$integration_pass" >"$checker_second_pass"
CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:25:00Z rem_write receipt --pass "$checker_second_pass" --codex-state "$rem_state" --codex-repo-dir "$repo" >/dev/null
jq -n --arg head "$integration_head" '{schema:2,run_id:"run-remediation",stage:"integration",round:1,reviewed_head:$head,adjudications:[]}' \
    >"$tmp/checker-second-adjudication.json"
rem_write adjudicate --file "$tmp/checker-second-adjudication.json" >/dev/null
node --input-type=module -e '
 const { integrationExitForRunDir } = await import(process.argv[2]);
 const result = await integrationExitForRunDir(process.argv[1], { integrationCap:5 });
 if (result.outcome !== "converged" || result.rounds_counted !== 2 || result.clean_streak !== 2 ||
     result.cycles[0].rounds.length !== 0 || result.cycles[1].rounds[0] !== 1) throw new Error(JSON.stringify(result));
' "$rem_dir" "$asset_dir/dev-flow-exit.mjs" || fail 'mixed checker/dispatched history did not retain both actual cycles'
MIXED_REAL_CHECKER="$recovery_checker" MIXED_CHECKER_PATH="$capture_bin:$PATH" \
    CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:25:00Z \
    bash "$source_root/scripts/test-integrate-readiness.sh" --checker-history-record "$rem_dir" "$rem_state" "$repo" >"$tmp/checker-readiness.log" 2>&1 ||
    fail "actual mixed history failed readiness: $(cat "$tmp/checker-readiness.log")"
pass "checker-only cycle 1 → catch-up without carry → actual dispatched cycle 2/pass round 1 retains contiguous clean history"
# Restore this isolated fixture branch and record for the independent tests.
git -C "$repo" update-ref "refs/heads/$integration_branch" "$checker_original_head" "$checker_catchup"
integration_head="$checker_original_head"
cp "$tmp/checker-state-before-catchup.json" "$rem_state"
cp "$tmp/checker-spend-before-catchup.json" "${rem_state%.json}.spend.json"
cp "$tmp/checker-policy-before-catchup.json" "$rem_dir/policy.json"
rm -f "$rem_dir/passes/integration-r1-integrator.json" "$rem_dir/adjudications/integration-r1.json"

# Keep the actual admitted receipt for the mixed-history integration fixture.
# Restore the independent role-only debt regressions below to their own state.
cp "$tmp/checker-before.json" "$rem_dir/run.json"

# A true admitted terminal receipt allows the transition, even though the
# immutable attach capture was pending. Receipt authenticates its fresh verdict.
rem_pass="$tmp/rem-integrator-pass.json"
jq --arg head "$integration_head" '.run.run_id="run-remediation" | .head=$head | .produced_at="2026-10-01T00:30:00Z" |
  .payload.settled_at="2026-10-01T00:30:00Z" | .payload.integration_round=1 |
  .payload.codex_cycle={head:$head,cycle:1,attempt:1,trigger_comment_id:"200",exit_code:0,
    accepted:{surface:"reaction",id:"901",reviewed_commit:$head}}' "$integration_pass" >"$rem_pass"
CAPTURE_CLEAN=1 rem_write receipt --pass "$rem_pass" --codex-state "$rem_state" --codex-repo-dir "$repo" >/dev/null
cp "$rem_dir/run.json" "$tmp/rem-receipted.json"
CAPTURE_CLEAN=1 rem_transition >/dev/null
cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
pass "fresh terminal observation with an admitted receipt permits remediation"
# A receipt only pays the exact captured cycle. If live state advances or is
# replaced, remediation still refuses but must never poll GitHub under the lock.
jq '.trigger_comment_id="201"' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
cat >"$tmp/rem-forbidden-check.cjs" <<'JS'
const cp = require('node:child_process')
const fs = require('node:fs')
const original = cp.execFileSync
cp.execFileSync = function (command, args, ...rest) {
  if (command === 'bash' && args?.[0]?.endsWith('/check-codex-cloud-review.sh') && args[1] === 'check') {
    fs.appendFileSync(process.env.REMEDIATION_CHECKER_CALL_LOG, 'check\n')
    throw new Error('receipt refusal must not invoke the checker')
  }
  return original.call(this, command, args, ...rest)
}
require('node:module').syncBuiltinESMExports()
JS
cp "$rem_dir/run.json" "$tmp/rem-before-unreceipted-frontier.json"
rm -f "$tmp/rem-checker-calls.log"
output="$(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    REMEDIATION_CHECKER_CALL_LOG="$tmp/rem-checker-calls.log" NODE_OPTIONS="--require=$tmp/rem-forbidden-check.cjs" \
    RUN_RECORD_OWNER_TOKEN="$(token_for s-remediation)" node "$capture_writer" transition \
    --slate s-remediation --session alice --run-id run-remediation --stage implement --exit remediating \
    --at 2026-10-01T00:40:00Z 2>&1)" && fail "unreceipted live frontier unexpectedly passed: $output"
grep -qF 'finish polling, capture the terminal attach, dispatch the integrator and run receipt' <<<"$output" || fail "unreceipted live frontier refusal lacked recovery guidance: $output"
[ ! -e "$tmp/rem-checker-calls.log" ] || fail "unreceipted live frontier invoked the checker"
cmp -s "$rem_dir/run.json" "$tmp/rem-before-unreceipted-frontier.json" || fail "unreceipted refusal changed run.json"
[ ! -e "$rem_dir/run.json.wlock" ] || fail "unreceipted refusal left the run-record mutex behind"
pass "unreceipted live frontier refuses with guidance without checker calls or lock residue"
cp "$tmp/rem-stale-state.json" "$rem_state"
# Even an admitted old terminal snapshot cannot authorize a newer reservation.
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    bash "$recovery_checker" check --state "$rem_state" --run-id run-remediation --repo-dir "$repo") >/dev/null
cp "$rem_state" "$tmp/rem-old-terminal.json"
# A later head's paid review cannot receipt R1's old-head reservation. Its
# preserved exact release history must settle R1 independently instead.
cp "${rem_state%.json}.spend.json" "$tmp/rem-before-release-head-spend.json"
mv "$rem_dir/passes/integration-r1-integrator.json" "$tmp/rem-before-release-head-pass.json"
cp "$tmp/rem-reserved.json" "$rem_dir/run.json"
cp "$tmp/rem-exact-released.json" "$rem_state"
rem_release_head_a="$integration_head"
rem_release_head_b="$(git -C "$repo" commit-tree "$integration_head^{tree}" -p "$integration_head" -m 'review after an unused released reservation')"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$rem_release_head_b" "$rem_release_head_a"
integration_head="$rem_release_head_b"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:21:00Z CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    bash "$recovery_checker" reserve --state "$rem_state" --repo example/repo --pr 493 \
    --head "$integration_head" --attempt 1 --run-id run-remediation --timeout-min 10 --finder codex-cloud) >/dev/null
rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:21:30Z >/dev/null
jq '.phase="attached" | .trigger_comment_id="202"' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:25:00Z rem_write integration-review-capture \
    --state "$rem_state" --authority-kind attach --at 2026-10-01T00:25:30Z >/dev/null
rem_release_attach_digest="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.snapshot' "$rem_dir/rulings/$rem_release_attach_digest" >"$rem_state"
jq --arg head "$integration_head" '.head=$head | .payload.codex_cycle.head=$head |
  .payload.codex_cycle.trigger_comment_id="202" | .payload.codex_cycle.accepted.reviewed_commit=$head' \
    "$rem_pass" >"$tmp/rem-released-new-head-pass.json"
CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:25:00Z rem_write receipt \
    --pass "$tmp/rem-released-new-head-pass.json" --codex-state "$rem_state" --codex-repo-dir "$repo" >/dev/null
CAPTURE_CLEAN=1 rem_transition >/dev/null
git -C "$repo" update-ref "refs/heads/$integration_branch" "$rem_release_head_a" "$rem_release_head_b"
integration_head="$rem_release_head_a"
mv "$rem_dir/passes/integration-r1-integrator.json" "$tmp/rem-release-head-admitted-pass.json"
mv "$tmp/rem-before-release-head-pass.json" "$rem_dir/passes/integration-r1-integrator.json"
cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
cp "$tmp/rem-old-terminal.json" "$rem_state"
cp "$tmp/rem-before-release-head-spend.json" "${rem_state%.json}.spend.json"
pass "released R1 plus a new-head receipted R2 settles independently"
# Recovery can restore a paid cycle's state while a newer reservation's spend
# survives, even though that reservation crashed before authority capture.
rem_spend="${rem_state%.json}.spend.json"
cp "$rem_spend" "$tmp/rem-spend-before-rollback.json"
for newer_spend in '{"charged":2,"exempt":0}' '{"charged":0,"exempt":2}'; do
    jq -n --argjson spend "$newer_spend" '{"run-remediation":$spend}' >"$rem_spend"
    CAPTURE_CLEAN=1 expect_refused "old paid state cannot hide newer unretained sidecar spend" "spend exceeds its matching live state" rem_transition
    cmp -s "$rem_dir/run.json" "$tmp/rem-receipted.json" || fail "newer spend refusal changed the record"
done
pass "restored older receipted state refuses higher sidecar spend without newer retained authority"
for malformed_spend in 'null' '{}' '[]' '{"charged":1}' '{"charged":null,"exempt":0}' \
    '{"charged":"1","exempt":0}' '{"charged":-1,"exempt":0}' '{"charged":0.5,"exempt":0}' \
    '{"charged":0,"exempt":null}' '{"charged":0,"exempt":"1"}' \
    '{"charged":0,"exempt":-1}' '{"charged":0,"exempt":0.5}'; do
    jq -n --argjson spend "$malformed_spend" '{"run-remediation":$spend}' >"$rem_spend"
    CAPTURE_CLEAN=1 expect_refused "present run spend requires both nonnegative integer counters" "invalid current-run spend counters" rem_transition
    cmp -s "$rem_dir/run.json" "$tmp/rem-receipted.json" || fail "malformed spend refusal changed the record"
done
printf '{broken\n' >"$rem_spend"
CAPTURE_CLEAN=1 expect_refused "malformed sidecar is not missing evidence" "integration-remediation-unsettled" rem_transition
rm "$rem_spend"
mkdir "$rem_spend"
CAPTURE_CLEAN=1 expect_refused "unreadable sidecar is not missing evidence" "integration-remediation-unsettled" rem_transition
rmdir "$rem_spend"
cmp -s "$rem_dir/run.json" "$tmp/rem-receipted.json" || fail "unreadable spend refusal changed the record"
# Equal totals with a different charged/exempt split are valid after CI
# reclassification. A lower total also does not contradict the paid state.
for settled_spend in '{"charged":0,"exempt":1}' '{"charged":0,"exempt":0}'; do
    jq -n --argjson spend "$settled_spend" '{"run-remediation":$spend}' >"$rem_spend"
    CAPTURE_CLEAN=1 rem_transition >/dev/null
    cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
done
cp "$tmp/rem-spend-before-rollback.json" "$rem_spend"
pass "spend validation fails closed while accepting equal reclassified and lower cycle totals"
jq '.phase="reserved" | .charged_cycles=2 | .attempt=1 | .trigger_comment_id=null |
  .first_trigger_comment_id=null | .requested_at=null | .reserved_at="2026-10-01T00:08:00Z"' \
    "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:08:30Z >/dev/null
cp "$rem_state" "$tmp/rem-new-reserve-state.json"
cp "$rem_dir/run.json" "$tmp/rem-new-reserve-record.json"
cp "$tmp/rem-old-terminal.json" "$rem_dir/codex-cloud-review.json"
rm "$rem_state"
CAPTURE_CLEAN=1 expect_refused "lost newer retained reservation cannot hide behind older settled copy" "integration-receipt-required" rem_transition
cmp -s "$rem_dir/run.json" "$tmp/rem-new-reserve-record.json" || fail "lost reservation refusal changed the record"
cp "$tmp/rem-new-reserve-state.json" "$rem_state"
rm "$rem_dir/codex-cloud-review.json"
pass "record-only reservation inventory refuses a lost second cycle even with a settled first-cycle copy"
CAPTURE_CLEAN=1 expect_refused "old receipted terminal snapshot cannot select a prior frontier" "not a supported canonical live state location" \
    rem_transition --finder-state "codex-cloud=$tmp/rem-old-terminal.json"
CAPTURE_CLEAN=1 expect_refused "new retained cycle remains pending after earlier receipt" "integration-receipt-required" rem_transition
cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
cp "$tmp/rem-old-terminal.json" "$rem_state"
pass "stale terminal receipted snapshot cannot bypass a newer retained reservation"
# A custom finder outside integrate-codex is included in the live-state scan.
custom_rem_state="$repo/.git/integrate-custom-reviewer/example/repo/493.json"
mkdir -p "$(dirname "$custom_rem_state")"
jq '.finder.slug="custom-reviewer"' "$tmp/rem-reserve-state.json" >"$custom_rem_state"
rem_write integration-review-capture --state "$custom_rem_state" --authority-kind reserve --at 2026-10-01T00:08:30Z >/dev/null
CAPTURE_CLEAN=1 expect_refused "custom finder reservation cannot be ignored" "integration-receipt-required" rem_transition
cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
rm "$custom_rem_state"
pass "every PR-side finder slug is checked, including a custom finder"
# The bound lane is a real linked worktree. Its local Git dir differs from
# the shared driver/broker directory, while the owner may also keep run state.
git -C "$repo" checkout -q main
git -C "$repo" worktree add -q "$tmp/rem-bound-lane" "$integration_branch"
rem_lane_git="$(git -C "$tmp/rem-bound-lane" rev-parse --path-format=absolute --git-dir)"
[ "$rem_lane_git" != "$repo/.git" ] || fail "remediation fixture is not a linked worktree"
mv "$rem_state" "$tmp/rem-common-backup.json"
for location in record common; do
    case "$location" in
    record) rem_candidate="$rem_dir/codex-cloud-review.json" ;;
    common) rem_candidate="$rem_state" ;;
    esac
    cp "$tmp/rem-reserved.json" "$rem_dir/run.json"
    cp "$tmp/rem-old-terminal.json" "$rem_candidate"
    CAPTURE_CLEAN=1 expect_refused "$location retained reservation refuses before receipt" "integration-receipt-required" rem_transition
    cp "$tmp/rem-no-reservation.json" "$rem_dir/run.json"
    cp "$tmp/rem-reserve-state.json" "$rem_candidate"
    CAPTURE_CLEAN=1 expect_refused "$location uncaptured reservation is not absence" "live reservation has no retained reserve authority" rem_transition
    cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
    cp "$tmp/rem-old-terminal.json" "$rem_candidate"
    CAPTURE_CLEAN=1 rem_transition --finder-state "codex-cloud=$rem_candidate" >/dev/null
    cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
    rm "$rem_candidate"
    pass "$location state is found for a linked lane: retained and uncaptured refuse, receipted passes"
done
# Naming the settled owner-record candidate cannot hide a newer common state.
cp "$tmp/rem-old-terminal.json" "$rem_dir/codex-cloud-review.json"
jq '.phase="reserved" | .charged_cycles=2 | .trigger_comment_id=null |
  .reserved_at="2026-10-01T00:35:00Z"' "$tmp/rem-reserve-state.json" >"$rem_state"
CAPTURE_CLEAN=1 expect_refused "settled record state cannot hide unsettled common state" "uncaptured reservation" \
    rem_transition --finder-state "codex-cloud=$rem_dir/codex-cloud-review.json"
rm "$rem_state"
# An unreadable/invalid candidate never becomes authenticated absence just
# because a different supported location has a valid settled copy.
rem_local_state="$rem_lane_git/integrate-codex/example/repo/493.json"
mkdir -p "$(dirname "$rem_local_state")"
printf '{broken\n' >"$rem_local_state"
CAPTURE_CLEAN=1 expect_refused "malformed local state refuses beside settled record state" "integration-remediation-unsettled" rem_transition
rm "$rem_local_state"
# Explicit --finder codex-cloud uses the named directory. Both common and
# linked-worktree locations remain candidates alongside the legacy directory.
cp "$tmp/rem-old-terminal.json" "$rem_state"
for named_git_dir in "$repo/.git" "$rem_lane_git"; do
    named_rem_state="$named_git_dir/integrate-codex-cloud/example/repo/493.json"
    mkdir -p "$(dirname "$named_rem_state")"
    jq '.reserved_at="2026-10-01T00:35:00Z"' "$tmp/rem-reserve-state.json" >"$named_rem_state"
    CAPTURE_CLEAN=1 expect_refused "settled legacy state cannot hide uncaptured named Codex pending state" "uncaptured reservation" \
        rem_transition --finder-state "codex-cloud=$rem_state"
    cmp -s "$rem_dir/run.json" "$tmp/rem-receipted.json" || fail "named-state refusal changed the record"
    rm "$named_rem_state"
    printf '{"run-remediation":{"charged":1,"exempt":0}}\n' >"${named_rem_state%.json}.spend.json"
    CAPTURE_CLEAN=1 expect_refused "named Codex spend without state cannot be missed" "has run spend without live reservation state" rem_transition
    rm "${named_rem_state%.json}.spend.json"
done
rm "$rem_state" "$rem_dir/codex-cloud-review.json"
pass "both legacy and named Codex state and sidecars are scanned in common and lane Git directories"
pass "every existing candidate must settle; an asserted settled path never narrows the scan"
# Discover uncaptured custom finders beside a settled Codex candidate.
mv "$tmp/rem-common-backup.json" "$rem_state"
for location in record common; do
    slug="custom-$location"
    case "$location" in
    record) custom_candidate="$rem_dir/$slug-review.json" ;;
    common) custom_candidate="$repo/.git/integrate-$slug/example/repo/493.json" ;;
    esac
    mkdir -p "$(dirname "$custom_candidate")"
    jq --arg slug "$slug" '.finder.slug=$slug' "$tmp/rem-reserve-state.json" >"$custom_candidate"
    CAPTURE_CLEAN=1 expect_refused "$location custom finder discovery refuses uncaptured state" "live reservation has no retained reserve authority" rem_transition
    rm "$custom_candidate"
done
pass "finder discovery scans record and common directories as well as the linked lane Git directory"
# Common state from a different run is not this run's review history.
foreign_candidate="$repo/.git/integrate-foreign-common/example/repo/493.json"
mkdir -p "$(dirname "$foreign_candidate")"
jq '.run_id="another-run" | .finder.slug="foreign-common"' "$tmp/rem-reserve-state.json" >"$foreign_candidate"
CAPTURE_CLEAN=1 rem_transition >/dev/null
cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
pass "another run's common state is ignored when this run never reserved the finder"
foreign_spend="${foreign_candidate%.json}.spend.json"
printf '{"run-remediation":{"charged":1,"exempt":0}}\n' >"$foreign_spend"
CAPTURE_CLEAN=1 expect_refused "another run's common state cannot erase this run's spend" "retains authority or spend" rem_transition
rm "$foreign_candidate" "$foreign_spend"
pass "foreign common state refuses when this run holds finder spend"
# Discover charged spend even after a custom finder's record state was lost.
lost_spend="$rem_dir/lost-custom-review.spend.json"
printf '{"run-remediation":{"charged":1,"exempt":0}}\n' >"$lost_spend"
CAPTURE_CLEAN=1 expect_refused "record-only custom spend is not absence" "has run spend without live reservation state" rem_transition
rm "$lost_spend"
pass "record-directory spend-only custom finder discovery refuses lost charged state"
# An old same-run copy can coexist with a later, independently receipted cycle.
cp "$tmp/rem-old-terminal.json" "$rem_dir/codex-cloud-review.json"
resolve_fixture_policy "$rem_dir/policy.json" 2
rem_adjudication="$tmp/rem-cycle-one-adjudication.json"
jq -n --arg head "$integration_head" '{schema:2,run_id:"run-remediation",stage:"integration",round:1,
  reviewed_head:$head,adjudications:[]}' >"$rem_adjudication"
rem_write adjudicate --file "$rem_adjudication" >/dev/null
jq '.phase="reserved" | .charged_cycles=2 | .exempt_cycles=0 | .attempt=1 |
  .trigger_comment_id=null | .first_trigger_comment_id=null | .requested_at=null |
  .first_requested_at=null | .reserved_at="2026-10-01T00:23:00Z"' "$tmp/rem-old-terminal.json" >"$rem_state"
rem_write integration-review-capture --state "$rem_state" --authority-kind reserve --at 2026-10-01T00:23:30Z >/dev/null
jq '.phase="attached" | .trigger_comment_id="202"' "$rem_state" >"$rem_state.next"
mv "$rem_state.next" "$rem_state"
CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:25:00Z rem_write integration-review-capture \
    --state "$rem_state" --authority-kind attach --at 2026-10-01T00:25:30Z >/dev/null
rem_current_digest="$(jq -r '.interventions[-1].note' "$rem_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.snapshot' "$rem_dir/rulings/$rem_current_digest" >"$rem_state"
jq '.payload.integration_round=2 | .payload.codex_cycle.cycle=2 |
  .payload.codex_cycle.trigger_comment_id="202"' "$rem_pass" >"$tmp/rem-cycle-two-pass.json"
CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:25:00Z rem_write receipt \
    --pass "$tmp/rem-cycle-two-pass.json" --codex-state "$rem_state" --codex-repo-dir "$repo" >/dev/null
CAPTURE_CLEAN=1 CAPTURE_REACTION_AT=2026-10-01T00:25:00Z rem_transition \
    --finder-state "codex-cloud=$rem_dir/codex-cloud-review.json" >/dev/null
cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
cp "$tmp/rem-policy.json" "$rem_dir/policy.json"
cp "$tmp/rem-old-terminal.json" "$rem_state"
rm "$rem_dir/codex-cloud-review.json"
pass "older same-run settled record copy and current settled common copy both pass"
# A paid cycle on A stays paid when after-ci sees head B before a new reserve.
# Patch only the test process boundary and assert check is never invoked.
rem_no_check_hook="$tmp/rem-checker-forbidden.cjs"
cat >"$rem_no_check_hook" <<'JS'
const cp = require('node:child_process')
const fs = require('node:fs')
const original = cp.execFileSync
cp.execFileSync = function (command, args, ...rest) {
  if (command === 'bash' && args?.[0]?.endsWith('/check-codex-cloud-review.sh') && args[1] === 'check') {
    fs.appendFileSync(process.env.REMEDIATION_CHECKER_CALL_LOG, 'check\n')
    throw new Error('receipted cycle must not invoke the checker')
  }
  return original.call(this, command, args, ...rest)
}
require('node:module').syncBuiltinESMExports()
JS
rem_moved_head="$(git -C "$repo" commit-tree "$integration_head^{tree}" -p "$integration_head" -m 'head moved before after-ci reservation')"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$rem_moved_head" "$integration_head"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$rem_moved_head" CAPTURE_BASE="$capture_base" \
    REMEDIATION_CHECKER_CALL_LOG="$tmp/rem-head-move-checks.log" NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--require=$rem_no_check_hook" \
    RUN_RECORD_OWNER_TOKEN="$(token_for s-remediation)" node "$capture_writer" transition \
    --slate s-remediation --session alice --run-id run-remediation --stage implement --exit remediating --at 2026-10-01T00:40:00Z) >/dev/null
[ ! -e "$tmp/rem-head-move-checks.log" ] || fail "receipted head A was re-polled after head B moved"
cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$integration_head" "$rem_moved_head"
pass "receipted cycle on head A permits head B remediation without invoking the checker"
git -C "$repo" worktree remove "$tmp/rem-bound-lane"
git -C "$repo" checkout -q "$integration_branch"

# Caller cwd has no checker state. Only the bound lane's worktree is
# authoritative; a cross-worktree conductor must still see its pending review.
git -C "$repo" worktree add -q -b rem-conductor "$tmp/rem-conductor" "$integration_head"
rem_token="$(token_for s-remediation)"
cp "$tmp/rem-new-reserve-record.json" "$rem_dir/run.json"
expect_refused "cross-worktree caller cannot escape a retained cycle debt" "integration-receipt-required" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" transition --slate s-remediation --session alice --run-id run-remediation --stage implement --exit remediating --at 2026-10-01T00:40:00Z' _ \
    "$tmp/rem-conductor" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$rem_token" "$capture_writer"
cp "$tmp/rem-receipted.json" "$rem_dir/run.json"
pass "cross-worktree transition preserves the record-only reservation check"
rem_write lock release >/dev/null
rm "$rem_state" "${rem_state%.json}.spend.json"

# #1940: an advisory finder whose terminal cycle ended in quota exhaustion
# (checker exit 15, quota_exhausted_at set) discharges remediation debt once its
# integrator pass is receipted, while unreceipted/non-terminal cycles and any
# gating (codex-cloud) quota exhaustion still refuse with integration-receipt-required.
new_run run-quota-remediation
write_plan s-quota-remediation 1940:run-quota-remediation
acquire s-quota-remediation alice --issues 1940
quota_dir="$state/runs/run-quota-remediation"
quota_branch="fixture-run-quota-remediation"
git -C "$repo" branch "$quota_branch" "$integration_head"
git -C "$repo" worktree add -q "$tmp/quota-lane" "$quota_branch"
printf '{"branch":"%s"}\n' "$quota_branch" >"$quota_dir/branch.json"
resolve_fixture_policy "$quota_dir/policy.json" 1 after-ci optional-codex
cp "$quota_dir/policy.json" "$tmp/quota-advisory-policy.json"
resolve_fixture_policy "$tmp/quota-gating-policy.json" 1 after-ci
cat >"$tmp/quota-foreign-overrides.json" <<'JSON'
{"run_id":"run-other","instruction":"override codex-cloud advisory for run-other","finders":[{"id":"codex-cloud","gates":false,"budget":1}]}
JSON
cat >"$tmp/quota-matching-overrides.json" <<'JSON'
{"run_id":"run-quota-remediation","instruction":"override codex-cloud advisory for run-quota-remediation","finders":[{"id":"codex-cloud","gates":false,"budget":1}]}
JSON
sed -E 's/^[[:space:]]*integration[[:space:]]*=[[:space:]]*[0-9]+/integration = 1/;s/^[[:space:]]*review_trigger[[:space:]]*=[[:space:]]*"after-ci"/review_trigger = "after-ci"/' \
    "$asset_dir/../../../../../.devflow.toml" | fixture_integration_finders 'finders = ["codex-cloud"]' >"$tmp/quota-override-base.toml"
node "$asset_dir/devflow-policy.mjs" resolve --policy "$tmp/quota-override-base.toml" --registry "$asset_dir/../../../../../agent-registry.json" \
    --taskfile-dir "$source_root" --finder-overrides "$tmp/quota-foreign-overrides.json" --run-id run-other --json >"$tmp/quota-foreign-policy.json"
node "$asset_dir/devflow-policy.mjs" resolve --policy "$tmp/quota-override-base.toml" --registry "$asset_dir/../../../../../agent-registry.json" \
    --taskfile-dir "$source_root" --finder-overrides "$tmp/quota-matching-overrides.json" --run-id run-quota-remediation --json >"$tmp/quota-matching-policy.json"
quota_write() {
    (cd "$tmp/quota-lane" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
        RUN_RECORD_OWNER_TOKEN="$(token_for s-quota-remediation)" node "$capture_writer" "$@" \
        --slate s-quota-remediation --session alice --run-id run-quota-remediation)
}
for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
    bound=()
    [ "${step%%:*}" != security ] || bound=(advance_bound run-quota-remediation challenge)
    ${bound[@]+"${bound[@]}"} quota_write transition --stage "${step%%:*}" --exit "${step#*:}" --at 2026-10-01T00:05:00Z >/dev/null
done
quota_write bind-pr --number 493 --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:05:30Z >/dev/null
quota_transition() { quota_write transition --stage implement --exit remediating --at 2026-10-01T00:40:00Z "$@"; }
quota_state="$repo/.git/integrate-codex/example/repo/493.json"
mkdir -p "$(dirname "$quota_state")"
jq -n --arg head "$integration_head" --argjson finder "$capture_finder" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",trigger_comment_id:null,
  first_trigger_comment_id:null,charged_cycles:1,exempt_cycles:0,attempt:1,run_id:"run-quota-remediation",timeout_min:10,reserved_at:"2026-10-01T00:06:00Z",finder:$finder}' >"$quota_state"
quota_write integration-review-capture --state "$quota_state" --authority-kind reserve --at 2026-10-01T00:06:30Z >/dev/null
expect_refused "reserved advisory cycle refuses remediation before attach and receipt" "integration-receipt-required" quota_transition
jq '.phase="attached" | .trigger_comment_id="200"' "$quota_state" >"$quota_state.next"
mv "$quota_state.next" "$quota_state"
CAPTURE_QUOTA_REPLY=1 quota_write integration-review-capture --state "$quota_state" --authority-kind attach --at 2026-10-01T00:08:30Z >/dev/null
quota_attach_digest="$(jq -r '.interventions[-1].note' "$quota_dir/run.json" | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.snapshot' "$quota_dir/rulings/$quota_attach_digest" >"$quota_state"
jq -e '.quota_exhausted_at == "2026-10-01T00:08:00Z"' "$quota_state" >/dev/null ||
    fail "attach capture did not persist quota_exhausted_at from the real checker"
cp "$quota_dir/run.json" "$tmp/quota-unreceipted.json"
CAPTURE_QUOTA_REPLY=1 expect_refused "unreceipted advisory exit-15 cycle still refuses remediation" "integration-receipt-required" quota_transition
quota_pass="$tmp/quota-advisory-pass.json"
jq --arg head "$integration_head" '.run.run_id="run-quota-remediation" | .head=$head | .produced_at="2026-10-01T00:30:00Z" |
  .payload.settled_at="2026-10-01T00:30:00Z" | .payload.integration_round=1 | .payload.verdict="escalate" |
  .payload.codex_cycle={head:$head,cycle:1,charged:1,exempt:0,attempt:1,trigger_comment_id:"200",exit_code:15} |
  .payload.finder_cycles=[{finder:"codex-cloud",head:$head,cycle:1,charged:1,exempt:0,attempt:1,trigger_comment_id:"200",exit_code:15}]' \
    "$integration_pass" >"$quota_pass"
CAPTURE_QUOTA_REPLY=1 quota_write receipt --pass "$quota_pass" --codex-state "$quota_state" --codex-repo-dir "$tmp/quota-lane" >/dev/null
cp "$quota_dir/run.json" "$tmp/quota-receipted.json"
cp "$quota_state" "$tmp/quota-attached-state.json"
# Advisory exit-15 cycle must allow remediation once receipted (both override-free and matching run_id policies).
quota_transition >/dev/null
cp "$tmp/quota-receipted.json" "$quota_dir/run.json"
cp "$tmp/quota-matching-policy.json" "$quota_dir/policy.json"
quota_transition >/dev/null
# Gating, foreign, invalid, missing-policy, and cycle-2 variants must still refuse.
cp "$tmp/quota-receipted.json" "$quota_dir/run.json"
cp "$tmp/quota-gating-policy.json" "$quota_dir/policy.json"
expect_refused "gating codex-cloud exit-15 cycle still refuses remediation after receipt" "integration-receipt-required" quota_transition
cp "$tmp/quota-foreign-policy.json" "$quota_dir/policy.json"
expect_refused "foreign advisory policy fails closed on exit-15 remediation" "integration-receipt-required" quota_transition
expect_refused "foreign advisory policy refusal explains why every finder gated" "every finder was treated as gating because the run policy is foreign" quota_transition
printf '{"rounds":{"integration":1},"stages":{"integration":{"finders":["codex-cloud"]}}}\n' >"$quota_dir/policy.json"
expect_refused "invalid policy fails closed with reason on exit-15 remediation" "every finder was treated as gating because the run policy is invalid" quota_transition
rm -f "$quota_dir/policy.json"
expect_refused "missing policy fails closed with reason on exit-15 remediation" "every finder was treated as gating because the run policy is missing" quota_transition
cp "$tmp/quota-advisory-policy.json" "$quota_dir/policy.json"
jq '.charged_cycles=2 | .attempt=1 | .phase="reserved" | .trigger_comment_id=null | .first_trigger_comment_id=null | .requested_at=null | .reserved_at="2026-10-01T00:10:00Z" | del(.quota_exhausted_at, .quota_comment_id, .quota_reset_at)' "$tmp/quota-attached-state.json" >"$quota_state"
quota_write integration-review-capture --state "$quota_state" --authority-kind reserve --at 2026-10-01T00:10:30Z >/dev/null
expect_refused "unreceipted cycle-2 reservation after advisory exit-15 receipt still refuses remediation" "integration-receipt-required" quota_transition
cp "$tmp/quota-attached-state.json" "$quota_state"
quota_write lock release >/dev/null
git -C "$repo" worktree remove "$tmp/quota-lane"
git -C "$repo" branch -D "$quota_branch"
rm -f "$quota_state" "${quota_state%.json}.spend.json"
pass "receipted quota-exhausted advisory cycle permits remediation while gating, foreign, invalid, missing-policy and cycle-2 variants refuse"

# reserved_at is the owner host's clock and the trigger's created_at is
# GitHub's. A host running fast by less than the checker's skew margin still
# attaches its own trigger; one beyond it, or a trigger an earlier cycle
# already consumed, refuses.
new_run run-clock-skew
write_plan s-clock-skew 41:run-clock-skew
acquire s-clock-skew alice --issues 41
skew_state="$tmp/skew-state.json"
jq -n --arg head "$integration_head" --argjson finder "$capture_finder" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",trigger_comment_id:null,
  charged_cycles:1,exempt_cycles:0,attempt:1,run_id:"run-clock-skew",timeout_min:10,reserved_at:"2026-10-01T00:07:20Z",finder:$finder}' >"$skew_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-clock-skew)" node "$capture_writer" integration-review-capture \
    --slate s-clock-skew --session alice --run-id run-clock-skew --state "$skew_state" --authority-kind reserve --at 2026-10-01T00:07:25Z) >/dev/null
jq '.phase="attached" | .trigger_comment_id="200"' "$skew_state" >"$skew_state.next"
mv "$skew_state.next" "$skew_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-clock-skew)" node "$capture_writer" integration-review-capture \
    --slate s-clock-skew --session alice --run-id run-clock-skew --state "$skew_state" --authority-kind attach --at 2026-10-01T00:08:00Z) >/dev/null ||
    fail "a host clock 20s ahead of GitHub refused its own post-reservation trigger"
skew_cycle2_state="$tmp/skew-cycle2-state.json"
jq '.phase="reserved" | .charged_cycles=2 | .trigger_comment_id=null | .requested_at=null | .reserved_at="2026-10-01T00:07:30Z"' "$skew_state" >"$skew_cycle2_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-clock-skew)" node "$capture_writer" integration-review-capture \
    --slate s-clock-skew --session alice --run-id run-clock-skew --state "$skew_cycle2_state" --authority-kind reserve --at 2026-10-01T00:08:30Z) >/dev/null
jq '.phase="attached" | .trigger_comment_id="200"' "$skew_cycle2_state" >"$skew_cycle2_state.next"
mv "$skew_cycle2_state.next" "$skew_cycle2_state"
expect_refused "skew allowance never re-attaches a trigger an earlier cycle consumed" "post-reservation owner request" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-clock-skew --session alice --run-id run-clock-skew --state "$7" --authority-kind attach --at 2026-10-01T00:09:00Z' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-clock-skew)" "$capture_writer" "$skew_cycle2_state"
new_run run-clock-skew-far
write_plan s-clock-skew-far 42:run-clock-skew-far
acquire s-clock-skew-far alice --issues 42
skew_far_state="$tmp/skew-far-state.json"
jq '.run_id="run-clock-skew-far" | .phase="reserved" | .trigger_comment_id=null | .requested_at=null | .reserved_at="2026-10-01T00:12:30Z"' "$skew_state" >"$skew_far_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-clock-skew-far)" node "$capture_writer" integration-review-capture \
    --slate s-clock-skew-far --session alice --run-id run-clock-skew-far --state "$skew_far_state" --authority-kind reserve --at 2026-10-01T00:12:35Z) >/dev/null
jq '.phase="attached" | .trigger_comment_id="200"' "$skew_far_state" >"$skew_far_state.next"
mv "$skew_far_state.next" "$skew_far_state"
expect_refused "a trigger beyond the skew margin before reservation refuses" "post-reservation owner request" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-clock-skew-far --session alice --run-id run-clock-skew-far --state "$7" --authority-kind attach --at 2026-10-01T00:13:00Z' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-clock-skew-far)" "$capture_writer" "$skew_far_state"
pass "attach capture tolerates bounded host clock skew without re-attaching a consumed or stale trigger"

# A requested-reviewer finder has no comment ID. Public owner capture derives
# its request time from an authenticated timeline event, keyed by the retained
# reviewer actor ID, and refuses a malformed owner event on replay.
new_run run-requested-reviewer
write_plan s-requested-reviewer 25:run-requested-reviewer
acquire s-requested-reviewer alice --issues 25
requested_transition() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" transition --slate s-requested-reviewer --session alice --run-id run-requested-reviewer "$@"); }
for transition in 'claim:kicked' 'implement:claimed' 'verify:implemented' 'challenge:verified' 'security:converged' 'integration:secure'; do
    bound=()
    [ "${transition%%:*}" != security ] || bound=(advance_bound run-requested-reviewer challenge)
    ${bound[@]+"${bound[@]}"} requested_transition --stage "${transition%%:*}" --exit "${transition#*:}" --at 2026-10-01T00:05:00Z >/dev/null
done
(cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" bind-pr \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --number 493 \
    --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:06:00Z) >/dev/null
requested_finder="$(jq -c '
  .finders[] | select(.slug == "copilot-cloud") | {
    slug, actor_id:(.trusted_actor_id|tostring), actor_login:.trusted_actor_login,
    trigger_mechanism:.collection.trigger.mechanism, trigger_body:.collection.trigger.body,
    reviewer_login:.collection.trigger.reviewer_login, surfaces:.collection.terminal_signals.surfaces,
    head_binding:.collection.terminal_signals.head_binding, verdict_mode:.collection.terminal_signals.verdict_mode,
    clean_verdict:.collection.terminal_signals.clean_verdict, actionable_pattern:.collection.terminal_signals.actionable_pattern,
    severity_marker:.collection.terminal_signals.severity_marker, metadata_line:.collection.terminal_signals.metadata_line,
    about_summary:.collection.terminal_signals.about_summary, heading:.collection.terminal_signals.heading,
    carrier_sentence:.collection.terminal_signals.carrier_sentence, success_reaction:.collection.terminal_signals.success_reaction,
    pending_reaction:.collection.terminal_signals.pending_reaction
  }' "$asset_dir/../../../../../agent-registry.json")"
requested_state="$tmp/requested-reviewer-state.json"
jq -n --arg head "$integration_head" --argjson finder "$requested_finder" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",trigger_comment_id:null,
  first_trigger_comment_id:null,charged_cycles:1,exempt_cycles:0,attempt:1,run_id:"run-requested-reviewer",timeout_min:10,reserved_at:"2026-10-01T00:06:00Z",finder:$finder}' >"$requested_state"
# Authenticate a real cycle-3 request with no receipted earlier finder cycles.
git -C "$repo" branch fixture-run-requested-reviewer HEAD
gap_repo="$tmp/finder-gap-repo"
cp -a "$repo" "$gap_repo"
gap_state="$tmp/finder-gap-state.json"
jq '.charged_cycles=3' "$requested_state" >"$gap_state"
(cd "$gap_repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:07:30Z CAPTURE_EPOCH=1790813250 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" integration-review-capture \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --state "$gap_state" --authority-kind reserve --at 2026-10-01T00:06:30Z) >/dev/null
(cd "$gap_repo" && PATH="$capture_bin:$PATH" CAPTURE_REQUESTED_REVIEWER=large CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" integration-review-capture \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --state "$gap_state" --authority-kind attach --at 2026-10-01T00:07:30Z) >/dev/null
resolve_fixture_policy "$gap_repo/.git/dev-flow-v2/runs/run-requested-reviewer/policy.json" 1 after-ci optional-codex-required-copilot
jq --arg head "$integration_head" '.run={run_id:"run-requested-reviewer",initiated_by:"human"} | .head=$head | .payload.integration_round=1 | .produced_at="2026-10-01T00:22:30Z" | .payload.settled_at="2026-10-01T00:22:30Z" | .payload.codex_cycle=null | .payload.finder_cycles=[{finder:"copilot-cloud",head:$head,cycle:3,charged:3,exempt:0,attempt:1,exit_code:0,accepted:{surface:"review",id:"903",reviewed_commit:$head}}]' "$integration_pass" >"$tmp/finder-gap-pass.json"
expect_refused "authenticated non-Codex finder ordinal gap" "integration-history-incomplete" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_REQUESTED_REVIEWER=1 CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" receipt --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --pass "$7"' _ \
    "$gap_repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-requested-reviewer)" "$capture_writer" "$tmp/finder-gap-pass.json"

(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:07:30Z CAPTURE_EPOCH=1790813250 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" integration-review-capture \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --state "$requested_state" --authority-kind reserve --at 2026-10-01T00:06:30Z) >/dev/null
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_REQUESTED_REVIEWER=large CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" integration-review-capture \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --state "$requested_state" --authority-kind attach --at 2026-10-01T00:07:30Z) >/dev/null
AUTH_COMMON="$repo/.git" AUTH_RUN=run-requested-reviewer AUTH_RECORD="$state/runs/run-requested-reviewer/run.json" node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const { retainedAuthorities } = await import(process.argv[1]);
  const record = JSON.parse(readFileSync(process.env.AUTH_RECORD));
  const attached = retainedAuthorities(record, { common: process.env.AUTH_COMMON, runId: process.env.AUTH_RUN })
    .find((entry) => entry.kind === "attach")?.authority.snapshot;
  if (!attached || attached.trigger_comment_id !== null || attached.requested_at !== "2026-10-01T00:07:00Z" ||
      attached.first_requested_at !== "2026-10-01T00:07:00Z" || attached.finder?.slug !== "copilot-cloud" ||
      attached.last_reviewed_verdict !== "clean" || attached.last_reviewed_head !== process.argv[2]) process.exit(1);
' "$asset_dir/lib/integrator-review-authority.mjs" "$integration_head" || fail "requested-reviewer capture did not retain a clean authenticated timeline request from a projected large page"
expect_refused "requested-reviewer capture rejects malformed owner evidence" "exactly one owner request" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_REQUESTED_REVIEWER=malformed-owner CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --state "$7" --authority-kind attach --at 2026-10-01T00:08:00Z' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-requested-reviewer)" "$capture_writer" "$requested_state"
expect_refused "requested-reviewer capture rejects matching owner requests on separate projected pages" "exactly one owner request" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_REQUESTED_REVIEWER=paginated-ambiguous CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --state "$7" --authority-kind attach --at 2026-10-01T00:08:00Z' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-requested-reviewer)" "$capture_writer" "$requested_state"
for requested_case in absent ambiguous wrong-reviewer; do
    expect_refused "requested-reviewer capture rejects $requested_case reviewer evidence" "exactly one owner request" \
        bash -c 'cd "$1" && PATH="$2" CAPTURE_REQUESTED_REVIEWER="$3" CAPTURE_CLEAN=1 CAPTURE_HEAD="$4" CAPTURE_BASE="$5" RUN_RECORD_OWNER_TOKEN="$6" node "$7" integration-review-capture --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --state "$8" --authority-kind attach --at 2026-10-01T00:08:00Z' _ \
        "$repo" "$capture_bin:$PATH" "$requested_case" "$integration_head" "$capture_base" "$(token_for s-requested-reviewer)" "$capture_writer" "$requested_state"
done
requested_parent_digest="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 attach sha256=")) | .note' "$state/runs/run-requested-reviewer/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
# Requested-reviewer observations are finder evidence, not a synthetic Codex
# comment cycle. Resolve the production optional-Codex form so a null Codex
# cycle remains legitimate while the completed Copilot cycle is schema-checked.
resolve_fixture_policy "$state/runs/run-requested-reviewer/policy.json" 1 after-ci optional-codex-required-copilot
jq -e '.rounds.integration == 1 and .stages.integration.finders == ["codex-cloud", "copilot-cloud"] and
  (.stages.integration.finder | sort_by(.id) == [{id:"codex-cloud",gates:false,budget:1},{id:"copilot-cloud",gates:true,budget:1}])' \
    "$state/runs/run-requested-reviewer/policy.json" >/dev/null ||
    fail "production policy reader did not preserve optional Codex plus required Copilot"
requested_pass="$tmp/integration-r1-requested-reviewer.json"
jq --arg head "$integration_head" '
  .run = {run_id:"run-requested-reviewer",initiated_by:"human"} |
  .head = $head | .payload.integration_round = 1 |
  .produced_at = "2026-10-01T00:22:30Z" |
  .payload.settled_at = "2026-10-01T00:22:30Z" |
  .payload.codex_cycle = null |
  .payload.finder_cycles = [{finder:"copilot-cloud",head:$head,cycle:1,charged:1,exempt:0,attempt:1,exit_code:0,
    accepted:{surface:"review",id:"903",reviewed_commit:$head}}]
' "$integration_pass" >"$requested_pass"
printf '[]\n' >"$tmp/requested-reviewer-known-ids.json"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_REQUESTED_REVIEWER=1 CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" node "$fixture_support/assets/validate-result-schemas.mjs" integrator "$requested_pass" --receipt --run-id run-requested-reviewer --initiated-by human --known-ids "$tmp/requested-reviewer-known-ids.json" --integrator-record "$state/runs/run-requested-reviewer/run.json") >/dev/null ||
    fail "strict receipt validation rejected the real-registry requested-reviewer owner capture"
validate_requested_receipt() {
    (cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_REQUESTED_REVIEWER=1 CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" node "$fixture_support/assets/validate-result-schemas.mjs" integrator "$1" --receipt --run-id run-requested-reviewer --initiated-by human --known-ids "$tmp/requested-reviewer-known-ids.json" --integrator-record "$state/runs/run-requested-reviewer/run.json")
}
for mutation in fabricated-accepted missing-required duplicate-finder stale-head stale-counters; do
    case "$mutation" in
    fabricated-accepted) jq '.payload.finder_cycles[0].accepted.id = "999999999"' "$requested_pass" ;;
    missing-required) jq '.payload.finder_cycles = []' "$requested_pass" ;;
    duplicate-finder) jq '.payload.finder_cycles += [.payload.finder_cycles[0]]' "$requested_pass" ;;
    stale-head) jq '.payload.finder_cycles[0].head = ("f" * 40)' "$requested_pass" ;;
    stale-counters) jq '.payload.finder_cycles[0].cycle = 2 | .payload.finder_cycles[0].charged = 2' "$requested_pass" ;;
    esac >"$tmp/requested-reviewer-$mutation.json"
    if validate_requested_receipt "$tmp/requested-reviewer-$mutation.json" >"$tmp/requested-reviewer-$mutation.out" 2>&1; then
        fail "strict receipt validation admitted $mutation Copilot evidence"
    fi
done
# Close a separate, valid run before receipt so the guard reaches receipt lookup.
unreceipted_repo="$tmp/cross-unreceipted-repo"
cp -a "$repo" "$unreceipted_repo"
(cd "$unreceipted_repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" close \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer \
    --outcome capped --exit 'fixture ended without receipt' --at 2026-10-01T01:00:00Z) >/dev/null
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_REQUESTED_REVIEWER=1 CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" receipt --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --pass "$requested_pass") >/dev/null ||
    fail "public writer rejected the real-registry required-Copilot receipt"
pass "required Copilot authenticates through strict validation and the public writer while Codex is optional; fabricated, omitted, duplicate, stale-head, and stale-counter evidence refuse"

# Create a valid terminal record whose latest PR binding names a different PR.
binding_repo="$tmp/cross-other-binding-repo"
cp -a "$repo" "$binding_repo"
(cd "$binding_repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" bind-pr \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer \
    --number 494 --url https://github.com/example/repo/pull/494 --at 2026-10-01T00:59:00Z) >/dev/null
(cd "$binding_repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" close \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer \
    --outcome capped --exit 'fixture ended on another PR' --at 2026-10-01T01:00:00Z) >/dev/null

# A terminal prior owner run can authorize catch-up in a follow-up run.
cross_repo="$tmp/cross-run-repo"
cp -a "$repo" "$cross_repo"
cp "$cross_repo/.git/dev-flow-v2/runs/run-requested-reviewer/run.json" "$tmp/cross-active.json"
(cd "$cross_repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" close \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer \
    --outcome capped --exit 'fixture ended' --at 2026-10-01T01:00:00Z) >/dev/null
cross_record="$cross_repo/.git/dev-flow-v2/runs/follow-up"
mkdir -p "$cross_record"
jq '.run_id="follow-up"' "$cross_repo/.git/dev-flow-v2/runs/run-requested-reviewer/run.json" >"$cross_record/run.json"
AUTH_COMMON="$cross_repo/.git" AUTH_RECORD="$cross_repo/.git/dev-flow-v2/runs/run-requested-reviewer/run.json" \
    AUTHORITY_MODULE="$asset_dir/lib/integrator-review-authority.mjs" node --input-type=module - "$tmp/cross-state.json" <<'CROSS_STATE'
import { readFileSync, writeFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
const { retainedAuthorities } = await import(pathToFileURL(process.env.AUTHORITY_MODULE).href)
const record = JSON.parse(readFileSync(process.env.AUTH_RECORD))
const entries = retainedAuthorities(record, { common: process.env.AUTH_COMMON, runId: record.run_id })
writeFileSync(process.argv[2], JSON.stringify(entries.filter(e => e.kind === 'attach').at(-1).authority.snapshot))
CROSS_STATE
node "$asset_dir/lib/integrator-review-authority.mjs" require-catch-up-receipt "$cross_record" "$tmp/cross-state.json" "$integration_head" >/dev/null ||
    fail "terminal previous run should authorize catch-up without its token"
cross_old="$cross_repo/.git/dev-flow-v2/runs/run-requested-reviewer"
cp "$cross_old/run.json" "$tmp/cross-original.json"
# Keep the run and its binding valid while removing terminal checker evidence.
jq '.last_reviewed_verdict=null' "$tmp/cross-state.json" >"$tmp/cross-no-terminal.json"
expect_refused "cross-run checker has no terminal review" "previous run checker state has no terminal review to receipt" \
    node "$asset_dir/lib/integrator-review-authority.mjs" require-catch-up-receipt "$cross_record" "$tmp/cross-no-terminal.json" "$integration_head"
for cross_case in active forged mismatch other-binding missing unreceipted symlink wrong-run malformed; do
    cp "$tmp/cross-original.json" "$cross_old/run.json"
    case "$cross_case" in
    active)
        cp "$tmp/cross-active.json" "$cross_old/run.json"
        cross_reason='previous run is not terminal'
        ;;
    forged)
        jq '.outcome="abandoned"' "$tmp/cross-original.json" >"$cross_old/run.json"
        cross_reason='previous run record failed strict validation'
        ;;
    mismatch)
        jq '.pr_bindings[-1].number=494' "$tmp/cross-original.json" >"$cross_old/run.json"
        cross_reason='previous run record failed strict validation'
        ;;
    other-binding)
        mv "$cross_old" "$tmp/cross-receipted"
        cp -a "$binding_repo/.git/dev-flow-v2/runs/run-requested-reviewer" "$cross_old"
        cross_reason='previous run does not bind this PR'
        ;;
    missing)
        rm "$cross_old/run.json"
        cross_reason='ENOENT'
        ;;
    unreceipted)
        mv "$cross_old" "$tmp/cross-receipted"
        cp -a "$unreceipted_repo/.git/dev-flow-v2/runs/run-requested-reviewer" "$cross_old"
        cross_reason='integration-receipt-required:'
        ;;
    symlink)
        mv "$cross_old" "$tmp/cross-receipted"
        ln -s "$tmp/cross-receipted" "$cross_old"
        cross_reason='previous run directory is not canonical'
        ;;
    wrong-run)
        jq '.run_id="wrong-run"' "$tmp/cross-original.json" >"$cross_old/run.json"
        cross_reason='previous run id does not match checker state'
        ;;
    malformed)
        printf '{broken\n' >"$cross_old/run.json"
        cross_reason='previous run record failed strict validation'
        ;;
    esac
    cross_out="$(node "$asset_dir/lib/integrator-review-authority.mjs" require-catch-up-receipt "$cross_record" "$tmp/cross-state.json" "$integration_head" 2>&1)" &&
        fail "cross-run catch-up accepted $cross_case evidence"
    grep -qF "$cross_reason" <<<"$cross_out" || fail "$cross_case refused for the wrong reason: $cross_out"
    case "$cross_case" in
    unreceipted | other-binding)
        rm -rf "$cross_old"
        mv "$tmp/cross-receipted" "$cross_old"
        ;;
    symlink)
        rm "$cross_old"
        mv "$tmp/cross-receipted" "$cross_old"
        ;;
    esac
done
cp "$tmp/cross-original.json" "$cross_old/run.json"

# The explicit non-Codex per-PR budget is spent by the admitted head-A
# receipt. A later head-B receipt must omit that finder instead of fabricating
# a current cycle. Exercise both admission boundaries and invalid spend.
# Node subprocess stdin uses a socket on Linux, where opening /dev/stdin can
# fail ENXIO. Exercise that failure on every host while retaining the actual
# validator; its input must instead be a readable regular snapshot, cleaned up
# after successful and rejected envelope validation alike.
spend_preload="$tmp/spend-regular-input.cjs"
cat >"$spend_preload" <<'JS'
const fs = require('node:fs')
if (process.argv[1]?.endsWith('/validate-result-schemas.mjs') && process.argv[2] === 'envelope') {
  const input = process.argv[3]
  if (input === '/dev/stdin') {
    const error = new Error('ENXIO: cannot open subprocess stdin socket')
    error.code = 'ENXIO'
    throw error
  }
  if (!fs.statSync(input).isFile()) throw new Error('retained envelope validation requires a regular input file')
  fs.appendFileSync(process.env.SPEND_INPUT_LOG, `${input}\n`)
}
JS
spend_node_options="${NODE_OPTIONS:-}"
export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--require=$spend_preload"
export SPEND_INPUT_LOG="$tmp/spend-validator-inputs.log"
spent_record="$state/runs/run-requested-reviewer/run.json"
spent_prior="$state/runs/run-requested-reviewer/passes/integration-r1-integrator.json"
cp "$spent_record" "$tmp/spent-record-original.json"
cp "$spent_prior" "$tmp/spent-prior-original.json"
spent_head="$(printf 'test: next reviewed head\n' | git -C "$repo" commit-tree "${integration_head}^{tree}" -p "$integration_head")"
jq --arg head "$spent_head" '.head=$head | .payload.integration_round=2 | .payload.finder_cycles=[]' \
    "$requested_pass" >"$tmp/spent-next-head.json"
for mutation in unreceipted wrong-run same-head malformed; do
    cp "$tmp/spent-record-original.json" "$spent_record"
    cp "$tmp/spent-prior-original.json" "$spent_prior"
    case "$mutation" in
    unreceipted) jq '.receipts=[]' "$tmp/spent-record-original.json" >"$spent_record" ;;
    wrong-run) jq '.run.run_id="foreign-run"' "$tmp/spent-prior-original.json" >"$spent_prior" ;;
    same-head) jq --arg head "$spent_head" '.head=$head | .payload.finder_cycles[0].head=$head | .payload.finder_cycles[0].accepted.reviewed_commit=$head' "$tmp/spent-prior-original.json" >"$spent_prior" ;;
    malformed) jq '.payload.finder_cycles[0].cycle="1"' "$tmp/spent-prior-original.json" >"$spent_prior" ;;
    esac
    if validate_requested_receipt "$tmp/spent-next-head.json" >"$tmp/spent-$mutation.out" 2>&1; then
        fail "invalid $mutation prior spend waived a required finder"
    fi
done
cp "$tmp/spent-record-original.json" "$spent_record"
cp "$tmp/spent-prior-original.json" "$spent_prior"
validate_requested_receipt "$tmp/spent-next-head.json" >/dev/null ||
    fail "authenticated prior-head spend did not waive an explicitly exhausted non-Codex finder"
jq -n --arg head "$integration_head" '{schema:2,run_id:"run-requested-reviewer",stage:"integration",round:1,reviewed_head:$head,adjudications:[]}' >"$tmp/spent-adjudication.json"
(cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" adjudicate --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --file "$tmp/spent-adjudication.json") >/dev/null
git -C "$repo" update-ref refs/heads/fixture-run-requested-reviewer "$spent_head" "$integration_head"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$spent_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" receipt --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --pass "$tmp/spent-next-head.json") >/dev/null ||
    fail "public writer rejected head B after the admitted head-A finder budget was spent"
[ -s "$SPEND_INPUT_LOG" ] || fail "prior spend never reached real envelope validation"
while IFS= read -r spent_input; do
    [ ! -e "$spent_input" ] || fail "retained envelope validation left its temporary snapshot behind"
done <"$SPEND_INPUT_LOG"
if [ -n "$spend_node_options" ]; then export NODE_OPTIONS="$spend_node_options"; else unset NODE_OPTIONS; fi
unset SPEND_INPUT_LOG
pass "explicit non-Codex budget spent on head A admits omitted finder on head B; unreceipted, wrong-run, same-head and malformed spend refuse"

# A custom clean-sentence finder uses the canonical non-thread settlement
# path. Its current settlement is recorded after immutable attachment capture.
# Change only the hermetic trusted-registry fixture, never repository policy.
jq '(.finders[] | select(.slug == "codex-cloud") | .collection) as $collection |
    (.finders[] | select(.slug == "copilot-cloud") | .collection) = $collection' \
    "$asset_dir/../../../../../agent-registry.json" | base64 >"$capture_bin/custom-registry.b64"
custom_finder="$(jq -cn --argjson codex "$capture_finder" --argjson requested "$requested_finder" \
    '$codex + {slug:$requested.slug,actor_id:$requested.actor_id,actor_login:$requested.actor_login}')"
new_run run-custom-settlement
write_plan s-custom-settlement 27:run-custom-settlement
acquire s-custom-settlement alice --issues 27
custom_writer() {
    (cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-custom-settlement)" node "$capture_writer" "$@" --slate s-custom-settlement --session alice --run-id run-custom-settlement)
}
for transition in 'claim:kicked' 'implement:claimed' 'verify:implemented' 'challenge:verified' 'security:converged' 'integration:secure'; do
    bound=()
    [ "${transition%%:*}" != security ] || bound=(advance_bound run-custom-settlement challenge)
    ${bound[@]+"${bound[@]}"} custom_writer transition --stage "${transition%%:*}" --exit "${transition#*:}" --at 2026-10-01T00:05:00Z >/dev/null
done
custom_writer bind-pr --number 493 --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:06:00Z >/dev/null
custom_record="$state/runs/run-custom-settlement/run.json"
resolve_fixture_policy "$state/runs/run-custom-settlement/policy.json" 1 after-ci optional-codex-required-copilot
git -C "$repo" branch fixture-run-custom-settlement "$integration_head"
custom_state="$repo/.git/integrate-copilot-cloud/example/repo/493.json"
mkdir -p "$(dirname "$custom_state")"
jq -n --arg head "$integration_head" --argjson finder "$custom_finder" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",trigger_comment_id:null,
  charged_cycles:1,exempt_cycles:0,attempt:1,run_id:"run-custom-settlement",timeout_min:10,reserved_at:"2026-10-01T00:06:00Z",finder:$finder}' >"$custom_state"
custom_writer integration-review-capture --state "$custom_state" --authority-kind reserve --at 2026-10-01T00:06:30Z >/dev/null
jq '.phase="attached" | .trigger_comment_id="200"' "$custom_state" >"$tmp/custom-attached.json"
custom_writer integration-review-capture --state "$tmp/custom-attached.json" --authority-kind attach --at 2026-10-01T00:22:30Z >/dev/null
node --input-type=module - "$asset_dir/lib/integrator-review-authority.mjs" "$custom_record" "$repo/.git" <<'NODE' >"$custom_state"
import { readFileSync } from 'node:fs'
const { retainedAuthorities } = await import(process.argv[2])
const record = JSON.parse(readFileSync(process.argv[3]))
const state = retainedAuthorities(record, { common: process.argv[4], runId: record.run_id }).at(-1).authority.snapshot
if (state.settled?.length || state.last_reviewed_verdict !== 'findings') process.exit(1)
console.log(JSON.stringify(state))
NODE
custom_initial_exit=0
custom_initial="$(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" bash "$fixture_integrate/assets/check-codex-cloud-review.sh" check --state "$custom_state" --run-id run-custom-settlement --repo-dir "$repo" --read-only)" || custom_initial_exit=$?
[ "$custom_initial_exit" -eq 10 ] || fail "custom finder fixture did not report findings: $custom_initial"
jq --arg head "$integration_head" --argjson checked "$custom_initial" '
  .run.run_id="run-custom-settlement" | .payload.verdict="findings" |
  .payload.finder_cycles=[{finder:"copilot-cloud",head:$head,cycle:1,charged:1,exempt:0,attempt:1,trigger_comment_id:"200",exit_code:10,accepted:$checked.accepted}] |
  .payload.findings=[{id:"integration-r1-copilot-cloud-1",source_id:"902",body:("**P2** custom finding\n\n**Reviewed commit:** `" + $head + "`")}] |
  del(.payload.applied_dispositions)
' "$requested_pass" >"$tmp/custom-findings.json"
custom_writer receipt --pass "$tmp/custom-findings.json" >/dev/null
jq -n --arg head "$integration_head" '{schema:2,run_id:"run-custom-settlement",stage:"integration",round:1,reviewed_head:$head,
  adjudications:[{finding_id:"integration-r1-copilot-cloud-1",reviewer_priority:null,adjudicated_priority:"P2",disposition:"decline",reason:"fixture verifies independent adjudication",evidence:"exact live finding body retained",override:null}]}' >"$tmp/custom-adjudication.json"
custom_writer adjudicate --file "$tmp/custom-adjudication.json" >/dev/null
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" bash "$fixture_integrate/assets/check-codex-cloud-review.sh" settle \
    --state "$custom_state" --actor-id 175728472 --surface comment --id 902 --disposition declined --note 'fixture adjudication' --repo-dir "$repo") >/dev/null
custom_checked="$(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" bash "$fixture_integrate/assets/check-codex-cloud-review.sh" check --state "$custom_state" --run-id run-custom-settlement --repo-dir "$repo" --read-only)"
jq --argjson checked "$custom_checked" '.payload.integration_round=2 | .payload.verdict="clean" |
    .payload.findings=[] | .payload.applied_dispositions=[] |
    .payload.finder_cycles[0].exit_code=0 | .payload.finder_cycles[0].accepted=$checked.accepted' \
    "$tmp/custom-findings.json" >"$tmp/custom-clean.json"
validate_custom_receipt() {
    (cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" node "$fixture_support/assets/validate-result-schemas.mjs" integrator "$tmp/custom-clean.json" --receipt --run-id run-custom-settlement --initiated-by human --known-ids "$tmp/requested-reviewer-known-ids.json" --integrator-record "$custom_record")
}
cp "$custom_record" "$tmp/custom-record-original.json"
cp "$custom_state" "$tmp/custom-state-original.json"
for mutation in forged wrong-actor altered-body unreceipted; do
    cp "$tmp/custom-record-original.json" "$custom_record"
    cp "$tmp/custom-state-original.json" "$custom_state"
    case "$mutation" in
    forged) jq '.settled[0].id=999' "$tmp/custom-state-original.json" >"$custom_state" ;;
    wrong-actor) export CAPTURE_CUSTOM_ACTOR=199175422 ;;
    altered-body) export CAPTURE_CUSTOM_SUFFIX=' changed' ;;
    unreceipted) jq '.receipts=[]' "$tmp/custom-record-original.json" >"$custom_record" ;;
    esac
    if validate_custom_receipt >"$tmp/custom-$mutation.out" 2>&1; then
        fail "$mutation custom-finder settlement was admitted"
    fi
    unset CAPTURE_CUSTOM_ACTOR CAPTURE_CUSTOM_SUFFIX
done
cp "$tmp/custom-record-original.json" "$custom_record"
cp "$tmp/custom-state-original.json" "$custom_state"
validate_custom_receipt >/dev/null || fail "genuine current custom-finder settlement was rejected"
custom_writer receipt --pass "$tmp/custom-clean.json" >/dev/null || fail "public writer rejected genuine custom-finder settlement"
pass "custom clean-sentence finder settlement survives immutable attachment; forged, wrong-actor, altered-body and unreceipted candidates refuse"

# #1783: Codex also replays a pre-settlement attach snapshot. Current
# candidates must come from the canonical file, never overwrite its controls.
export CAPTURE_CUSTOM_ACTOR=199175422
new_run run-codex-settlement
write_plan s-codex-settlement 43:run-codex-settlement
acquire s-codex-settlement alice --issues 43
codex_settlement_writer() {
    (cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-codex-settlement)" node "$capture_writer" "$@" --slate s-codex-settlement --session alice --run-id run-codex-settlement)
}
for transition in 'claim:kicked' 'implement:claimed' 'verify:implemented' 'challenge:verified' 'security:converged' 'integration:secure'; do
    bound=()
    [ "${transition%%:*}" != security ] || bound=(advance_bound run-codex-settlement challenge)
    ${bound[@]+"${bound[@]}"} codex_settlement_writer transition --stage "${transition%%:*}" --exit "${transition#*:}" --at 2026-10-01T00:05:00Z >/dev/null
done
codex_settlement_writer bind-pr --number 493 --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:06:00Z >/dev/null
codex_settlement_record="$state/runs/run-codex-settlement/run.json"
resolve_fixture_policy "$state/runs/run-codex-settlement/policy.json" 1
git -C "$repo" branch fixture-run-codex-settlement "$integration_head"
codex_settlement_state="$repo/.git/integrate-codex/example/repo/493.json"
mkdir -p "$(dirname "$codex_settlement_state")"
jq -n --arg head "$integration_head" --argjson finder "$capture_finder" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",trigger_comment_id:null,
  charged_cycles:1,exempt_cycles:0,attempt:1,run_id:"run-codex-settlement",timeout_min:10,reserved_at:"2026-10-01T00:06:00Z",finder:$finder}' >"$codex_settlement_state"
codex_settlement_writer integration-review-capture --state "$codex_settlement_state" --authority-kind reserve --at 2026-10-01T00:06:30Z >/dev/null
jq '.phase="attached" | .trigger_comment_id="200"' "$codex_settlement_state" >"$tmp/codex_settlement-attached.json"
codex_settlement_writer integration-review-capture --state "$tmp/codex_settlement-attached.json" --authority-kind attach --at 2026-10-01T00:22:30Z >/dev/null
node --input-type=module - "$asset_dir/lib/integrator-review-authority.mjs" "$codex_settlement_record" "$repo/.git" <<'NODE' >"$codex_settlement_state"
import { readFileSync } from 'node:fs'
const { retainedAuthorities } = await import(process.argv[2])
const record = JSON.parse(readFileSync(process.argv[3]))
const state = retainedAuthorities(record, { common: process.argv[4], runId: record.run_id }).at(-1).authority.snapshot
if (state.settled?.length || state.last_reviewed_verdict !== 'findings') process.exit(1)
console.log(JSON.stringify(state))
NODE
cp "$codex_settlement_state" "$tmp/codex-before-settlement.json"
codex_settlement_initial_exit=0
codex_settlement_initial="$(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" bash "$fixture_integrate/assets/check-codex-cloud-review.sh" check --state "$codex_settlement_state" --run-id run-codex-settlement --repo-dir "$repo" --read-only)" || codex_settlement_initial_exit=$?
[ "$codex_settlement_initial_exit" -eq 10 ] || fail "codex_settlement finder fixture did not report findings: $codex_settlement_initial"
jq --arg head "$integration_head" --argjson checked "$codex_settlement_initial" '
  .run.run_id="run-codex-settlement" | .payload.verdict="findings" |
  .payload.finder_cycles=[{finder:"codex-cloud",head:$head,cycle:1,charged:1,exempt:0,attempt:1,trigger_comment_id:"200",exit_code:10,accepted:$checked.accepted}] |
  .payload.findings=[{id:"integration-r1-codex-cloud-1",source_id:"902",body:("**P2** custom finding\n\n**Reviewed commit:** `" + $head + "`")}] |
  .payload.codex_cycle=(.payload.finder_cycles[0] | del(.finder)) | .payload.finder_cycles=[] |
  del(.payload.applied_dispositions)
' "$requested_pass" >"$tmp/codex_settlement-findings.json"
codex_settlement_writer receipt --pass "$tmp/codex_settlement-findings.json" --codex-state "$codex_settlement_state" --codex-repo-dir "$repo" >/dev/null
jq -n --arg head "$integration_head" '{schema:2,run_id:"run-codex-settlement",stage:"integration",round:1,reviewed_head:$head,
  adjudications:[{finding_id:"integration-r1-codex-cloud-1",reviewer_priority:null,adjudicated_priority:"P2",disposition:"decline",reason:"fixture verifies independent adjudication",evidence:"exact live finding body retained",override:null}]}' >"$tmp/codex_settlement-adjudication.json"
codex_settlement_writer adjudicate --file "$tmp/codex_settlement-adjudication.json" >/dev/null
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" bash "$fixture_integrate/assets/check-codex-cloud-review.sh" settle \
    --state "$codex_settlement_state" --actor-id 199175422 --surface comment --id 902 --disposition declined --note 'fixture adjudication' --repo-dir "$repo") >/dev/null
codex_settlement_checked="$(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" bash "$fixture_integrate/assets/check-codex-cloud-review.sh" check --state "$codex_settlement_state" --run-id run-codex-settlement --repo-dir "$repo" --read-only)"
jq --argjson checked "$codex_settlement_checked" '.payload.integration_round=2 | .payload.verdict="clean" |
    .payload.findings=[] | .payload.applied_dispositions=[] |
    .payload.codex_cycle.exit_code=0 | .payload.codex_cycle.accepted=$checked.accepted' \
    "$tmp/codex_settlement-findings.json" >"$tmp/codex_settlement-clean.json"
validate_codex_settlement_receipt() {
    (cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" node "$fixture_support/assets/validate-result-schemas.mjs" integrator "$tmp/codex_settlement-clean.json" --receipt --run-id run-codex-settlement --initiated-by human --known-ids "$tmp/requested-reviewer-known-ids.json" --integrator-record "$codex_settlement_record" --codex-state "$tmp/codex-before-settlement.json" --codex-repo-dir "$repo")
}
cp "$codex_settlement_record" "$tmp/codex_settlement-record-original.json"
cp "$codex_settlement_state" "$tmp/codex_settlement-state-original.json"
for mutation in forged wrong-actor altered-body unreceipted; do
    cp "$tmp/codex_settlement-record-original.json" "$codex_settlement_record"
    cp "$tmp/codex_settlement-state-original.json" "$codex_settlement_state"
    case "$mutation" in
    forged) jq '.settled[0].id=999' "$tmp/codex_settlement-state-original.json" >"$codex_settlement_state" ;;
    wrong-actor) export CAPTURE_CUSTOM_ACTOR=175728472 ;;
    altered-body) export CAPTURE_CUSTOM_SUFFIX=' changed' ;;
    unreceipted) jq '.receipts=[]' "$tmp/codex_settlement-record-original.json" >"$codex_settlement_record" ;;
    esac
    if validate_codex_settlement_receipt >"$tmp/codex_settlement-$mutation.out" 2>&1; then
        fail "$mutation codex_settlement-finder settlement was admitted"
    fi
    unset CAPTURE_CUSTOM_SUFFIX
    export CAPTURE_CUSTOM_ACTOR=199175422
done
cp "$tmp/codex_settlement-record-original.json" "$codex_settlement_record"
cp "$tmp/codex_settlement-state-original.json" "$codex_settlement_state"
validate_codex_settlement_receipt >/dev/null || fail "genuine current codex_settlement-finder settlement was rejected"
codex_settlement_writer receipt --pass "$tmp/codex_settlement-clean.json" --codex-state "$tmp/codex-before-settlement.json" --codex-repo-dir "$repo" >/dev/null || fail "public writer rejected genuine codex_settlement-finder settlement"
pass "codex_settlement clean-sentence finder settlement survives immutable attachment; forged, wrong-actor, altered-body and unreceipted candidates refuse"

# A later inline finding is first open and then answered on the same cycle.
# Replaying the old attachment must query the live replies, not freeze the
# original findings verdict. No caller-supplied reply data enters authority.
export CAPTURE_INLINE=1
inline_exit=0
inline_checked="$(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" bash "$fixture_integrate/assets/check-codex-cloud-review.sh" check --state "$codex_settlement_state" --run-id run-codex-settlement --repo-dir "$repo" --read-only)" || inline_exit=$?
[ "$inline_exit" -eq 10 ] || fail "unanswered live inline finding did not block: $inline_checked"
export CAPTURE_INLINE_REPLIED=1
inline_checked="$(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" bash "$fixture_integrate/assets/check-codex-cloud-review.sh" check --state "$codex_settlement_state" --run-id run-codex-settlement --repo-dir "$repo" --read-only)"
jq --argjson checked "$inline_checked" '.payload.codex_cycle.accepted=$checked.accepted' "$tmp/codex_settlement-clean.json" >"$tmp/codex-inline-clean.json"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CUSTOM=1 CAPTURE_CODEX_SETTLEMENT=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" node "$fixture_support/assets/validate-result-schemas.mjs" integrator "$tmp/codex-inline-clean.json" --receipt --run-id run-codex-settlement --initiated-by human --known-ids "$tmp/requested-reviewer-known-ids.json" --integrator-record "$codex_settlement_record" --codex-state "$tmp/codex-before-settlement.json" --codex-repo-dir "$repo") >/dev/null || fail 'trusted live replies were not replayed at receipt'
unset CAPTURE_INLINE CAPTURE_INLINE_REPLIED CAPTURE_CUSTOM_ACTOR
pass "Codex receipt replays trusted inline replies posted after attachment capture"

# An attachment captured while its parent was uniquely identifiable must replay
# as that same immutable request after a second finder shares its public
# coordinates. The selector is disambiguation only: it may not append another
# attachment or break the selected finder's later retry chain.
new_run run-selector-replay
write_plan s-selector-replay 26:run-selector-replay
acquire s-selector-replay alice --issues 26
selector_a_state="$tmp/selector-a-state.json"
jq -n --arg head "$integration_head" --argjson finder "$capture_finder" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",trigger_comment_id:null,
  charged_cycles:1,exempt_cycles:0,attempt:1,run_id:"run-selector-replay",timeout_min:10,reserved_at:"2026-10-01T00:06:00Z",finder:$finder}' >"$selector_a_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-selector-replay)" node "$capture_writer" integration-review-capture \
    --slate s-selector-replay --session alice --run-id run-selector-replay --state "$selector_a_state" --authority-kind reserve --at 2026-10-01T00:06:30Z) >/dev/null
selector_a_reserve="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 reserve sha256=")) | .note' "$state/runs/run-selector-replay/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.phase="attached" | .trigger_comment_id="200"' "$selector_a_state" >"$selector_a_state.next"
mv "$selector_a_state.next" "$selector_a_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-selector-replay)" node "$capture_writer" integration-review-capture \
    --slate s-selector-replay --session alice --run-id run-selector-replay --state "$selector_a_state" --authority-kind attach --at 2026-10-01T00:07:30Z) >/dev/null
selector_a_attach="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 attach sha256=")) | .note' "$state/runs/run-selector-replay/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
selector_b_state="$tmp/selector-b-state.json"
jq -n --arg head "$integration_head" --argjson finder "$requested_finder" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",trigger_comment_id:null,
  charged_cycles:1,exempt_cycles:0,attempt:1,run_id:"run-selector-replay",timeout_min:10,reserved_at:"2026-10-01T00:06:00Z",finder:$finder}' >"$selector_b_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:07:30Z CAPTURE_EPOCH=1790813250 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-selector-replay)" node "$capture_writer" integration-review-capture \
    --slate s-selector-replay --session alice --run-id run-selector-replay --state "$selector_b_state" --authority-kind reserve --at 2026-10-01T00:06:30Z) >/dev/null
selector_b_reserve="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 reserve sha256=")) | .note' "$state/runs/run-selector-replay/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_REQUESTED_REVIEWER=1 CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-selector-replay)" node "$capture_writer" integration-review-capture \
    --slate s-selector-replay --session alice --run-id run-selector-replay --state "$selector_b_state" --authority-kind attach --parent-authority-digest "$selector_b_reserve" --at 2026-10-01T00:07:30Z) >/dev/null
selector_before_replay="$(jq '[.interventions[] | select(.note | startswith("integration-review-authority v1 "))] | length' "$state/runs/run-selector-replay/run.json")"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-selector-replay)" node "$capture_writer" integration-review-capture \
    --slate s-selector-replay --session alice --run-id run-selector-replay --state "$selector_a_state" --authority-kind attach --parent-authority-digest "$selector_a_reserve" --at 2026-10-01T00:08:00Z) >/dev/null
selector_after_replay="$(jq '[.interventions[] | select(.note | startswith("integration-review-authority v1 "))] | length' "$state/runs/run-selector-replay/run.json")"
[ "$selector_before_replay" -eq 4 ] && [ "$selector_after_replay" -eq "$selector_before_replay" ] ||
    fail "selector-added attachment replay changed immutable authority count"
expect_refused "selector-added attachment replay rejects the other finder parent" "attached trigger" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-selector-replay --session alice --run-id run-selector-replay --state "$7" --authority-kind attach --parent-authority-digest "$8" --at 2026-10-01T00:08:00Z' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-selector-replay)" "$capture_writer" "$selector_a_state" "$selector_b_reserve"
selector_retry_state="$tmp/selector-a-retry-state.json"
jq '.phase="reserved" | .attempt=2 | .first_trigger_comment_id="200" | .requires_full_window=true | .reserved_at="2000-01-01T00:00:00Z"' "$selector_a_state" >"$selector_retry_state"
selector_retry_epoch="$(node -e 'process.stdout.write(String(Date.parse("2026-10-01T00:20:00Z") / 1000))')"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:20:00Z CAPTURE_EPOCH="$selector_retry_epoch" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-selector-replay)" node "$capture_writer" integration-review-capture \
    --slate s-selector-replay --session alice --run-id run-selector-replay --state "$selector_retry_state" --authority-kind reserve --parent-authority-digest "$selector_a_attach" --at 2026-10-01T00:20:30Z) >/dev/null
selector_retry_reserve="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 reserve sha256=")) | .note' "$state/runs/run-selector-replay/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.phase="attached" | .trigger_comment_id="201"' "$selector_retry_state" >"$selector_retry_state.next"
mv "$selector_retry_state.next" "$selector_retry_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-selector-replay)" node "$capture_writer" integration-review-capture \
    --slate s-selector-replay --session alice --run-id run-selector-replay --state "$selector_retry_state" --authority-kind attach --parent-authority-digest "$selector_retry_reserve" --at 2026-10-01T00:21:30Z) >/dev/null
AUTH_COMMON="$repo/.git" AUTH_RUN=run-selector-replay AUTH_RECORD="$state/runs/run-selector-replay/run.json" node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const { retainedAuthorities } = await import(process.argv[1]);
  const record = JSON.parse(readFileSync(process.env.AUTH_RECORD));
  const retained = retainedAuthorities(record, { common: process.env.AUTH_COMMON, runId: process.env.AUTH_RUN });
  const a = retained.filter((entry) => entry.authority.snapshot.finder?.slug === "codex-cloud");
  if (a.length !== 4 || a.at(-1)?.kind !== "attach" || a.at(-1)?.authority.snapshot.attempt !== 2) process.exit(1);
' "$asset_dir/lib/integrator-review-authority.mjs" || fail "selector-added replay broke the original finder's retry chain"
pass "selector-added public replay preserves its immutable attachment and later retry while refusing the other parent"

# A historical cycle-one origin is only retry context while it remains that
# finder's frontier. Once a cycle-two request is retained, neither an implicit
# lookup nor an explicit immutable selector may revive cycle one.
selector_cycle2_state="$tmp/selector-a-cycle2-state.json"
jq '.phase="reserved" | .charged_cycles=2 | .attempt=1 | .trigger_comment_id=null | .first_trigger_comment_id=null | .requested_at=null | .reserved_at="2026-10-01T00:06:00Z"' "$selector_a_state" >"$selector_cycle2_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-selector-replay)" node "$capture_writer" integration-review-capture \
    --slate s-selector-replay --session alice --run-id run-selector-replay --state "$selector_cycle2_state" --authority-kind reserve --at 2026-10-01T00:23:30Z) >/dev/null
jq '.phase="attached" | .trigger_comment_id="202"' "$selector_cycle2_state" >"$selector_cycle2_state.next"
mv "$selector_cycle2_state.next" "$selector_cycle2_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-selector-replay)" node "$capture_writer" integration-review-capture \
    --slate s-selector-replay --session alice --run-id run-selector-replay --state "$selector_cycle2_state" --authority-kind attach --at 2026-10-01T00:24:30Z) >/dev/null
selector_stale_retry_state="$tmp/selector-a-stale-retry-state.json"
jq '.phase="reserved" | .trigger_comment_id=null | .requested_at=null | .reserved_at="2026-10-01T00:25:00Z"' "$selector_retry_state" >"$selector_stale_retry_state"
cp "$state/runs/run-selector-replay/run.json" "$tmp/selector-stale-before.json"
expect_refused "public capture rejects an unselected stale cycle-one retry after cycle two" "ambiguous across retained finder authorities" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-selector-replay --session alice --run-id run-selector-replay --state "$7" --authority-kind reserve --at 2026-10-01T00:25:30Z' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-selector-replay)" "$capture_writer" "$selector_stale_retry_state"
cmp -s "$state/runs/run-selector-replay/run.json" "$tmp/selector-stale-before.json" ||
    fail "unselected stale retry changed retained finder authorities"
expect_refused "public capture rejects a selected stale cycle-one retry after cycle two" "current cycle frontier" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-selector-replay --session alice --run-id run-selector-replay --state "$7" --authority-kind reserve --parent-authority-digest "$8" --at 2026-10-01T00:25:30Z' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-selector-replay)" "$capture_writer" "$selector_stale_retry_state" "$selector_a_attach"
cmp -s "$state/runs/run-selector-replay/run.json" "$tmp/selector-stale-before.json" ||
    fail "selected stale retry changed retained finder authorities"
pass "public capture refuses stale retries with and without an origin selector while same-cycle retries remain admitted"

jq '.attempt = 2 | .first_trigger_comment_id = null | .reserved_at = "2000-01-01T00:00:00Z"' "$requested_state" >"$requested_state.retry"
mv "$requested_state.retry" "$requested_state"
expect_refused "requested-reviewer retry refuses a short owner window" "attempt 1 window has not elapsed" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_NOW=2026-10-01T00:07:30Z CAPTURE_EPOCH=1790813250 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --state "$7" --authority-kind reserve --parent-authority-digest "$8" --at 2026-10-01T00:07:40Z' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-requested-reviewer)" "$capture_writer" "$requested_state" "$requested_parent_digest"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:20:00Z CAPTURE_EPOCH="$(node -e 'process.stdout.write(String(Date.parse("2026-10-01T00:20:00Z") / 1000))')" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" integration-review-capture \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --state "$requested_state" --authority-kind reserve --parent-authority-digest "$requested_parent_digest" --at 2026-10-01T00:20:30Z) >/dev/null
requested_retry_digest="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 reserve sha256=")) | .note' "$state/runs/run-requested-reviewer/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_REQUESTED_REVIEWER=retry-valid CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-requested-reviewer)" node "$capture_writer" integration-review-capture \
    --slate s-requested-reviewer --session alice --run-id run-requested-reviewer --state "$requested_state" --authority-kind attach --parent-authority-digest "$requested_retry_digest" --at 2026-10-01T00:22:30Z) >/dev/null
AUTH_COMMON="$repo/.git" AUTH_RUN=run-requested-reviewer AUTH_RECORD="$state/runs/run-requested-reviewer/run.json" node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const { retainedAuthorities } = await import(process.argv[1]);
  const record = JSON.parse(readFileSync(process.env.AUTH_RECORD));
  const retry = retainedAuthorities(record, { common: process.env.AUTH_COMMON, runId: process.env.AUTH_RUN })
    .find((entry) => entry.kind === "attach" && entry.authority.snapshot.attempt === 2)?.authority.snapshot;
  if (!retry || retry.first_requested_at !== "2026-10-01T00:07:00Z" || retry.requested_at !== "2026-10-01T00:21:00Z") process.exit(1);
' "$asset_dir/lib/integrator-review-authority.mjs" || fail "requested-reviewer retry did not preserve the immutable first request"
pass "requested-reviewer owner capture binds the retained reviewer actor and authenticated timeline request"

retry_parent_digest="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 attach sha256=")) | .note' "$state/runs/run-integrator/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"

# Exit 12 is diagnostic-only: it cannot be receipted (asserted above), and the
# owner creates the bounded attempt-2 reservation and attachment before a
# fresh integrator can report its terminal result.  This is the actual public
# capture path, including the retained first request and full-window check.
retry_state="$tmp/capture-retry-state.json"
jq -n --arg head "$integration_head" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",trigger_comment_id:null,
  charged_cycles:1,exempt_cycles:0,attempt:2,run_id:"run-integrator",first_trigger_comment_id:200,
  requires_full_window:true,timeout_min:10,reserved_at:"2000-01-01T00:00:00Z"}' >"$retry_state"
retry_epoch="$(node -e 'process.stdout.write(String(Date.parse("2026-10-01T00:20:00Z") / 1000))')"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_NOW=2026-10-01T00:20:00Z CAPTURE_EPOCH="$retry_epoch" CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$retry_state" --authority-kind reserve --parent-authority-digest "$retry_parent_digest" --at 2026-10-01T00:20:30Z) >/dev/null
retry_reserve_digest="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 reserve sha256=")) | .note' "$state/runs/run-integrator/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.phase="attached" | .trigger_comment_id="201"' "$retry_state" >"$retry_state.next"
mv "$retry_state.next" "$retry_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$retry_state" --authority-kind attach --parent-authority-digest "$retry_reserve_digest" --at 2026-10-01T00:21:30Z) >/dev/null
AUTH_COMMON="$repo/.git" AUTH_RUN=run-integrator AUTH_RECORD="$state/runs/run-integrator/run.json" node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const { retainedAuthorities } = await import(process.argv[1]);
  const record = JSON.parse(readFileSync(process.env.AUTH_RECORD));
  const retry = retainedAuthorities(record, { common: process.env.AUTH_COMMON, runId: process.env.AUTH_RUN })
    .find((entry) => entry.kind === "attach" && entry.authority.snapshot.attempt === 2)?.authority.snapshot;
  if (!retry || retry.trigger_comment_id !== 201 || retry.first_trigger_comment_id !== 200 ||
      retry.reserved_at !== "2026-10-01T00:20:00Z" || retry.finder?.slug !== "codex-cloud" ||
      retry.last_reviewed_head !== retry.head || retry.last_reviewed_verdict !== "clean" ||
      !/^[0-9a-f]{40}$/.test(retry.last_reviewed_base_sha ?? "")) process.exit(1);
' "$asset_dir/lib/integrator-review-authority.mjs" || fail "owner retry capture did not retain canonical attempt-2 controls"
pass "diagnostic retry evidence cannot be receipted before owner-captured attempt 2"
# The second integration round has an attached, trusted request.  A required CI failure
# after that request cannot use the null-cycle exception: both strict
# validation and the public writer must refuse it before any round-two receipt
# slot is consumed.  The later terminal clean receipt proves this refusal does
# not poison the real next admission.
rri bind-pr --run-id run-integrator --number 493 --url https://github.com/example/repo/pull/493 --at 2026-10-01T00:22:00Z >/dev/null
resolve_fixture_policy "$state/runs/run-integrator/policy.json" 1 after-ci
attached_after_ci_failure="$tmp/integration-r2-after-ci-failure-with-authority.json"
jq --arg head "$integration_head" '
  .head = $head | .payload.integration_round = 2 | .payload.codex_cycle = null |
  .payload.checks[0].bucket = "fail" | .payload.verdict = "findings" |
  .payload.findings = [{id:"integration-r2-human-1",body:"required build failed after review request",source_id:"1004"}] |
  del(.payload.applied_dispositions)
' "$integration_pass" >"$attached_after_ci_failure"
printf '[]\n' >"$tmp/integration-known-ids.json"
expect_refused "strict validator rejects a null after-ci receipt after an attached trusted request" "required-Codex failures remain blocked diagnostics, not completed receipts" \
    bash -c 'cd "$1" && PATH="$2" node "$3" integrator "$4" --receipt --run-id run-integrator --initiated-by human --known-ids "$5" --integrator-record "$6"' _ \
    "$repo" "$capture_bin:$PATH" "$fixture_support/assets/validate-result-schemas.mjs" "$attached_after_ci_failure" "$tmp/integration-known-ids.json" "$state/runs/run-integrator/run.json"
expect_refused "public writer rejects a null after-ci receipt after an attached trusted request" "required-Codex failures remain blocked diagnostics, not completed receipts" \
    rri receipt --run-id run-integrator --pass "$attached_after_ci_failure"
[ ! -e "$state/runs/run-integrator/passes/integration-r2-integrator.json" ] ||
    fail "a null receipt after an attached request consumed the round-two receipt slot"
# Admit the actual clean attempt-2 result through the public writer before a
# base catch-up asks carry to use it. The receipt is authenticated against the
# same real checker state and fixture surfaces as the owner capture above.
carry_pass="$tmp/integration-r2-carry.json"
jq --arg head "$integration_head" '
  .head = $head | .payload.integration_round = 2 |
  .payload.codex_cycle = {head:$head,cycle:1,attempt:2,trigger_comment_id:"201",exit_code:0,
    accepted:{surface:"reaction",id:"901",reviewed_commit:$head}}
' "$integration_pass" >"$carry_pass"
carry_auth_state="$tmp/carry-auth-state.json"
carry_attach_digest="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 attach sha256=")) | .note' "$state/runs/run-integrator/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
cp "$state/runs/run-integrator/rulings/$carry_attach_digest" "$carry_auth_state"
jq '.snapshot | .run_id = "run-integrator"' "$carry_auth_state" >"${carry_auth_state}.next" && mv "${carry_auth_state}.next" "$carry_auth_state"
# The strict validator and the public writer each consume the complete
# recorded policy before either null/non-null branch can waive its contents.
# Keep the receipt otherwise live and valid; these are policy-boundary tests,
# not schema-only malformed-envelope tests.
integration_policy="$state/runs/run-integrator/policy.json"
cp "$integration_policy" "$tmp/integration-policy-valid.json"
printf '{}\n' >"$integration_policy"
printf '[]\n' >"$tmp/integration-known-ids.json"
expect_refused "strict validator rejects a malformed policy for a non-null current receipt" "recorded resolved policy is incomplete or invalid" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" node "$5" envelope "$6" --run-id run-integrator --initiated-by human --known-ids "$7" --receipt --integrator-record "$8" --codex-state "$9" --codex-repo-dir "$1"' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$fixture_support/assets/validate-result-schemas.mjs" "$carry_pass" "$tmp/integration-known-ids.json" "$state/runs/run-integrator/run.json" "$carry_auth_state"
jq 'del(.tier_order, .roles.integrator)' "$tmp/integration-policy-valid.json" >"$integration_policy"
expect_refused "public writer rejects missing resolved tier inputs before non-null receipt admission" "resolved policy is incomplete or invalid" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" receipt --slate s-integrator --session alice --run-id run-integrator --pass "$7" --codex-state "$8" --codex-repo-dir "$1"' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$(token_for s-integrator)" "$capture_writer" "$carry_pass" "$carry_auth_state"
cp "$tmp/integration-policy-valid.json" "$integration_policy"
pass "malformed policies and missing integrator tiers refuse at strict and public non-null receipt boundaries"
# This invokes the public strict validator directly, not the authority helper.
# The retained owner history ended attempt 2, so an otherwise valid clean
# receipt naming attempt 1 cannot select its stale trigger and be admitted.
stale_attempt_pass="$tmp/integration-r2-stale-attempt-one.json"
jq --arg head "$integration_head" '
  .head = $head | .payload.integration_round = 2 |
  .payload.codex_cycle = {head:$head,cycle:1,attempt:1,trigger_comment_id:"200",exit_code:0,
    accepted:{surface:"reaction",id:"901",reviewed_commit:$head}}
' "$integration_pass" >"$stale_attempt_pass"
expect_refused "strict validator rejects a stale attempt-one clean receipt after retained attempt two" "current retained owner authority" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" node "$5" envelope "$6" --run-id run-integrator --initiated-by human --known-ids "$7" --receipt --integrator-record "$8" --codex-state "$9" --codex-repo-dir "$1"' _ \
    "$repo" "$capture_bin:$PATH" "$integration_head" "$capture_base" "$fixture_support/assets/validate-result-schemas.mjs" "$stale_attempt_pass" "$tmp/integration-known-ids.json" "$state/runs/run-integrator/run.json" "$carry_auth_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" receipt \
    --slate s-integrator --session alice --run-id run-integrator --pass "$carry_pass" \
    --codex-state "$carry_auth_state" --codex-repo-dir "$repo") >/dev/null
# A receipt for retry attempt 2 settles both retained reservations of that
# cycle, including the pending first attempt. No checker re-poll is needed.
cp "$state/runs/run-integrator/run.json" "$tmp/rem-retry-receipted-record.json"
cp "$carry_auth_state" "$state/runs/run-integrator/codex-cloud-review.json"
# The prior settlement fixture shares this PR's canonical path. Isolate the
# retry fixture from that foreign run, then restore its state for later cases.
cp "$codex_settlement_state" "$tmp/rem-retry-foreign-state.json"
cp "$carry_auth_state" "$codex_settlement_state"
(cd "$repo" && PATH="$capture_bin:$PATH" REMEDIATION_CHECKER_CALL_LOG="$tmp/rem-retry-checks.log" \
    NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--require=$rem_no_check_hook" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" \
    node "$capture_writer" transition --slate s-integrator --session alice --run-id run-integrator \
    --stage implement --exit remediating --at 2026-10-01T00:40:00Z) >/dev/null
[ ! -e "$tmp/rem-retry-checks.log" ] || fail "receipted retry was re-polled"
cp "$tmp/rem-retry-receipted-record.json" "$state/runs/run-integrator/run.json"
rm "$state/runs/run-integrator/codex-cloud-review.json"
mv "$tmp/rem-retry-foreign-state.json" "$codex_settlement_state"
pass "attempt-two receipt settles the cycle's first and retry reservations without polling"
# The same independently observed clean cycle can be retained by a later
# integration round once the first round is adjudicated. These are
# corroborating receipts for one immutable owner attachment, not ambiguity.
jq -n --arg head "$integration_head" '{schema:2,run_id:"run-integrator",stage:"integration",round:2,reviewed_head:$head,adjudications:[]}' >"$tmp/integration-r2-adjudication.json"
rri adjudicate --run-id run-integrator --file "$tmp/integration-r2-adjudication.json" >/dev/null
carry_corroborating_pass="$tmp/integration-r3-corroborating-clean.json"
jq '.payload.integration_round = 3' "$carry_pass" >"$carry_corroborating_pass"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" receipt \
    --slate s-integrator --session alice --run-id run-integrator --pass "$carry_corroborating_pass" \
    --codex-state "$carry_auth_state" --codex-repo-dir "$repo") >/dev/null
jq -n --arg head "$integration_head" '{schema:2,run_id:"run-integrator",stage:"integration",round:3,reviewed_head:$head,adjudications:[]}' >"$tmp/integration-r3-adjudication.json"
rri adjudicate --run-id run-integrator --file "$tmp/integration-r3-adjudication.json" >/dev/null
receipted_clean_count="$(jq '[.receipts[] | select(.file == "integration-r2-integrator" or .file == "integration-r3-integrator")] | length' "$state/runs/run-integrator/run.json")"
[ "$receipted_clean_count" -eq 2 ] || fail "two independent clean receipts were not admitted before carry"
pass "two independently admitted clean receipts corroborate one carry origin"

# Exercise the same integration-history computation readiness-gate.sh uses.
# The released reserve is retained evidence, but adds no spent review cycle.
node --input-type=module -e '
  const [record, validator, engine] = process.argv.slice(1);
  const { integrationExitForRunDir } = await import(engine);
  const result = await integrationExitForRunDir(record, { integrationCap: 1, validatorPath: validator });
  if (result.reason !== "last_cycle_clean" || result.action !== "settle" ||
      result.cycles.length !== 1 || result.cycles[0].cycle !== 1) process.exit(1);
' "$state/runs/run-integrator" "$asset_dir/validate-result-schemas.mjs" "$asset_dir/dev-flow-exit.mjs" ||
    fail "readiness rejected the receipted replacement reservation or counted its released predecessor"
pass "readiness accepts the refunded cycle after re-reservation, attachment and receipt"

# The checked branch has one reviewed feature edit. Advancing main without a
# tree change and merging it into the branch preserves that nonempty canonical
# three-dot identity at both heads.
git -C "$repo" checkout -q main
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "base catch-up fixture"
carry_base="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q "$integration_branch"
carry_merge="$(git -C "$repo" commit-tree "$(git -C "$repo" rev-parse "$integration_head^{tree}")" \
    -p "$integration_head" -p "$carry_base" -m "base catch-up fixture")"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$carry_merge"
git -C "$repo" checkout -q "$integration_branch"
carry_head="$(git -C "$repo" rev-parse HEAD)"
# Carry starts from the retained canonical attempt-2 attachment, not the
# mutable retry report. Poison every source-only control, including finder:
# the retained attachment supplies the exact finder profile, terminal/base
# markers, and request tuple the real carry selector re-proves.
cp "$carry_auth_state" "$tmp/carry-original.json"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$carry_head" CAPTURE_BASE="$carry_base" \
    CAPTURE_NOW=2026-10-01T00:22:20Z bash "$fixture_integrate/assets/check-codex-cloud-review.sh" carry \
    --state "$tmp/carry-original.json" --head "$carry_head" --run-id run-integrator --repo-dir "$repo") >/dev/null
# #1780: start with the real clean/carry above, leave it uncaptured in an
# isolated run-record view, release an unused reservation, then receipt the
# actual replacement cycle. Counters alone must not stand in for cycle 1.
cp "$state/runs/run-integrator/run.json" "$tmp/sequence-record-before.json"
mv "$state/runs/run-integrator/adjudications" "$tmp/sequence-adjudications"
mkdir "$state/runs/run-integrator/adjudications"
jq '.receipts=[] | .interventions=[]' "$tmp/sequence-record-before.json" >"$state/runs/run-integrator/run.json"
(
    cd "$repo"
    export PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$carry_head" CAPTURE_BASE="$carry_base"
    sequence_state="$tmp/sequence-live.json"
    cp "$tmp/carry-original.json" "$sequence_state"
    checker="$fixture_integrate/assets/check-codex-cloud-review.sh"
    CAPTURE_NOW=2026-10-01T00:23:00Z bash "$checker" reserve --state "$sequence_state" \
        --repo example/repo --pr 493 --head "$carry_head" --attempt 1 \
        --run-id run-integrator --timeout-min 15 --integration-cap 6 --integration-exempt-cap 6 >/dev/null
    bash "$checker" release --state "$sequence_state" --note 'unused catch-up reservation' \
        --now 2026-10-01T00:33:00Z >/dev/null
    jq -e '.charged_cycles == 1 and .exempt_cycles == 0' "$sequence_state" >/dev/null || fail '#1780 refund left phantom spend'
    CAPTURE_NOW=2026-10-01T00:34:00Z bash "$checker" reserve --state "$sequence_state" \
        --repo example/repo --pr 493 --head "$carry_head" --attempt 1 \
        --run-id run-integrator --timeout-min 15 --integration-cap 6 --integration-exempt-cap 6 >/dev/null
    export CAPTURE_TRIGGER_AT=2026-10-01T00:35:00Z CAPTURE_REACTION_AT=2026-10-01T00:35:30Z
    bash "$checker" attach --state "$sequence_state" --trigger-id 202 >/dev/null
    sequence_observation="$(bash "$checker" check --state "$sequence_state" --actor-id 199175422 --run-id run-integrator \
        --repo-dir "$repo" --now 2026-10-01T00:36:00Z)"
    jq -e '.status == "clean"' <<<"$sequence_observation" >/dev/null || fail '#1780 replacement cycle was not clean'
    jq -e '.charged_cycles == 2 and .exempt_cycles == 0' "$sequence_state" >/dev/null || fail '#1780 replacement is not cycle 2'
    jq --arg head "$carry_head" --argjson observation "$sequence_observation" --slurpfile live "$sequence_state" '
      .head=$head | .payload.integration_round=1 |
      .payload.codex_cycle={head:$head,cycle:($live[0].charged_cycles+$live[0].exempt_cycles),
        charged:$live[0].charged_cycles,exempt:$live[0].exempt_cycles,attempt:$live[0].attempt,
        trigger_comment_id:($live[0].trigger_comment_id|tostring),exit_code:0,accepted:$observation.accepted}
    ' "$integration_pass" >"$tmp/sequence-cycle-two.json"
    expect_refused '#1780 real cycle-2 receipt cannot skip the uncaptured origin' \
        'integration-history-incomplete: cycle 2 follows receipted cycle 0; capture and receipt each terminal integrator pass before moving its head. Restore original authenticated evidence through the owner recovery procedure; never fabricate a historical pass or renumber counters.' \
        rri receipt --run-id run-integrator --pass "$tmp/sequence-cycle-two.json" \
        --codex-state "$sequence_state" --codex-repo-dir "$repo"
    [ "$(jq '.receipts | length' "$state/runs/run-integrator/run.json")" = 0 ] || fail '#1780 refused receipt changed history'
)
cp "$tmp/sequence-record-before.json" "$state/runs/run-integrator/run.json"
rmdir "$state/runs/run-integrator/adjudications"
mv "$tmp/sequence-adjudications" "$state/runs/run-integrator/adjudications"
pass '#1780 real clean/carry/release/cycle-2 sequence refuses receipt with the owner recovery remedy'

jq '.finder={slug:"foreign"} | .run_id="foreign-run" |
  .reserved_at="1999-01-01T00:00:00Z" | .timeout_min=1' "$tmp/carry-original.json" >"$tmp/carry-state.json"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$carry_head" CAPTURE_BASE="$carry_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$tmp/carry-state.json" --authority-kind carry --parent-authority-digest "$carry_attach_digest" --repo-dir "$repo" --at 2026-10-01T00:22:30Z) >/dev/null
carry_digest="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 carry sha256=")) | .note' "$state/runs/run-integrator/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.snapshot' "$state/runs/run-integrator/rulings/$carry_digest" >"$tmp/carry-live-state.json"
jq -e --slurpfile original "$tmp/carry-original.json" '.carry == $original[0].carry' "$tmp/carry-live-state.json" >/dev/null ||
    fail 'carry capture changed the original canonical carry timestamp/object (#1783)'

expect_refused "carry replay refuses its child as a parent selector" "retained carry predecessor selector does not name a compatible retained authority" \
    bash -c 'cd "$1" && PATH="$2:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-integrator --session alice --run-id run-integrator --state "$7" --authority-kind carry --parent-authority-digest "$8" --repo-dir "$1" --at 2026-10-01T00:23:00Z' \
    _ "$repo" "$capture_bin" "$carry_head" "$carry_base" "$(token_for s-integrator)" "$capture_writer" "$tmp/carry-live-state.json" "$carry_digest"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$carry_head" CAPTURE_BASE="$carry_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$tmp/carry-live-state.json" --authority-kind carry --parent-authority-digest "$carry_attach_digest" --repo-dir "$repo" --at 2026-10-01T00:23:00Z) >/dev/null
AUTH_COMMON="$repo/.git" AUTH_RUN=run-integrator AUTH_RECORD="$state/runs/run-integrator/run.json" node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const { retainedAuthorities } = await import(process.argv[1]);
  const record = JSON.parse(readFileSync(process.env.AUTH_RECORD));
  const carries = retainedAuthorities(record, { common: process.env.AUTH_COMMON, runId: process.env.AUTH_RUN })
    .filter((entry) => entry.kind === "carry");
  if (carries.length !== 1 || carries[0].authority.snapshot.carry?.attests_head !== process.argv[2] ||
      carries[0].authority.snapshot.finder?.slug !== "codex-cloud" ||
      typeof carries[0].authority.snapshot.carry?.carried_at !== "string") process.exit(1);
' "$asset_dir/lib/integrator-review-authority.mjs" "$carry_head" || fail "public writer did not retain one replay-stable ordinary carry"
pass "authenticated clean receipt carries across a real base catch-up and replays without a second immutable carry"
# A changed PR diff cannot inherit this carry. A later finding is a fresh live
# observation: replay re-proves the retained immutable carry but cannot rewrite
# that capture to make the old clean result current.
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_FINDING=1 CAPTURE_ORIGIN_HEAD="$integration_head" CAPTURE_HEAD="$carry_head" CAPTURE_BASE="$carry_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$tmp/carry-live-state.json" --authority-kind carry --repo-dir "$repo" --at 2026-10-01T00:25:00Z) >/dev/null
AUTH_COMMON="$repo/.git" AUTH_RUN=run-integrator AUTH_RECORD="$state/runs/run-integrator/run.json" node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const { retainedAuthorities } = await import(process.argv[1]);
  const record = JSON.parse(readFileSync(process.env.AUTH_RECORD));
  const carries = retainedAuthorities(record, { common: process.env.AUTH_COMMON, runId: process.env.AUTH_RUN })
    .filter((entry) => entry.kind === "carry");
  if (carries.length !== 1 || carries[0].authority.snapshot.last_reviewed_verdict !== "clean") process.exit(1);
' "$asset_dir/lib/integrator-review-authority.mjs" || fail "late finding rewrote immutable carried origin evidence"
late_rc=0
late_observation="$(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_FINDING=1 CAPTURE_ORIGIN_HEAD="$integration_head" CAPTURE_HEAD="$carry_head" CAPTURE_BASE="$carry_base" bash "$fixture_integrate/assets/check-codex-cloud-review.sh" check --state "$tmp/carry-live-state.json" --actor-id 199175422 --repo-dir "$repo" --read-only)" || late_rc=$?
[ "$late_rc" -eq 10 ] || fail "late Codex finding did not remain a live canonical observation: $late_observation"
late_clean_pass="$tmp/integration-r3-late-clean.json"
jq --arg head "$carry_head" --argjson observation "$late_observation" --slurpfile live "$tmp/carry-live-state.json" '
  .head = $head | .payload.integration_round = 4 | .payload.verdict = "clean" | .payload.findings = [] |
  .payload.codex_cycle = {
    head:$head, cycle:(($live[0].charged_cycles // 0) + ($live[0].exempt_cycles // 0)),
    attempt:$live[0].attempt, trigger_comment_id:($live[0].trigger_comment_id|tostring), exit_code:0,
    accepted:$observation.accepted,
    carried:($live[0].carry + {origin_head:$live[0].head})
  }' "$integration_pass" >"$late_clean_pass"
expect_refused "late finding rejects a claimed clean carried receipt" "does not match the live checker process exit" bash -c 'cd "$1" && PATH="$2" CAPTURE_FINDING=1 CAPTURE_ORIGIN_HEAD="$3" CAPTURE_HEAD="$4" CAPTURE_BASE="$5" RUN_RECORD_OWNER_TOKEN="$6" node "$7" receipt --slate s-integrator --session alice --run-id run-integrator --pass "$8" --codex-state "$9" --codex-repo-dir "$1"' _ "$repo" "$capture_bin:$PATH" "$integration_head" "$carry_head" "$carry_base" "$(token_for s-integrator)" "$capture_writer" "$late_clean_pass" "$tmp/carry-live-state.json"
late_findings_pass="$tmp/integration-r3-late-findings.json"
jq --arg head "$carry_head" --argjson observation "$late_observation" --slurpfile live "$tmp/carry-live-state.json" '
  .head = $head | .payload.integration_round = 4 | .payload.verdict = "findings" |
  .payload.findings = [{id:"integration-r4-codex-cloud-1",body:"**P1** late finding",source_id:"902"}] |
  .payload.codex_cycle = {
    head:$head, cycle:(($live[0].charged_cycles // 0) + ($live[0].exempt_cycles // 0)),
    attempt:$live[0].attempt, trigger_comment_id:($live[0].trigger_comment_id|tostring), exit_code:10,
    accepted:$observation.accepted,
    carried:($live[0].carry + {origin_head:$live[0].head})
  }' "$integration_pass" >"$late_findings_pass"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_FINDING=1 CAPTURE_ORIGIN_HEAD="$integration_head" CAPTURE_HEAD="$carry_head" CAPTURE_BASE="$carry_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" receipt --slate s-integrator --session alice --run-id run-integrator --pass "$late_findings_pass" --codex-state "$tmp/carry-live-state.json" --codex-repo-dir "$repo") >/dev/null
pass "late findings reject a claimed clean carry receipt and admit the truthful findings receipt"
# Advance the base a second time without changing the reviewed tree and retain
# the legitimate B->C carry. From here, only C is the live immutable frontier:
# a replay of A->B or a new A->C claim must not select history by its source.
git -C "$repo" checkout -q main
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "second base catch-up fixture"
carry_second_base="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q "$integration_branch"
carry_second_merge="$(git -C "$repo" commit-tree "$(git -C "$repo" rev-parse "$carry_head^{tree}")" \
    -p "$carry_head" -p "$carry_second_base" -m "second base catch-up fixture")"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$carry_second_merge"
git -C "$repo" checkout -q "$integration_branch"
carry_second_head="$(git -C "$repo" rev-parse HEAD)"
jq --arg head "$carry_second_head" '.carry={from_head:.carry.attests_head,attests_head:$head}' "$tmp/carry-live-state.json" >"$tmp/carry-second-state.json"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$carry_second_head" CAPTURE_BASE="$carry_second_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$tmp/carry-second-state.json" --authority-kind carry --repo-dir "$repo" --at 2026-10-01T00:23:30Z) >/dev/null
carry_second_digest="$(jq -r '.interventions[] | select(.note | startswith("integration-review-authority v1 carry sha256=")) | .note' "$state/runs/run-integrator/run.json" | tail -1 | sed -E 's/.*sha256=([0-9a-f]{64}).*/\1/')"
jq '.snapshot' "$state/runs/run-integrator/rulings/$carry_second_digest" >"$tmp/carry-second-live-state.json"
# S is a sibling catch-up whose parents deliberately omit B. The canonical
# checker proves B->S is not carryable (17), while the public owner capture
# also refuses a forged A->S claim because B/C remain the retained frontier.
git -C "$repo" checkout -q main
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "sibling catch-up base fixture"
sibling_base="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q "$integration_branch"
sibling_head="$(git -C "$repo" commit-tree "$(git -C "$repo" rev-parse "$carry_head^{tree}")" \
    -p "$integration_head" -p "$sibling_base" -m "sibling catch-up fixture")"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$sibling_head"
git -C "$repo" checkout -q "$integration_branch"
# Keep B's complete canonical carry proof intact; `carry --head S` derives
# the proposed B->S transition itself. Hand-assembling `.carry` would remove
# its immutable base/digest/generation evidence and only test shape parsing.
cp "$tmp/carry-live-state.json" "$tmp/carry-b-to-sibling-state.json"
sibling_carry_rc=0
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$sibling_head" CAPTURE_BASE="$sibling_base" bash "$fixture_integrate/assets/check-codex-cloud-review.sh" carry --state "$tmp/carry-b-to-sibling-state.json" --head "$sibling_head" --run-id run-integrator --repo-dir "$repo") >"$tmp/carry-b-to-sibling.out" 2>&1 || sibling_carry_rc=$?
[ "$sibling_carry_rc" -eq 17 ] || fail "canonical B-to-sibling carry did not refuse with 17: $(cat "$tmp/carry-b-to-sibling.out")"
jq --arg head "$sibling_head" '.carry={from_head:.head,attests_head:$head}' "$carry_auth_state" >"$tmp/carry-a-to-sibling-state.json"
expect_refused "an omitted-B sibling carry cannot select the original attachment" "no retained carry predecessor matches this review cycle origin" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-integrator --session alice --run-id run-integrator --state "$7" --authority-kind carry --repo-dir "$1" --at 2026-10-01T00:23:40Z' _ \
    "$repo" "$capture_bin:$PATH" "$sibling_head" "$sibling_base" "$(token_for s-integrator)" "$capture_writer" "$tmp/carry-a-to-sibling-state.json"
git -C "$repo" update-ref "refs/heads/$integration_branch" "$carry_second_head"
git -C "$repo" checkout -q "$integration_branch"
expect_refused "an older carry replay cannot bypass the current retained hop" "no retained carry predecessor matches this review cycle origin" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-integrator --session alice --run-id run-integrator --state "$7" --authority-kind carry --repo-dir "$1" --at 2026-10-01T00:23:45Z' _ \
    "$repo" "$capture_bin:$PATH" "$carry_head" "$carry_base" "$(token_for s-integrator)" "$capture_writer" "$tmp/carry-live-state.json"
jq --arg head "$carry_second_head" '.carry={from_head:.head,attests_head:$head}' "$carry_auth_state" >"$tmp/carry-skip-hop-state.json"
expect_refused "a carry source cannot skip the current retained hop" "no retained carry predecessor matches this review cycle origin" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-integrator --session alice --run-id run-integrator --state "$7" --authority-kind carry --repo-dir "$1" --at 2026-10-01T00:24:00Z' _ \
    "$repo" "$capture_bin:$PATH" "$carry_second_head" "$carry_second_base" "$(token_for s-integrator)" "$capture_writer" "$tmp/carry-skip-hop-state.json"
pass "a later retained carry makes stale replays, sibling-hop skips, and source-hop skips refuse at public capture"
printf 'changed\n' >"$repo/carry-changed.txt"
git -C "$repo" add carry-changed.txt
git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "changed carry fixture"
changed_head="$(git -C "$repo" rev-parse HEAD)"
jq --arg head "$changed_head" '.carry={from_head:.carry.attests_head,attests_head:$head}' "$tmp/carry-second-live-state.json" >"$tmp/carry-current-changed-state.json"
expect_refused "a changed diff refuses the current carry predecessor" "not-carried" \
    bash -c 'cd "$1" && PATH="$2" CAPTURE_CLEAN=1 CAPTURE_HEAD="$3" CAPTURE_BASE="$4" RUN_RECORD_OWNER_TOKEN="$5" node "$6" integration-review-capture --slate s-integrator --session alice --run-id run-integrator --state "$7" --authority-kind carry --repo-dir "$1" --at 2026-10-01T00:24:45Z' _ \
    "$repo" "$capture_bin:$PATH" "$changed_head" "$carry_second_base" "$(token_for s-integrator)" "$capture_writer" "$tmp/carry-current-changed-state.json"
# The rejected carry leaves the changed PR head able to start its own ordinary
# cycle. This is a new owner reservation, not a recovery or mutation of the
# prior carried attachment.
fresh_state="$tmp/fresh-changed-head-state.json"
jq -n --arg head "$changed_head" --argjson finder "$capture_finder" '{version:2,repo:"example/repo",pr:493,head:$head,phase:"reserved",
  trigger_comment_id:null,first_trigger_comment_id:null,requested_at:null,
  charged_cycles:2,exempt_cycles:0,attempt:1,run_id:"run-integrator",
  timeout_min:10,reserved_at:"2026-10-01T00:26:00Z",finder:$finder}' >"$fresh_state"
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_HEAD="$changed_head" CAPTURE_BASE="$carry_second_base" RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator)" node "$capture_writer" integration-review-capture \
    --slate s-integrator --session alice --run-id run-integrator --state "$fresh_state" --authority-kind reserve --at 2026-10-01T00:26:30Z) >/dev/null
AUTH_COMMON="$repo/.git" AUTH_RUN=run-integrator AUTH_RECORD="$state/runs/run-integrator/run.json" node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const { retainedAuthorities } = await import(process.argv[1]);
  const record = JSON.parse(readFileSync(process.env.AUTH_RECORD));
  const fresh = retainedAuthorities(record, { common: process.env.AUTH_COMMON, runId: process.env.AUTH_RUN })
    .filter((entry) => entry.kind === "reserve").at(-1)?.authority.snapshot;
  if (!fresh || fresh.head !== process.argv[2] || fresh.attempt !== 1 || fresh.carry !== undefined) process.exit(1);
' "$asset_dir/lib/integrator-review-authority.mjs" "$changed_head" || fail "changed head did not admit a fresh ordinary reserve"
pass "a changed diff starts a fresh ordinary current-head cycle after carry refusal"
(cd "$repo" && node "$writer" lock release --slate s-integrator --session alice --owner-token "$(token_for s-integrator)") >/dev/null
pass "integrator receipts and empty adjudications are immutable, replay-safe integration evidence"

# A required-Codex terminal CI failure remains a blocked diagnostic. Its
# otherwise-valid envelope must not consume an immutable receipt or adjudication
# slot under the public writer.
new_run run-integrator-after-ci-failure
write_plan s-integrator-failed 22:run-integrator-after-ci-failure
acquire s-integrator-failed alice
rif() { (cd "$repo" && node "$writer" transition --slate s-integrator-failed --session alice --owner-token "$(token_for s-integrator-failed)" --run-id run-integrator-after-ci-failure "$@"); }
rrif() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator-failed)" node "$writer" "$@" --slate s-integrator-failed --session alice); }
for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
    bound=()
    [ "${step%%:*}" != security ] || bound=(advance_bound run-integrator-after-ci-failure challenge)
    ${bound[@]+"${bound[@]}"} rif --stage "${step%%:*}" --exit "${step#*:}" --at 2026-01-01T00:06:00Z >/dev/null
done
after_ci_branch="fixture-run-integrator-after-ci-failure"
git -C "$repo" branch "$after_ci_branch" HEAD
mkdir -p "$state/runs/run-integrator-after-ci-failure/passes" "$state/runs/run-integrator-after-ci-failure/adjudications"
printf '{"branch":"%s"}\n' "$after_ci_branch" >"$state/runs/run-integrator-after-ci-failure/branch.json"
resolve_fixture_policy "$state/runs/run-integrator-after-ci-failure/policy.json" 1 after-ci
after_ci_head="$(git -C "$repo" rev-parse "$after_ci_branch")"
after_ci_pass="$tmp/integration-r1-after-ci-failure.json"
jq --arg head "$after_ci_head" '
  .run = {run_id:"run-integrator-after-ci-failure",initiated_by:"human"}
  | .head = $head
  | .produced_at = "2026-10-01T00:00:00Z"
  | .payload.settled_at = "2026-10-01T00:00:00Z"
  | .payload.codex_cycle = null
  | .payload.checks[0].bucket = "fail"
  | .payload.verdict = "findings"
  | .payload.findings = [{id:"integration-r1-human-1",body:"required build failed",source_id:"1004"}]
  | del(.payload.applied_dispositions)
' "$asset_dir/../../../../schemas/fixtures/result.integrator.schema/valid/codex-cycle-null.json" >"$after_ci_pass"
expect_refused "public writer keeps a required-Codex after-ci failure outside immutable receipts" "required-Codex failures remain blocked diagnostics, not completed receipts" \
    rrif receipt --run-id run-integrator-after-ci-failure --pass "$after_ci_pass"
[ ! -e "$state/runs/run-integrator-after-ci-failure/passes/integration-r1-integrator.json" ] &&
    [ ! -e "$state/runs/run-integrator-after-ci-failure/adjudications/integration-r1.json" ] ||
    fail "a required-Codex after-ci failure consumed an immutable receipt or adjudication slot"
(cd "$repo" && node "$writer" lock release --slate s-integrator-failed --session alice --owner-token "$(token_for s-integrator-failed)") >/dev/null
pass "the supported writer keeps a required-Codex after-ci failure as a blocked diagnostic"

# Positive integration capacity does not itself make Codex required. Resolve
# the production policy with an explicitly advisory finder, then retain and
# adjudicate a real non-Codex finding with no Codex cycle. This guards the
# routing predicate against treating `codex_cycle: null` as an unconditional
# block merely because the integration cap is positive.
new_run run-integrator-optional-codex
write_plan s-integrator-optional 24:run-integrator-optional-codex
acquire s-integrator-optional alice
rio() { (cd "$repo" && node "$writer" transition --slate s-integrator-optional --session alice --owner-token "$(token_for s-integrator-optional)" --run-id run-integrator-optional-codex "$@"); }
rrio() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-integrator-optional)" node "$writer" "$@" --slate s-integrator-optional --session alice); }
for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
    bound=()
    [ "${step%%:*}" != security ] || bound=(advance_bound run-integrator-optional-codex challenge)
    ${bound[@]+"${bound[@]}"} rio --stage "${step%%:*}" --exit "${step#*:}" --at 2026-01-01T00:06:00Z >/dev/null
done
optional_branch="fixture-run-integrator-optional-codex"
git -C "$repo" branch "$optional_branch" HEAD
mkdir -p "$state/runs/run-integrator-optional-codex/passes" "$state/runs/run-integrator-optional-codex/adjudications"
printf '{"branch":"%s"}\n' "$optional_branch" >"$state/runs/run-integrator-optional-codex/branch.json"
resolve_fixture_policy "$state/runs/run-integrator-optional-codex/policy.json" 1 after-ci optional-codex
jq -e '.rounds.integration == 1 and .stages.integration.finder == [{id:"codex-cloud",gates:false,budget:1}]' \
    "$state/runs/run-integrator-optional-codex/policy.json" >/dev/null ||
    fail "production policy reader did not preserve the advisory Codex finder"
optional_head="$(git -C "$repo" rev-parse "$optional_branch")"
optional_pass="$tmp/integration-r1-optional-codex.json"
jq --arg head "$optional_head" '
  .run = {run_id:"run-integrator-optional-codex",initiated_by:"human"}
  | .head = $head
  | .produced_at = "2026-10-01T00:00:00Z"
  | .payload.settled_at = "2026-10-01T00:00:00Z"
  | .payload.codex_cycle = null
  | .payload.verdict = "findings"
  | .payload.findings = [{id:"integration-r1-human-1",body:"human finding while Codex is advisory",source_id:"1004"}]
  | del(.payload.applied_dispositions)
' "$asset_dir/../../../../schemas/fixtures/result.integrator.schema/valid/codex-cycle-null.json" >"$optional_pass"
rrio receipt --run-id run-integrator-optional-codex --pass "$optional_pass" >/dev/null
jq -n --arg head "$optional_head" '{
  schema:2, run_id:"run-integrator-optional-codex", stage:"integration", round:1, reviewed_head:$head,
  adjudications:[{finding_id:"integration-r1-human-1", reviewer_priority:null, adjudicated_priority:"P2",
    disposition:"decline", reason:"the fixture exercises admission only", evidence:"production reader resolved Codex as advisory", override:null}]
}' >"$tmp/integration-r1-optional-codex-adjudication.json"
rrio adjudicate --run-id run-integrator-optional-codex --file "$tmp/integration-r1-optional-codex-adjudication.json" >/dev/null
[ -f "$state/runs/run-integrator-optional-codex/passes/integration-r1-integrator.json" ] &&
    [ -f "$state/runs/run-integrator-optional-codex/adjudications/integration-r1.json" ] ||
    fail "an optional-Codex null-cycle findings receipt was not retained and adjudicated"
(cd "$repo" && node "$writer" lock release --slate s-integrator-optional --session alice --owner-token "$(token_for s-integrator-optional)") >/dev/null
pass "a production-reader advisory Codex policy admits and adjudicates null-cycle findings"

# A zero integration cap opens no finder cycles, even when a configured or
# selected non-Codex finder gates. Positive capacity must still authenticate
# that finder before the writer can retain the same null-cycle receipt.
for requirement in configured selected; do
    cap_run="run-integrator-cap-zero-$requirement"
    cap_slate="s-integrator-cap-zero-$requirement"
    new_run "$cap_run"
    write_plan "$cap_slate" "28:$cap_run"
    acquire "$cap_slate" alice
    cap_transition() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for "$cap_slate")" node "$writer" transition --slate "$cap_slate" --session alice --run-id "$cap_run" "$@"); }
    for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
        cap_bound=()
        [ "${step%%:*}" != security ] || cap_bound=(advance_bound "$cap_run" challenge)
        ${cap_bound[@]+"${cap_bound[@]}"} cap_transition --stage "${step%%:*}" --exit "${step#*:}" --at 2026-01-01T00:06:00Z >/dev/null
    done
    cap_branch="fixture-$cap_run"
    git -C "$repo" branch "$cap_branch" HEAD
    cap_dir="$state/runs/$cap_run"
    printf '{"branch":"%s"}\n' "$cap_branch" >"$cap_dir/branch.json"
    cap_profile=optional-codex-required-copilot
    if [ "$requirement" = selected ]; then
        cap_profile=optional-codex
        jq '.finder_selection = [{stage:"integration",configured:["codex-cloud"],requested:["copilot-cloud"],effective:["codex-cloud","copilot-cloud"]}]' "$cap_dir/run.json" >"$tmp/cap-selected.json"
        cp "$tmp/cap-selected.json" "$cap_dir/run.json"
    fi
    cap_pass="$tmp/$cap_run.json"
    jq --arg run "$cap_run" --arg head "$(git -C "$repo" rev-parse "$cap_branch")" \
        '.run.run_id=$run | .head=$head' \
        "$asset_dir/../../../../schemas/fixtures/result.integrator.schema/valid/codex-cycle-null.json" >"$cap_pass"
    resolve_fixture_policy "$cap_dir/policy.json" 1 after-ci "$cap_profile"
    expect_refused "positive integration capacity authenticates the $requirement non-Codex finder" "required finder copilot-cloud has no reported cycle" \
        bash -c 'cd "$1" && RUN_RECORD_OWNER_TOKEN="$2" node "$3" receipt --slate "$4" --session alice --run-id "$5" --pass "$6"' _ \
        "$repo" "$(token_for "$cap_slate")" "$writer" "$cap_slate" "$cap_run" "$cap_pass"
    [ ! -e "$cap_dir/passes/integration-r1-integrator.json" ] || fail "missing required finder consumed an immutable receipt"
    resolve_fixture_policy "$cap_dir/policy.json" 0 after-ci "$cap_profile"
    jq -e '.rounds.integration == 0' "$cap_dir/policy.json" >/dev/null || fail "production resolver did not disable integration"
    (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for "$cap_slate")" node "$writer" receipt \
        --slate "$cap_slate" --session alice --run-id "$cap_run" --pass "$cap_pass") >/dev/null
    [ -f "$cap_dir/passes/integration-r1-integrator.json" ] || fail "cap-zero $requirement finder blocked the null-cycle receipt"
    (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for "$cap_slate")" node "$writer" lock release --slate "$cap_slate" --session alice) >/dev/null
    pass "cap-zero $requirement non-Codex finder admits a null-cycle receipt; positive cap refuses omitted evidence"
done

new_run run-input-snapshot
write_plan s-input-snapshot 23:run-input-snapshot
acquire s-input-snapshot alice
ris() { (cd "$repo" && node "$writer" transition --slate s-input-snapshot --session alice --owner-token "$(token_for s-input-snapshot)" --run-id run-input-snapshot "$@"); }
rris() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-input-snapshot)" node "$writer" "$@" --slate s-input-snapshot --session alice); }
for step in "claim:k" "implement:claimed" "verify:implemented" "challenge:verified" "security:converged" "integration:secure"; do
    bound=()
    [ "${step%%:*}" != security ] || bound=(advance_bound run-input-snapshot challenge)
    ${bound[@]+"${bound[@]}"} ris --stage "${step%%:*}" --exit "${step#*:}" --at 2026-01-01T00:06:00Z >/dev/null
done
snapshot_branch="fixture-run-input-snapshot"
git -C "$repo" branch "$snapshot_branch" HEAD
mkdir -p "$state/runs/run-input-snapshot/passes" "$state/runs/run-input-snapshot/adjudications"
printf '{"branch":"%s"}\n' "$snapshot_branch" >"$state/runs/run-input-snapshot/branch.json"
resolve_fixture_policy "$state/runs/run-input-snapshot/policy.json" 0
snapshot_head="$(git -C "$repo" rev-parse "$snapshot_branch")"
snapshot_valid="$tmp/input-snapshot-valid.json"
jq --arg head "$snapshot_head" '
  .run = {run_id:"run-input-snapshot",initiated_by:"human"}
  | .head = $head | .produced_at = "2026-10-01T00:00:00Z" | .payload.settled_at = "2026-10-01T00:00:00Z"
  | .payload.codex_cycle = null
' "$asset_dir/../../../../schemas/fixtures/result.integrator.schema/valid/verdict-clean.json" >"$snapshot_valid"
snapshot_source="$tmp/input-snapshot-source.json"
jq '.producer.model = 123' "$snapshot_valid" >"$snapshot_source"
snapshot_hook="$tmp/input-snapshot-swap.mjs"
cat >"$snapshot_hook" <<'NODE'
import fs from 'node:fs'
import { basename } from 'node:path'
import { syncBuiltinESMExports } from 'node:module'

const original = fs.writeFileSync
let swapped = false
fs.writeFileSync = function (path, ...args) {
  if (!swapped && basename(path).startsWith('.context.')) {
    original(process.env.SNAPSHOT_SWAP_SOURCE, fs.readFileSync(process.env.SNAPSHOT_SWAP_REPLACEMENT))
    swapped = true
  }
  return original.call(this, path, ...args)
}
syncBuiltinESMExports()
NODE
snapshot_bare_rc=0
node "$fixture_support/assets/validate-result-schemas.mjs" integrator "$snapshot_source" >"$tmp/input-snapshot-bare.log" 2>&1 || snapshot_bare_rc=$?
[ "$snapshot_bare_rc" -ne 0 ] || fail "the invalid receipt source unexpectedly passed bare schema validation"
snapshot_receipt_rc=0
(cd "$repo" && SNAPSHOT_SWAP_SOURCE="$snapshot_source" SNAPSHOT_SWAP_REPLACEMENT="$snapshot_valid" RUN_RECORD_OWNER_TOKEN="$(token_for s-input-snapshot)" node --import "$snapshot_hook" "$writer" receipt --slate s-input-snapshot --session alice --run-id run-input-snapshot --pass "$snapshot_source") >"$tmp/input-snapshot-receipt.log" 2>&1 || snapshot_receipt_rc=$?
cmp -s "$snapshot_source" "$snapshot_valid" || fail "the receipt race fixture did not replace its producer source"
[ "$snapshot_receipt_rc" -eq 1 ] || fail "the invalid receipt snapshot was accepted after its source changed: $(cat "$tmp/input-snapshot-receipt.log")"
grep -q 'producer' "$tmp/input-snapshot-receipt.log" || fail "the invalid receipt snapshot did not fail schema validation"
[ ! -e "$state/runs/run-input-snapshot/passes/integration-r1-integrator.json" ] || fail "the invalid receipt snapshot consumed an immutable receipt slot"
rris receipt --run-id run-input-snapshot --pass "$snapshot_source" >/dev/null
cmp -s "$snapshot_source" "$state/runs/run-input-snapshot/passes/integration-r1-integrator.json" || fail "the valid receipt was not retained from its validated snapshot"
snapshot_adjudication_valid="$tmp/input-snapshot-adjudication-valid.json"
jq -n --arg head "$snapshot_head" '{schema:2,run_id:"run-input-snapshot",stage:"integration",round:1,reviewed_head:$head,adjudications:[]}' >"$snapshot_adjudication_valid"
snapshot_adjudication_source="$tmp/input-snapshot-adjudication-source.json"
jq '.schema = 99' "$snapshot_adjudication_valid" >"$snapshot_adjudication_source"
snapshot_adjudication_rc=0
(cd "$repo" && SNAPSHOT_SWAP_SOURCE="$snapshot_adjudication_source" SNAPSHOT_SWAP_REPLACEMENT="$snapshot_adjudication_valid" RUN_RECORD_OWNER_TOKEN="$(token_for s-input-snapshot)" node --import "$snapshot_hook" "$writer" adjudicate --slate s-input-snapshot --session alice --run-id run-input-snapshot --file "$snapshot_adjudication_source") >"$tmp/input-snapshot-adjudication.log" 2>&1 || snapshot_adjudication_rc=$?
cmp -s "$snapshot_adjudication_source" "$snapshot_adjudication_valid" || fail "the adjudication race fixture did not replace its producer source"
[ "$snapshot_adjudication_rc" -eq 1 ] || fail "the invalid adjudication snapshot was accepted after its source changed: $(cat "$tmp/input-snapshot-adjudication.log")"
[ ! -e "$state/runs/run-input-snapshot/adjudications/integration-r1.json" ] || fail "the invalid adjudication snapshot consumed an immutable adjudication slot"
rris adjudicate --run-id run-input-snapshot --file "$snapshot_adjudication_source" >/dev/null
cmp -s "$snapshot_adjudication_source" "$state/runs/run-input-snapshot/adjudications/integration-r1.json" || fail "the valid adjudication was not retained from its validated snapshot"
(cd "$repo" && node "$writer" lock release --slate s-input-snapshot --session alice --owner-token "$(token_for s-input-snapshot)") >/dev/null
pass "receipt and adjudication admission retain the same immutable bytes they validate"

# -- linked worktree resolves the common directory -----------------------------
git -C "$repo" worktree add -q "$tmp/lane" -b lane
new_run run-d
(cd "$tmp/lane" && node "$writer" transition --slate s1 --session alice --owner-token "$(token_for s1)" --run-id run-d --stage claim --exit k --at 2026-01-01T00:01:00Z) >/dev/null
[ "$(jq -r '.stage_transitions[-1].stage' "$state/runs/run-d/run.json")" = "claim" ] ||
    fail "a linked worktree did not write the common directory's record"
pass "a linked worktree writes the common directory's record"

# -- release ---------------------------------------------------------------
cp "$state/locks/s4.json" "$tmp/held-lock.json"
force_rc=0
(cd "$repo" && node "$writer" lock release --slate s4 --session alice --owner-token "$(token_for s4)" --force) >"$tmp/no-reason.log" 2>&1 || force_rc=$?
[ "$force_rc" -eq 2 ] || fail "force release without a reason was not a usage error"
cmp -s "$state/locks/s4.json" "$tmp/held-lock.json" || fail "missing reason changed the held lock"

# An unwritable audit destination must leave the old session's reservation.
mkdir -p "$state/locks/recoveries"
printf 'blocked\n' >"$state/locks/recoveries/s4"
force_rc=0
(cd "$repo" && node "$writer" lock release --slate s4 --session alice --owner-token "$(token_for s4)" --force --reason 'dead session') >"$tmp/audit-failure.log" 2>&1 || force_rc=$?
[ "$force_rc" -ne 0 ] || fail "force release succeeded without its audit"
cmp -s "$state/locks/s4.json" "$tmp/held-lock.json" || fail "audit failure released the lock"
rm "$state/locks/recoveries/s4"
(cd "$repo" && node "$writer" lock release --slate s4 --session alice --owner-token "$(token_for s4)" --force --reason "dead session") >/dev/null
[ ! -e "$state/locks/s4.json" ] || fail "force release left the lock"
audits=("$state/locks/recoveries/s4/"*.json)
[ "${#audits[@]}" -eq 1 ] && [ -f "${audits[0]}" ] || fail "force release did not leave exactly one audit"
jq -e --slurpfile held "$tmp/held-lock.json" '
    .action == "force-release" and .session == "alice" and .reason == "dead session" and
    .lock == $held[0] and (.at | test("Z$"))
' "${audits[0]}" >/dev/null || fail "recovery audit lost attribution, reason, time or the old lock"
acquire s4 alice --milestone 8 --issues 15
[ "$(lock_scope s4)" = "alice:8:15" ] || fail "new session could not acquire after explicit recovery"
(cd "$repo" && node "$writer" lock release --slate s4 --session alice --owner-token "$(token_for s4)") >/dev/null
(cd "$repo" && node "$writer" lock release --slate s1 --session alice --owner-token "$(token_for s1)") >/dev/null
[ ! -e "$state/locks/s1.json" ] || fail "holder release left the lock"
pass "explicit recovery requires a reason, retains an audit before release, and permits normal reacquisition"

# Lost-token recovery must also work for a tokenized lock with the same session name.
acquire lost-token alice --issues 223
write_plan lost-token 223:run-lost-token
new_run run-lost-token
old_token="$(token_for lost-token)"
expect_refused "same-name lost-token ordinary write" "owner token does not match" \
    env -u RUN_RECORD_OWNER_TOKEN bash -c 'cd "$1" && node "$2" transition --slate lost-token --session alice --run-id run-lost-token --stage claim --exit k' _ "$repo" "$writer"
(cd "$repo" && env -u RUN_RECORD_OWNER_TOKEN node "$writer" lock release \
    --slate lost-token --session alice --force --reason 'operator confirms lost-token recovery') >/dev/null
[ ! -e "$state/locks/lost-token.json" ] || fail "same-name lost-token force release left the lock"
rm "$tmp/token-lost-token"
acquire lost-token alice --issues 223
[ -n "$(token_for lost-token)" ] && [ "$(token_for lost-token)" != "$old_token" ] ||
    fail "same-name lost-token recovery did not mint a fresh token"
expect_refused "old token after same-name lost-token recovery" "owner token does not match" \
    env -u RUN_RECORD_OWNER_TOKEN bash -c 'cd "$1" && node "$2" transition --slate lost-token --session alice --owner-token "$3" --run-id run-lost-token --stage claim --exit k' _ "$repo" "$writer" "$old_token"
(cd "$repo" && node "$writer" lock release --slate lost-token --session alice --owner-token "$(token_for lost-token)") >/dev/null
pass "a same-named session without its token force-releases a tokenized lock and rejects the old token after recovery"

# Pre-change locks have no token: accept the holder, warn, ignore supplied tokens.
acquire legacy alice --issues 222
write_plan legacy 222:run-legacy
new_run run-legacy
legacy_token="$(token_for legacy)"
jq 'del(.owner_token_digest)' "$state/locks/legacy.json" >"$tmp/legacy.json"
cp "$tmp/legacy.json" "$state/locks/legacy.json"
(cd "$repo" && node "$writer" lock acquire --slate legacy --session alice --owner-token ignored) >"$tmp/legacy.out" 2>"$tmp/legacy.err"
[ ! -s "$tmp/legacy.out" ] || fail "legacy acquisition printed a token"
grep -qF 'lock release then lock acquire' "$tmp/legacy.err" || fail "legacy lock did not warn about upgrade"
(cd "$repo" && node "$writer" transition --slate legacy --session alice --owner-token ignored --run-id run-legacy --stage claim --exit k --at 2026-01-01T00:01:00Z) >/dev/null 2>"$tmp/legacy-write.err"
grep -qF 'legacy slate lock' "$tmp/legacy-write.err" || fail "legacy write did not warn"
[ "$(jq -r '.stage_transitions[-1].stage' "$state/runs/run-legacy/run.json")" = claim ] || fail "legacy write refused its holder"
(cd "$repo" && node "$writer" lock release --slate legacy --session alice --force --reason 'operator confirms upgrade') >/dev/null
rm "$tmp/token-legacy"
acquire legacy alice --issues 222
[ "$(token_for legacy)" != "$legacy_token" ] || fail "recovery reused the old token"
expect_refused "old token after recovery" "owner token does not match" \
    bash -c "cd '$repo' && node '$writer' lock release --slate legacy --session alice --owner-token '$legacy_token'"
(cd "$repo" && node "$writer" lock release --slate legacy --session alice --owner-token "$(token_for legacy)") >/dev/null
pass "legacy locks accept a supplied token with a warning; explicit recovery mints a fresh token"

# Planned-lane initialization uses the same receipt-aware writer as later
# interventions; it must never adopt or overwrite an existing record.
acquire planned-lane alice --issues 333
PLAN_REVIEWER_TIER=economy write_plan planned-lane 333:run-planned-lane
planned_escape() {
    (cd "$repo" && node "$writer" escaped-defect --slate planned-lane --session alice \
        --owner-token "$(token_for planned-lane)" --run-id run-planned-lane --introducing-pr 123 \
        --missed-stage challenge --finder bot --class stale-cache --at 2026-01-01T00:00:30Z)
}
expect_refused "attribution before lane-init" "existing owned run" planned_escape
[ ! -e "$state/runs/run-planned-lane" ] || fail "early attribution left run or ownership artifacts"
node --input-type=module - "$asset_dir" "$state/slates/planned-lane/plan.json" >"$tmp/lane-policy.json" <<'NODE'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
const [assets, planFile] = process.argv.slice(2)
process.argv[1] = assets
const { resolvePolicy } = await import(`${assets}/devflow-policy.mjs`)
const { parseToml } = await import(`${assets}/lib/toml-lite.mjs`)
const full = resolvePolicy(parseToml(readFileSync(resolve(assets, '../../../../../.devflow.toml'), 'utf8')), {
  rigor: 'deep',
  tierOverrides: { implementer: 'frontier' },
  tierLabels: { reviewer: 'economy' },
})
if (!full.disclosures.some(({ code }) => code === 'off-profile-tier') ||
    !full.disclosures.some(({ code }) => code === 'role-tier-floor')) {
  throw new Error('policy reader did not emit both structured disclosure variants')
}
const profile = JSON.parse(readFileSync(planFile)).revisions.at(-1).plan.policy
full.rigor = { ...full.rigor, level: profile.rigor, source: profile.rigor_source }
full.rounds = { ...full.rounds, full_gate_runs: null, ...profile.caps, integration_exempt: profile.caps.integration }
full.breadth = { ...full.breadth, ...profile.breadth, max_in_flight: profile.breadth.max_in_flight ?? profile.breadth.max_parallel_agents }
full.strategy.name = profile.strategy
for (const [role, tier] of Object.entries(profile.role_tiers)) full.roles[role].tier = tier
console.log(JSON.stringify(full))
NODE
# The exact lane-profile comparison preserves the new ceiling and normalizes
# only its backwards-compatible parallel-ceiling default.
node --input-type=module - "$writer" "$state/slates/planned-lane/plan.json" "$tmp/lane-policy.json" <<'NODE'
import assert from 'node:assert/strict'
import { readFileSync, writeFileSync } from 'node:fs'
const [writer, planFile, policyFile] = process.argv.slice(2)
process.argv[1] = planFile
const { lanePolicyProjection } = await import(writer)
const plan = JSON.parse(readFileSync(planFile)).revisions.at(-1).plan
const lane = plan.lanes[0]
const policy = JSON.parse(readFileSync(policyFile))
assert.doesNotThrow(() => lanePolicyProjection(plan, lane, policyFile))
plan.policy.breadth.max_in_flight = 5
policy.breadth.max_in_flight = 5
writeFileSync(policyFile, JSON.stringify(policy))
assert.equal(lanePolicyProjection(plan, lane, policyFile).breadth.max_in_flight, 5)
policy.breadth.max_in_flight = 6
writeFileSync(policyFile, JSON.stringify(policy))
assert.throws(() => lanePolicyProjection(plan, lane, policyFile), /does not match/)
delete plan.policy.breadth.max_in_flight
policy.breadth.max_in_flight = plan.policy.breadth.max_parallel_agents
writeFileSync(policyFile, JSON.stringify(policy))
assert.doesNotThrow(() => lanePolicyProjection(plan, lane, policyFile))
NODE
pass "lane policy comparison retains explicit max_in_flight and accepts the legacy fallback"
deferred_run=run-deferred-lane
deferred_branch=333-l
deferred_revision="$(git -C "$repo" rev-parse HEAD)"
deferred_pointer="$("$monitor" active-path --branch "$deferred_branch" --repo-root "$repo")"
new_record "$deferred_run"
printf 'fixture\n' >"$state/runs/$deferred_run/owner-slate"
"$monitor" activate --active-state "$deferred_pointer" --run-id "$deferred_run" --branch "$deferred_branch" \
    --expected-predecessor absent --expected-generation 0 --registry-revision "$deferred_revision" \
    --writer feature-owner --repo-root "$repo" >/dev/null
deferred_state="$("$monitor" state-path --run-id "$deferred_run" --repo-root "$repo")"
deferred_head="$(git -C "$repo" rev-parse HEAD)"
"$monitor" reserve --state "$deferred_state" --event evt-lane-init --action push \
    --expected-head "$deferred_head" --writer feature-owner --active-state "$deferred_pointer" \
    --run-id "$deferred_run" --branch "$deferred_branch" --generation 1 --repo-root "$repo" >/dev/null
jq -n --arg run "$deferred_run" '{schema: 2, run_id: $run, outcome: "abandoned"}' \
    >"$(dirname "$deferred_state")/run.json"
lane_init_output=""
lane_init_rc=0
lane_init_output="$(cd "$repo" && node "$writer" lane-init --slate planned-lane --session alice \
    --owner-token "$(token_for planned-lane)" --lane l333 --policy "$tmp/lane-policy.json" \
    --at 2026-01-01T00:00:00Z 2>&1)" || lane_init_rc=$?
[ "$lane_init_rc" -eq 1 ] || fail "lane-init did not refuse a deferred terminal pointer: exit=$lane_init_rc output=$lane_init_output"
for needle in "$deferred_run" evt-lane-init reconcile retire prune; do
    grep -qF "$needle" <<<"$lane_init_output" || fail "lane-init refusal omitted '$needle': $lane_init_output"
done
[ ! -e "$state/runs/run-planned-lane/run.json" ] || fail "refused lane-init wrote its run record"
deferred_observed="$tmp/lane-init-observed.json"
jq -n --arg event evt-lane-init --arg head "$deferred_head" \
    '{status: "landed", event: $event, action: "push", head: $head}' >"$deferred_observed"
"$monitor" reconcile --state "$deferred_state" --event evt-lane-init --observed "$deferred_observed" \
    --active-state "$deferred_pointer" --run-id "$deferred_run" --branch "$deferred_branch" \
    --generation 1 --repo-root "$repo" >/dev/null
"$monitor" retire --run-id "$deferred_run" --repo-root "$repo" >/dev/null
(cd "$repo" && node "$writer" lane-init --slate planned-lane --session alice \
    --owner-token "$(token_for planned-lane)" --lane l333 --policy "$tmp/lane-policy.json" --at 2026-01-01T00:00:00Z) >/dev/null
planned_record="$state/runs/run-planned-lane/run.json"
jq -e '.schema == 2 and .receipts == [] and .stage_transitions[0].stage == "kickoff"' \
    "$planned_record" >/dev/null || fail "lane-init omitted receipt-complete kickoff state"
[ "$(jq -c '.disclosures' "$state/runs/run-planned-lane/policy.json")" = "$(jq -c '.disclosures' "$tmp/lane-policy.json")" ] ||
    fail "lane-init changed the policy reader's disclosures projection"
[ "$(cat "$state/runs/run-planned-lane/owner-slate")" = planned-lane ] || fail "lane-init omitted slate binding"
planned_escape >/dev/null
jq -e '.escaped_defects[0].introducing_pr == 123' "$planned_record" >/dev/null || fail "owned lane lost attribution"
(cd "$repo" && node "$writer" intervention --slate planned-lane --session alice \
    --owner-token "$(token_for planned-lane)" --run-id run-planned-lane --kind asked \
    --note 'planned-lane initialized' --at 2026-01-01T00:01:00Z) >/dev/null
prior_record="$(sha256_file "$planned_record")"
expect_refused "existing planned run" "already exists" \
    bash -c 'cd "$1" && node "$2" lane-init --slate planned-lane --session alice --owner-token "$3" --lane l333' \
    _ "$repo" "$writer" "$(token_for planned-lane)"
[ "$(sha256_file "$planned_record")" = "$prior_record" ] || fail "lane-init replaced an existing run"
expect_refused "unknown planned lane" "unknown lane" \
    bash -c 'cd "$1" && node "$2" lane-init --slate planned-lane --session alice --owner-token "$3" --lane missing' \
    _ "$repo" "$writer" "$(token_for planned-lane)"
pass "lane-init creates a receipt-complete owned run, accepts an intervention, and never overwrites"

# #2514: the lane's operator pins reach the rendered policy-disclosure section.
acquire pinned-lane alice --issues 335
PLAN_REVIEWER_TIER=economy write_plan pinned-lane 335:run-pinned-lane
node --input-type=module - "$writer" "$state/slates/pinned-lane/plan.json" "$tmp/lane-policy.json" "$tmp/pinned-policy.json" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const [writer, file, policyFile, budgetFile] = process.argv.slice(2)
process.argv[1] = file
const { chainDigest, planPolicy } = await import(writer)
// The resolution carries a gate-budget disclosure, which must not be printed twice.
const policy = JSON.parse(readFileSync(policyFile))
policy.rounds.full_gate_runs = 1
policy.disclosures.push({ code: 'gate-budget-override', setting: 'full_gate_runs', value: '1', baseline: 'unbounded', source: 'operator' })
writeFileSync(budgetFile, JSON.stringify(policy))
const document = JSON.parse(readFileSync(file))
const revision = document.revisions[0]
// A lane replaced under a new budget keeps the pin of its earlier one.
const pins = ['intake parallel-lanes = {"answer":2,"default":4}', 'operator note: Closes #12 <!-- end -->',
  'gate full_gate_runs=2 (baseline unbounded; source operator)']
revision.plan.policy = { ...revision.plan.policy, caps: { ...revision.plan.policy.caps, full_gate_runs: 1 },
  operator_pins: planPolicy(policy, { operatorPins: pins }).operator_pins }
revision.digest = chainDigest({ seq: revision.seq, plan: revision.plan, at: revision.at, reason: revision.reason }, revision.prev_digest)
writeFileSync(file, JSON.stringify(document))
NODE
(cd "$repo" && node "$writer" lane-init --slate pinned-lane --session alice \
    --owner-token "$(token_for pinned-lane)" --lane l335 --policy "$tmp/pinned-policy.json" --at 2026-01-01T00:00:00Z) >/dev/null
bash "$asset_dir/render-dev-flow.sh" policy-disclosure --record "$state/runs/run-pinned-lane" >"$tmp/pinned-disclosure.md"
grep -qF -- '- operator pin: intake parallel-lanes = {"answer":2,"default":4}' "$tmp/pinned-disclosure.md" ||
    fail "policy disclosure omits an operator pin: $(cat "$tmp/pinned-disclosure.md")"
grep -qF 'operator pin: operator note:' "$tmp/pinned-disclosure.md" || fail "policy disclosure omits the second pin"
if grep -qE 'Closes #12|<!-- end' "$tmp/pinned-disclosure.md"; then fail "a pin kept a live closing keyword or marker"; fi
[ "$(grep -c 'full_gate_runs' "$tmp/pinned-disclosure.md")" -eq 1 ] ||
    fail "the gate budget is not disclosed exactly once: $(cat "$tmp/pinned-disclosure.md")"
grep -qF 'gate full_gate_runs overridden to 1' "$tmp/pinned-disclosure.md" || fail "the disclosed gate budget is not the current one"
pass "a lane's operator pins render in its policy disclosure, with only the current gate budget"

# harmon-devkit#2541: a policy file whose gate disclosure was taken out after
# resolution does not pass the plan comparison. The profile holds the pin of
# its current budget, and the file has to state it itself.
acquire stripped-lane alice --issues 336
PLAN_REVIEWER_TIER=economy write_plan stripped-lane 336:run-stripped-lane
node --input-type=module - "$writer" "$state/slates/stripped-lane/plan.json" "$tmp/pinned-policy.json" "$tmp/stripped-policy.json" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const [writer, file, budgetFile, strippedFile] = process.argv.slice(2)
process.argv[1] = file
const { chainDigest, planPolicy } = await import(writer)
const policy = JSON.parse(readFileSync(budgetFile))
writeFileSync(strippedFile, JSON.stringify({ ...policy, disclosures: policy.disclosures.filter((entry) => entry.code !== 'gate-budget-override') }))
const document = JSON.parse(readFileSync(file))
const revision = document.revisions[0]
revision.plan.policy = { ...revision.plan.policy, caps: { ...revision.plan.policy.caps, full_gate_runs: 1 },
  operator_pins: planPolicy(policy, { operatorPins: [] }).operator_pins }
revision.digest = chainDigest({ seq: revision.seq, plan: revision.plan, at: revision.at, reason: revision.reason }, revision.prev_digest)
writeFileSync(file, JSON.stringify(document))
NODE
expect_refused "a policy file without the profile's gate disclosure" "does not state the gate disclosures of the lane profile" \
    bash -c 'cd "$1" && node "$2" lane-init --slate stripped-lane --session alice --owner-token "$3" --lane l336 --policy "$4" --at 2026-01-01T00:00:00Z' \
    _ "$repo" "$writer" "$(token_for stripped-lane)" "$tmp/stripped-policy.json"
[ ! -e "$state/runs/run-stripped-lane/run.json" ] || fail "a refused policy file still created the run"
(cd "$repo" && node "$writer" lane-init --slate stripped-lane --session alice \
    --owner-token "$(token_for stripped-lane)" --lane l336 --policy "$tmp/pinned-policy.json" --at 2026-01-01T00:00:00Z) >/dev/null
[ -e "$state/runs/run-stripped-lane/run.json" ] || fail "the policy file that states its gate disclosure was refused"
pass "a policy file that no longer states the profile's gate disclosure does not pass the plan comparison"
node --input-type=module - "$writer" "$state/slates/pinned-lane/plan.json" "$state/runs/run-pinned-lane/policy.json" <<'NODE'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
const [writer, planFile, recorded] = process.argv.slice(2)
process.argv[1] = planFile
const { lanePolicyProjection } = await import(writer)
const plan = JSON.parse(readFileSync(planFile)).revisions.at(-1).plan
assert.deepEqual(lanePolicyProjection(plan, plan.lanes[0], recorded).disclosures, JSON.parse(readFileSync(recorded)).disclosures)
NODE
pass "a fresh run that starts from a recorded projection lists each operator pin once"

# #2659: an omitted value, an explicit equal value and a changed value each have one row.
acquire limits-lane alice --issues 337
write_plan limits-lane 337:run-limits-lane
node --input-type=module - "$asset_dir" "$state/slates/limits-lane/plan.json" "$tmp/limits-policy.json" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
const [assets, file, output] = process.argv.slice(2)
process.argv[1] = file
const { chainDigest, planPolicy } = await import(join(assets, 'run-record.mjs'))
const { resolvePolicy, readBranchPolicy } = await import(join(assets, 'devflow-policy.mjs'))
// Extra explicit equality at replay must not turn a profile pin into an operator disclosure.
const policy = resolvePolicy(readBranchPolicy(join(assets, '../../../../../.devflow.toml')), { breadth: 'standard', lanes: 3, maxInFlight: 6, maxAgentRuns: 6 })
writeFileSync(output, JSON.stringify(policy))
const document = JSON.parse(readFileSync(file))
const revision = document.revisions[0]
revision.plan.policy = planPolicy(policy, { operatorPins: [
  'intake parallel-lanes = {"answer":3,"default":3,"source":"operator"}',
  'intake in-flight = {"answer":6,"default":3,"source":"operator"}',
  'intake agent-runs = {"answer":6,"default":6,"source":"profile"}'] })
revision.plan.dispatcher.parallel_cap = 3
revision.digest = chainDigest({ seq: revision.seq, plan: revision.plan, at: revision.at, reason: revision.reason }, revision.prev_digest)
writeFileSync(file, JSON.stringify(document))
NODE
(cd "$repo" && node "$writer" lane-init --slate limits-lane --session alice \
    --owner-token "$(token_for limits-lane)" --lane l337 --policy "$tmp/limits-policy.json" --at 2026-01-01T00:00:00Z) >/dev/null
bash "$asset_dir/render-dev-flow.sh" policy-disclosure --record "$state/runs/run-limits-lane" >"$tmp/limits.md"
for row in 'parallel-lanes 3 (default 3, source operator)' 'in-flight 6 (default 3, source operator)' 'agent-runs 6 (default 6, source profile)'; do
    [ "$(grep -Fc -- "- session limit: $row" "$tmp/limits.md")" -eq 1 ] || fail "missing or repeated $row: $(cat "$tmp/limits.md")"
done
if grep -qF 'operator pin: intake' "$tmp/limits.md"; then fail "the disclosure repeats a sourced pin"; fi
pass "the three session limits disclose their defaults and sources once"

# A fresh retained run must be usable by confidence-stage consumers immediately.
acquire retained-lane alice --issues 334
PLAN_REVIEWER_TIER=economy write_plan retained-lane 334:run-retained-old
retained_base="$(git -C "$repo" rev-parse refs/remotes/origin/main)"
node --input-type=module - "$writer" "$state/slates/retained-lane/plan.json" "$retained_base" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const [writer, file, base] = process.argv.slice(2)
process.argv[1] = file
const { chainDigest } = await import(writer)
const document = JSON.parse(readFileSync(file))
const revision = document.revisions[0]
revision.plan.base_sha = base
revision.plan.issues[0].url = 'https://github.com/example/repo/issues/334'
revision.digest = chainDigest({ seq: revision.seq, plan: revision.plan, at: revision.at, reason: revision.reason }, revision.prev_digest)
writeFileSync(file, JSON.stringify(document))
NODE
git -C "$repo" branch 334-l "$retained_base"
retained_rr() {
    (cd "$repo" && node "$writer" "$@" --slate retained-lane --session alice --owner-token "$(token_for retained-lane)")
}
retained_rr lane-init --lane l334 --policy "$tmp/lane-policy.json" >/dev/null
retained_id=41b91b66-bfb9-4923-8e8b-21b258aa7a8b
retained_lease="$state/runs/run-retained-old/lane-lease.json"
jq -nc --arg id "$retained_id" '{run_id:"run-retained-old",generation:1,id:$id}' >"$retained_lease"
cp "$retained_lease" "$tmp/retained-original-lease.json"
retained_pointer="$("$monitor" active-path --branch 334-l --repo-root "$repo")"
"$monitor" activate --active-state "$retained_pointer" --run-id run-retained-old --branch 334-l \
    --expected-predecessor absent --expected-generation 0 --registry-revision "$retained_base" \
    --writer feature-owner --repo-root "$repo" >/dev/null
cp "$retained_pointer" "$tmp/retained-predecessor.json"
retained_rr transition --run-id run-retained-old --stage claim >/dev/null
retained_rr close --run-id run-retained-old --outcome abandoned --exit 'terminal fixture' >/dev/null
# Reproduce a terminal predecessor whose pointer retirement did not complete.
cp "$tmp/retained-predecessor.json" "$retained_pointer"
cp "$state/runs/run-retained-old/run.json" "$tmp/retained-terminal.json"
export RUN_RECORD_PR_STATE=OPEN
cat >"$tmp/retained-gate.json" <<'JSON'
{"status":"pass","condition":"ready","head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fingerprint":"fixture-gate-1"}
JSON
cat >"$tmp/stub-readiness-gate.sh" <<'GATE'
#!/usr/bin/env bash
printf '{"status":"fingerprint","fingerprint":"fixture-gate-1"}\n'
GATE
chmod +x "$tmp/stub-readiness-gate.sh"
export PLAN_REVISE_READINESS_GATE="$tmp/stub-readiness-gate.sh"
for decision in handoff fix-request reactivate; do
    extra=()
    case "$decision" in
    handoff) extra=(--pr 334 --check-result "$tmp/retained-gate.json") ;;
    reactivate) extra=(
        --run-id run-retained-fix --claim-record-file "$claim_record_file"
        --claim-label claim:gpt --model-label none --family gpt --registry-snapshot "$claim_registry_snapshot"
    ) ;;
    esac
    (cd "$repo" && node "$asset_dir/plan-revise.mjs" "$decision" --slate retained-lane --session alice \
        --owner-token "$(token_for retained-lane)" --issue 334 --reason 'retained activation regression' "${extra[@]+"${extra[@]}"}") >/dev/null
done
claim_restore_call="restore --repo example/repo --issue 334 --record-file $claim_record_file --claim-label claim:gpt --model-label none --family gpt --registry-snapshot $claim_registry_snapshot --pr 334"
[ "$(cat "$claim_transaction_log")" = "$claim_restore_call" ] || fail "retained reactivation did not pass the exact resolved claim inputs: $(cat "$claim_transaction_log")"
# A parked branch stays on its old merge base when the slate base advances.
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 'advance slate base'
retained_moved="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" update-ref refs/remotes/origin/main "$retained_moved"
(cd "$repo" && node "$asset_dir/plan-revise.mjs" base-move --slate retained-lane --session alice \
    --owner-token "$(token_for retained-lane)" --new-base "$retained_moved" --reason 'parked branch stays behind') >/dev/null
[ "$(git -C "$repo" merge-base refs/remotes/origin/main 334-l)" = "$retained_base" ] || fail "parked branch fixture unexpectedly caught up"
[ "$retained_moved" != "$retained_base" ] || fail "slate base did not advance"
# Stale executing assets must fail before any fresh run files are published.
tools_current="$(git -C "$tool_root" rev-parse HEAD)"
tools_new="$(printf 'new tools\n' | git -C "$tool_root" -c user.name=t -c user.email=t@t commit-tree "${tools_current}^{tree}" -p "$tools_current")"
git -C "$tool_root" update-ref refs/remotes/origin/main "$tools_new"
retained_rc=0
retained_rr lane-init --lane l334 --policy "$tmp/lane-policy.json" >"$tmp/retained-stale.log" 2>&1 || retained_rc=$?
[ "$retained_rc" -ne 0 ] || fail "stale retained assets accepted"
grep -q 'stale asset checkout' "$tmp/retained-stale.log" || fail "wrong stale preflight refusal"
[ ! -e "$state/runs/run-retained-fix/run.json" ] || fail "stale preflight published run"
git -C "$tool_root" update-ref refs/remotes/origin/main "$tools_current"
pass "retained asset freshness preflight leaves no run record"

# The lease follows the planned delivery even if its terminal pointer was
# retired. When a pointer survives, its generation must agree with the file.
jq '.generation = 2' "$tmp/retained-original-lease.json" >"$retained_lease"
expect_refused "wrong retained generation" "predecessor lane lease" \
    retained_rr lane-init --lane l334 --policy "$tmp/lane-policy.json"
cmp -s "$tmp/retained-predecessor.json" "$retained_pointer" || fail "invalid lease changed predecessor"
cp "$tmp/retained-original-lease.json" "$retained_lease"

# A later activation failure rolls back files and allows an ordinary retry.
real_bash="$(command -v bash)"
mkdir -p "$tmp/activation-failure-bin"
cat >"$tmp/activation-failure-bin/bash" <<BASH
#!/bin/sh
if [ "\$2" = activate ]; then
    echo 'injected activation failure' >&2
    exit 1
fi
exec "$real_bash" "\$@"
BASH
chmod +x "$tmp/activation-failure-bin/bash"
retained_rc=0
PATH="$tmp/activation-failure-bin:$PATH" retained_rr lane-init --lane l334 --policy "$tmp/lane-policy.json" >"$tmp/retained-activate.log" 2>&1 || retained_rc=$?
[ "$retained_rc" -ne 0 ] || fail "injected activation failure accepted"
grep -q 'injected activation failure' "$tmp/retained-activate.log" || fail "wrong activation refusal"
for name in run.json policy.json owner-slate branch.json lane-lease.json; do
    [ ! -e "$state/runs/run-retained-fix/$name" ] || fail "activation failure left $name"
done
cmp -s "$tmp/retained-predecessor.json" "$retained_pointer" || fail "failed activation changed predecessor"
pass "retained activation failure rolls back new run files"

# A failure after publication must preserve the run; unreadable pointers are
# equally indeterminate. Reset only fixture state after each injected failure.
for pointer_mode in committed unreadable; do
    cat >"$tmp/activation-failure-bin/bash" <<BASH
#!/bin/sh
if [ "\$2" = activate ]; then
    "$real_bash" "\$@" || exit \$?
    if [ "$pointer_mode" = unreadable ]; then
        printf '{invalid' >"$retained_pointer"
    fi
    echo 'injected post-publication failure' >&2
    exit 1
fi
exec "$real_bash" "\$@"
BASH
    retained_rc=0
    PATH="$tmp/activation-failure-bin:$PATH" retained_rr lane-init --lane l334 --policy "$tmp/lane-policy.json" >"$tmp/retained-post-publication.log" 2>&1 || retained_rc=$?
    [ "$retained_rc" -ne 0 ] || fail "post-publication failure accepted: $pointer_mode"
    grep -q 'injected post-publication failure' "$tmp/retained-post-publication.log" || fail "wrong post-publication refusal"
    for name in run.json policy.json owner-slate branch.json lane-lease.json; do
        [ -f "$state/runs/run-retained-fix/$name" ] || fail "post-publication failure deleted $name: $pointer_mode"
    done
    if [ "$pointer_mode" = committed ]; then
        jq -e '.run_id == "run-retained-fix"' "$retained_pointer" >/dev/null || fail "activation did not publish its pointer"
    fi
    cp "$tmp/retained-predecessor.json" "$retained_pointer"
    for name in run.json policy.json owner-slate branch.json lane-lease.json; do
        rm "$state/runs/run-retained-fix/$name"
    done
    pass "retained activation preserves run files after $pointer_mode publication failure"
done

retained_rr lane-init --lane l334 --policy "$tmp/lane-policy.json" >"$tmp/retained-init.json"
jq -e --arg pointer "$retained_pointer" --arg dir "$state/runs/run-retained-fix" \
    '.run_id == "run-retained-fix" and .branch == "334-l" and .generation == 2 and .active_state_path == $pointer and .record_directory == $dir' \
    "$tmp/retained-init.json" >/dev/null || fail "retained lane-init omitted its activation identity"
jq -e '.branch == "334-l" and .run_id == "run-retained-fix"' \
    "$state/runs/run-retained-fix/branch.json" >/dev/null || fail "retained run has no generation-2 branch binding"
jq -e '.run_id == "run-retained-fix" and .generation == 2' "$retained_pointer" >/dev/null || fail "retained active pointer did not advance"
cmp -s "$tmp/retained-terminal.json" "$state/runs/run-retained-old/run.json" || fail "retained activation changed its terminal predecessor"
cmp -s "$tmp/retained-original-lease.json" "$retained_lease" || fail "retained activation changed predecessor lease"
jq -e --arg id "$retained_id" '.run_id == "run-retained-fix" and .generation == 2 and .id == $id' \
    "$state/runs/run-retained-fix/lane-lease.json" >/dev/null || fail "retained activation lost the required checkout"
(
    git -C "$repo" worktree add -q --detach "$tmp/retained-other" "$retained_base"
    cd "$tmp/retained-other"
    export DEVFLOW_GATE_DIR="$tmp/retained-pool"
    mkdir "$DEVFLOW_GATE_DIR"
    # The owner must stop before the branch check or a push reservation,
    # both with no local grant and with a different checkout's grant.
    for grant in absent unrelated; do
        if [ "$grant" = unrelated ]; then node "$asset_dir/../../orchestrate/assets/provision-lane.mjs" lease . >/dev/null; fi
        expect_refused "retained owner with $grant grant" "lane lease" \
            bash "$asset_dir/../../review/assets/push-fix-round.sh" --run-id run-retained-fix \
            --active-state "$retained_pointer" --generation 2 --event retained-owner --remote origin \
            --branch 334-l --host github.com --repo example/repo --against refs/remotes/origin/main \
            --scratch-dir "$tmp/retained-push"
    done
)
pass "retained generation requires its predecessor checkout before broker reservation"
retained_rr transition --run-id run-retained-fix --stage claim >/dev/null
for stage in implement verify challenge; do
    retained_rr transition --run-id run-retained-fix --stage "$stage" --exit 'regression fixture' >/dev/null
done
retained_rr ledger --run-id run-retained-fix --stage challenge >/dev/null
pass "retained lane-init activates generation 2 after a slate base move and supports ledger"

# Fleet branches may exist only in a foreign clone, not the conductor checkout.
retained_rr close --run-id run-retained-fix --outcome abandoned --exit 'next retained fixture' >/dev/null
retained_sequence="$(jq -r '.revisions[-1].seq' "$state/slates/retained-lane/plan.json")"
for decision in handoff fix-request reactivate; do
    extra=()
    case "$decision" in
    handoff) extra=(--pr 334 --expected-revision "$retained_sequence" --check-result "$tmp/retained-gate.json") ;;
    reactivate) extra=(
        --run-id run-retained-no-local-ref --claim-record-file "$claim_record_file"
        --claim-label claim:gpt --model-label none --family gpt --registry-snapshot "$claim_registry_snapshot"
    ) ;;
    esac
    (cd "$repo" && node "$asset_dir/plan-revise.mjs" "$decision" --slate retained-lane --session alice \
        --owner-token "$(token_for retained-lane)" --issue 334 --reason 'foreign branch regression' "${extra[@]+"${extra[@]}"}") >/dev/null
done
claim_restore_calls_twice="$(printf '%s\n%s' "$claim_restore_call" "$claim_restore_call")"
[ "$(cat "$claim_transaction_log")" = "$claim_restore_calls_twice" ] || fail "foreign-branch reactivation did not pass the exact resolved claim inputs twice: $(cat "$claim_transaction_log")"
git -C "$repo" update-ref -d refs/heads/334-l
retained_rr lane-init --lane l334 --policy "$tmp/lane-policy.json" >"$tmp/retained-no-local-ref.json"
jq -e --arg id "$retained_id" --slurpfile active "$retained_pointer" \
    '.run_id == "run-retained-no-local-ref" and .id == $id and .generation == $active[0].generation' \
    "$state/runs/run-retained-no-local-ref/lane-lease.json" >/dev/null || fail "retired pointer lost retained binding"
jq -e '.run_id == "run-retained-no-local-ref" and .branch == "334-l"' \
    "$state/runs/run-retained-no-local-ref/branch.json" >/dev/null || fail "retained activation required a conductor-local lane branch"
retained_registry="$(git -C "$repo" log -1 --format=%H "$retained_moved" -- agent-registry.json)"
jq -e --arg revision "$retained_registry" '.registry_revision == $revision' "$retained_pointer" >/dev/null || fail "retained activation did not use the slate registry revision"
unset RUN_RECORD_PR_STATE
pass "retained lane-init activates without a local lane branch using the slate registry"

# A reused lane name may have a newer historical delivery than the one being
# reactivated. Select the predecessor by repository-qualified issue and branch.
node --input-type=module - "$writer" "$repo" "$tmp" "$retained_moved" "$tmp/lane-policy.json" <<'IDENTITY'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
const [writer, repo, tmp, base, policyFile] = process.argv.slice(2)
process.argv[1] = tmp
const { acquireSlateLock, branchHead, chainDigest, laneInit, validateFile } = await import(writer)
process.chdir(repo)
process.env.RUN_RECORD_PR_STATE = 'OPEN'
const root = join(repo, '.git/dev-flow-v2')
const slate = 'retained-delivery-identity'
const dir = join(root, 'slates', slate)
mkdirSync(dir, { recursive: true })
const foreign = join(tmp, 'retained-delivery-foreign')
execFileSync('git', ['init', '-q', '-b', '335-current', foreign])
execFileSync('git', ['-C', foreign, 'remote', 'add', 'origin', 'https://github.com/owner/b'])
execFileSync('git', ['-C', foreign, '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '--allow-empty', '-m', 'foreign fixture'])
const foreignHead = execFileSync('git', ['-C', foreign, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim()
const policy = JSON.parse(readFileSync(join(root, 'slates/planned-lane/plan.json'))).revisions.at(-1).plan.policy
const issue = (repo, verdict, pr) => ({ repo, number: 335, title: repo, url: `https://github.com/${repo}/issues/335`,
  verdict, candidate_files: ['same.txt'], blocked_by: [], ...(pr ? { pr } : {}) })
const lane = (repo, branch, run_id) => ({ repo, base_sha: foreignHead, lane: 'reused', issue: 335,
  wave: 1, branch, run_id, fence: ['same.txt'], expansions: [] })
const originalLane = lane('owner/b', '335-current', 'run-identity-predecessor')
const plan = { repo: 'owner/a', base_sha: base, policy,
  repository_bases: [{ repo: 'owner/b', base_sha: foreignHead }],
  dispatcher: { kind: 'interactive', parallel_cap: policy.breadth.max_parallel_agents, foreman_max_parallel: null },
  issues: [issue('owner/b', 'valid')], lanes: [originalLane], waves: [{ number: 1, issues: ['owner/b#335'] }], overlaps: [] }
const document = { schema: 1, slate_id: slate, revisions: [] }
function append(plan) {
  const seq = document.revisions.length
  const prev_digest = document.revisions.at(-1)?.digest ?? 'genesis'
  const at = `2026-11-04T00:0${seq}:00Z`
  const reason = 'retained delivery identity fixture'
  const digest = chainDigest({ seq, plan, at, reason }, prev_digest)
  document.revisions.push({ seq, prev_digest, digest, at, reason, plan })
  writeFileSync(join(dir, 'plan.json'), JSON.stringify(document))
  validateFile('plan', join(dir, 'plan.json'), 'identity fixture')
}
append(plan)
const lock = acquireSlateLock({ root, slate, session: 'alice', issues: ['owner/b#335', 'owner/c#335'], create: true })
const args = { slate, session: 'alice', lane: 'reused', policy: policyFile, 'owner-token': lock.mintedToken }
laneInit(args)
const oldDir = join(root, 'runs', originalLane.run_id)
writeFileSync(join(oldDir, 'branch.json'), JSON.stringify({ version: 1, run_id: originalLane.run_id,
  branch: originalLane.branch, repo: 'owner/b', repo_root: foreign }))
// Same numeric issue and lane name, but a different repository and branch.
const other = structuredClone(plan)
other.repository_bases.push({ repo: 'owner/c', base_sha: foreignHead })
other.issues = [issue('owner/b', 'done'), issue('owner/c', 'valid')]
other.lanes = [lane('owner/c', '335-other', 'run-unrelated-delivery')]
other.waves = [{ number: 1, issues: ['owner/c#335'] }]
append(other)
const fresh = structuredClone(other)
fresh.issues = [issue('owner/b', 'handed-off', 335), issue('owner/c', 'done')]
fresh.lanes = []
fresh.retained_lanes = [{ lane: { ...originalLane, run_id: 'run-identity-fresh' }, policy, state: 'working' }]
fresh.waves = [{ number: 1, issues: ['owner/b#335'] }]
fresh.merge_queue = [{ repo: 'owner/b', issue: 335, pr: 335 }]
append(fresh)
laneInit(args)
const freshDir = join(root, 'runs/run-identity-fresh')
assert.equal(existsSync(join(freshDir, 'lane-lease.json')), false, 'legacy retained run acquired a lease')
const binding = JSON.parse(readFileSync(join(freshDir, 'branch.json')))
assert.equal(binding.repo, 'owner/b')
assert.equal(binding.repo_root, foreign)
assert.deepEqual(branchHead(freshDir), { branch: '335-current', repoRoot: foreign, head: foreignHead })
console.log('PASS: foreign retained predecessor ignores unrelated deliveries reusing a lane name')
IDENTITY

# -- answered harness approvals (#1529): fresh run, independent of promotion cases --
new_run run-prompts
acquire prompt-slate alice --issues 999
write_plan prompt-slate 999:run-prompts
prompt_rr() {
    (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for prompt-slate)" node "$writer" "$@" --slate prompt-slate --session alice)
}
for decision in approved denied; do
    prompt_rr intervention --run-id run-prompts --kind prompt --decision "$decision" \
        --command 'task verify' --answered-by orchestrator --note 'inspected full request' \
        --at 2026-01-01T00:01:00Z >/dev/null
done
jq -e '(.interventions | length) == 2 and .interventions[0].decision == "approved" and .interventions[1].decision == "denied" and all(.interventions[]; .command == "task verify" and .answered_by == "orchestrator")' \
    "$state/runs/run-prompts/run.json" >/dev/null || fail "prompt fields were not retained"
for vector in \
    '--decision approved|--command is required' \
    '--command verify|--decision must be approved or denied' \
    '--decision unknown --command verify|--decision must be approved or denied' \
    '--decision denied --command verify --answered-by bot|--answered-by must be orchestrator or human'; do
    flags="${vector%%|*}"
    expected="${vector#*|}"
    # Fixed test vectors only; split intentionally into CLI arguments.
    read -r -a prompt_flags <<<"$flags"
    prompt_rc=0
    prompt_rr intervention --run-id run-prompts --kind prompt --note request "${prompt_flags[@]}" >"$tmp/prompt-refusal" 2>&1 || prompt_rc=$?
    [ "$prompt_rc" -ne 0 ] || fail "invalid prompt accepted: $flags"
    grep -qF -- "$expected" "$tmp/prompt-refusal" || fail "writer refusal omitted '$expected': $(cat "$tmp/prompt-refusal")"
done
prompt_rc=0
prompt_rr intervention --run-id run-prompts --kind other --decision approved --note request >"$tmp/prompt-refusal" 2>&1 || prompt_rc=$?
[ "$prompt_rc" -ne 0 ] || fail "other accepted prompt fields"
grep -qF -- 'prompt fields require --kind prompt' "$tmp/prompt-refusal" || fail "other refusal was not the writer's diagnostic"
[ "$(jq '.interventions | length' "$state/runs/run-prompts/run.json")" -eq 2 ] || fail "refused prompt mutated run"
pass "answered approval prompts retain decisions and commands and refuse incomplete or invalid input"
for field in decision command; do
    jq --arg field "$field" 'del(.interventions[0][$field])' "$state/runs/run-prompts/run.json" >"$tmp/incomplete-prompt.json"
    prompt_rc=0
    node "$asset_dir/validate-result-schemas.mjs" run "$tmp/incomplete-prompt.json" >"$tmp/prompt-schema-refusal" 2>&1 || prompt_rc=$?
    [ "$prompt_rc" -ne 0 ] || fail "schema accepted prompt missing $field"
    grep -qF "$field" "$tmp/prompt-schema-refusal" || fail "schema refusal omitted missing $field"
done
pass "run schema requires prompt decision and command independently of writer checks"

# Equal numbers in different repositories are different lock and dispatch identities.
node --input-type=module - "$writer" "$tmp" <<'MULTI_REPO'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdirSync, writeFileSync, readFileSync } from 'node:fs'
import { join, dirname } from 'node:path'
const [writer, tmp] = process.argv.slice(2)
process.argv[1] = tmp
const { acquireSlateLock, releaseSlateLock, assertDispatchCapacity, branchHead, runRepository, chainDigest, planGraph, planWire } = await import(writer)
const repo = join(tmp, 'multi-repo-locks')
mkdirSync(repo)
execFileSync('git', ['init', '-q', repo])
execFileSync('git', ['-C', repo, 'remote', 'add', 'origin', 'git@github.com:owner/a.git'])
process.chdir(repo)
const root = join(repo, '.git/dev-flow-v2')
const a = acquireSlateLock({ root, slate: 'a', session: 'a', issues: [7], create: true })
const b = acquireSlateLock({ root, slate: 'b', session: 'b', issues: ['owner/b#7'], create: true })
assert.deepEqual(a.issues, [7])
assert.deepEqual(b.issues, ['owner/b#7'])
assert.throws(() => acquireSlateLock({ root, slate: 'same-a', session: 'c', issues: ['OWNER/A#7'], create: true }), /already locked/)
assert.throws(() => acquireSlateLock({ root, slate: 'same-b', session: 'c', issues: ['owner/b#7'], create: true }), /already locked/)
const policy = { rigor: 'thorough', rigor_source: 'operator', caps: { challenge: 1, review: 1, integration: 1, remediation: 1, min_rounds: 1, wall_clock_min: 60 },
  breadth: { max_agent_runs: 4, max_parallel_agents: 2, max_in_flight: 2 }, strategy: 'orchestrate', strategy_source: 'operator',
  role_tiers: { orchestrator: 'apex', implementer: 'apex', challenger: 'apex', reviewer: 'frontier', integrator: 'economy' }, operator_pins: [] }
const plan = { repo: 'owner/a', base_sha: 'a'.repeat(40), policy,
  repository_bases: [{ repo: 'owner/b', base_sha: 'b'.repeat(40) }],
  dispatcher: { kind: 'interactive', parallel_cap: 2, foreman_max_parallel: null },
  issues: ['owner/a', 'owner/b'].map((repo) => ({ repo, number: 7, title: repo, url: `https://github.com/${repo}/issues/7`, verdict: 'valid', candidate_files: ['same.txt'], blocked_by: [] })),
  lanes: ['owner/a', 'owner/b'].map((repo, index) => ({ repo, base_sha: (index === 0 ? 'a' : 'b').repeat(40), issue: 7, lane: `lane-${index}`, branch: `feat/${index}`, run_id: `run-${index}`, wave: 1, fence: ['same.txt'], expansions: [] })),
  waves: [{ number: 1, issues: [7, 'owner/b#7'] }], overlaps: [] }
assert.deepEqual(planWire(planGraph(plan)), plan)
const malformed = structuredClone(plan)
malformed.issues[1].number = 'owner/b#7'
assert.throws(() => planGraph(malformed), /wire issue numbers must be integers/)
const dir = join(root, 'slates/fleet')
mkdirSync(dir, { recursive: true })
const entry = { seq: 0, prev_digest: 'genesis', at: '2026-11-01T00:00:00Z', reason: 'two repositories', plan }
entry.digest = chainDigest({ seq: entry.seq, plan, at: entry.at, reason: entry.reason }, 'genesis')
writeFileSync(join(dir, 'plan.json'), JSON.stringify({ schema: 1, slate_id: 'fleet', revisions: [entry] }))
execFileSync(process.execPath, [join(dirname(writer), 'validate-result-schemas.mjs'), 'plan', join(dir, 'plan.json')])
// Make the first issue closed, so integer-only candidate lookup refuses B.
const bin = join(tmp, 'multi-repo-bin')
mkdirSync(bin)
const log = join(tmp, 'multi-repo-gh.jsonl')
writeFileSync(join(bin, 'gh'), `#!/usr/bin/env node
const args = process.argv.slice(2)
require('node:fs').appendFileSync(${JSON.stringify(log)}, JSON.stringify(args)+'\\n')
const path = args.find((arg) => arg.startsWith('repos/owner/')) || ''
if (path.endsWith('/comments') || path.endsWith('/timeline')) console.log('[]')
else console.log(JSON.stringify({state: path.includes('/owner/a/') ? 'CLOSED' : 'OPEN', headRefOid: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', labels: [], assignees: []}))
`, { mode: 0o755 })
process.env.PATH = `${bin}:${process.env.PATH}`
assert.deepEqual(assertDispatchCapacity(root, plan, plan.lanes[1], 'fleet'), { working: 1, in_flight: 1 })
const calls = readFileSync(log, 'utf8').trim().split('\n').map(JSON.parse)
assert.ok(calls.some((args) => args[2] === 'https://github.com/owner/b/issues/7'))
assert.ok(!calls.some((args) => args[2] === 'https://github.com/owner/a/issues/7'))
// Retained lane identities must survive the same repository-qualified projection.
const retainedPlan = structuredClone(plan)
retainedPlan.retained_lanes = [{ lane: retainedPlan.lanes.pop(), policy, state: 'pending' }]
retainedPlan.issues[1].verdict = 'handed-off'
retainedPlan.issues[1].pr = 77
assert.equal(planGraph(retainedPlan).retained_lanes[0].lane.issue, 'owner/b#7')
assert.deepEqual(planWire(planGraph(retainedPlan)), retainedPlan)
console.log('PASS: repository-qualified locks and dispatch distinguish owner/a#7 from owner/b#7')

// Handoff removes the live lane while its integration run remains open.
// Resolve its latest retained assignment after retirement from the live plan.
releaseSlateLock({ root, slate: 'a', session: 'a', ownerToken: a.mintedToken })
releaseSlateLock({ root, slate: 'b', session: 'b', ownerToken: b.mintedToken })
const foreign = join(tmp, 'handed-off-foreign')
mkdirSync(foreign)
execFileSync('git', ['init', '-q', '-b', 'feat/1', foreign])
execFileSync('git', ['-C', foreign, 'remote', 'add', 'origin', 'https://github.com/owner/b'])
execFileSync('git', ['-C', foreign, '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '--allow-empty', '-m', 'foreign head'])
const head = execFileSync('git', ['-C', foreign, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim()
const latest = structuredClone(plan)
const reassignment = { seq: 1, prev_digest: entry.digest, at: entry.at, reason: 'confirmed lane assignment', plan: latest }
reassignment.digest = chainDigest({ seq: reassignment.seq, plan: latest, at: reassignment.at, reason: reassignment.reason }, entry.digest)
writeFileSync(join(dir, 'plan.json'), JSON.stringify({ schema: 1, slate_id: 'fleet', revisions: [entry, reassignment] }))
const lock = acquireSlateLock({ root, slate: 'fleet', session: 'fleet', create: true })
const runDir = join(root, 'runs/run-1')
mkdirSync(runDir, { recursive: true })
writeFileSync(join(runDir, 'owner-slate'), 'fleet\n')
writeFileSync(join(runDir, 'run.json'), JSON.stringify({ run_id: 'run-1', outcome: null }))
const binding = { version: 1, run_id: 'run-1', branch: 'feat/1', repo: 'owner/b', repo_root: foreign }
writeFileSync(join(runDir, 'branch.json'), JSON.stringify(binding))
assert.equal(runRepository(runDir), foreign)
assert.deepEqual(branchHead(runDir), { branch: 'feat/1', repoRoot: foreign, head })
execFileSync(process.execPath, [join(dirname(writer), 'plan-revise.mjs'), 'handoff', '--slate', 'fleet',
  '--session', 'fleet', '--owner-token', lock.mintedToken, '--issue', '7', '--repo', 'owner/b', '--pr', '123',
  '--check-result', join(tmp, 'retained-gate.json'),
  '--reason', 'foreign integration handoff'])
const handedOff = JSON.parse(readFileSync(join(dir, 'plan.json'))).revisions.at(-1).plan
assert.ok(!handedOff.lanes.some((lane) => lane.run_id === 'run-1'))
assert.equal(JSON.parse(readFileSync(join(runDir, 'run.json'))).outcome, null)
assert.equal(runRepository(runDir), foreign)
assert.deepEqual(branchHead(runDir), { branch: 'feat/1', repoRoot: foreign, head })
// A fresh run appears only in retained_lanes, with no older live assignment.
const document = JSON.parse(readFileSync(join(dir, 'plan.json')))
const freshPlan = structuredClone(document.revisions.at(-1).plan)
freshPlan.retained_lanes[0].lane.run_id = 'run-foreign-fresh'
const prior = document.revisions.at(-1)
const freshRevision = { seq: prior.seq + 1, prev_digest: prior.digest, at: prior.at, reason: 'fresh retained fix run', plan: freshPlan }
freshRevision.digest = chainDigest({ seq: freshRevision.seq, plan: freshPlan, at: freshRevision.at, reason: freshRevision.reason }, prior.digest)
document.revisions.push(freshRevision)
writeFileSync(join(dir, 'plan.json'), JSON.stringify(document))
const freshDir = join(root, 'runs/run-foreign-fresh')
mkdirSync(freshDir)
writeFileSync(join(freshDir, 'owner-slate'), 'fleet\n')
writeFileSync(join(freshDir, 'run.json'), JSON.stringify({ run_id: 'run-foreign-fresh', outcome: null }))
writeFileSync(join(freshDir, 'branch.json'), JSON.stringify({ ...binding, run_id: 'run-foreign-fresh' }))
assert.equal(runRepository(freshDir), foreign)
assert.deepEqual(branchHead(freshDir), { branch: 'feat/1', repoRoot: foreign, head })
console.log('PASS: fresh foreign retained run resolves branchHead from retained assignment')
execFileSync('git', ['-C', foreign, 'remote', 'set-url', 'origin', 'https://github.com/owner/wrong'])
assert.throws(() => runRepository(runDir), /origin does not match/)
assert.throws(() => branchHead(runDir), /origin does not match/)
console.log('PASS: foreign runRepository and branchHead retain the latest validated assignment after plan-revise handoff')
MULTI_REPO

no_candidates "suite"
echo "test-run-record: all cases passed"

# Replay the genuine attempt-two authority before later carry captures changed
# the frontier. The retained ruling files and checker surfaces are unchanged.
strict_record="$state/runs/run-integrator/strict-fixture-run.json"
jq --arg digest "$carry_attach_digest" '
  .interventions |= (reduce .[] as $item ([];
    if any(.[]; (.note // "") | contains($digest)) then . else . + [$item] end))
' "$state/runs/run-integrator/run.json" >"$strict_record"
strict_validator="$fixture_support/assets/validate-result-schemas.mjs"
strict_common=(integrator "$carry_pass" --receipt --run-id run-integrator --initiated-by human --known-ids "$tmp/integration-known-ids.json")
strict_record_args=(--integrator-record "$strict_record")
strict_state_args=(--codex-state "$carry_auth_state")
strict_repo_args=(--codex-repo-dir "$repo")
(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
    node "$strict_validator" "${strict_common[@]}" "${strict_record_args[@]}" "${strict_state_args[@]}" "${strict_repo_args[@]}") >/dev/null || fail "documented non-null invocation failed"
for missing in record state repo; do
    args=("${strict_common[@]}")
    [[ "$missing" == record ]] || args+=("${strict_record_args[@]}")
    [[ "$missing" == state ]] || args+=("${strict_state_args[@]}")
    [[ "$missing" == repo ]] || args+=("${strict_repo_args[@]}")
    case "$missing" in
    record) flag=--integrator-record ;;
    state) flag=--codex-state ;;
    repo) flag=--codex-repo-dir ;;
    esac
    strict_rc=0
    strict_output="$(cd "$repo" && PATH="$capture_bin:$PATH" CAPTURE_CLEAN=1 CAPTURE_HEAD="$integration_head" CAPTURE_BASE="$capture_base" \
        node "$strict_validator" "${args[@]}" 2>&1)" || strict_rc=$?
    [ "$strict_rc" -eq 2 ] || fail "missing $flag returned $strict_rc: $strict_output"
    grep -Fxq -- "validate-result-schemas: --receipt requires $flag for kind integrator" <<<"$strict_output" || fail "missing $flag was not named: $strict_output"
done
pass "documented strict non-null invocation and missing context"

# Takeover is an authorized append after terminal failure, never a reopen.
(
    repo="$tmp/takeover-repo"
    git init -q -b main "$repo"
    git -C "$repo" remote add origin https://github.com/o/r
    state="$repo/.git/dev-flow-v2"
    new_record run-takeover
    write_plan source 77:run-takeover
    printf 'source\n' >"$state/runs/run-takeover/owner-slate"
    TAKEOVER_RECORD="$state/runs/run-takeover/run.json" PLAN_WRITER="$writer" node --input-type=module <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const { chainDigest } = await import(process.env.PLAN_WRITER)
const file = process.env.TAKEOVER_RECORD
const r = JSON.parse(readFileSync(file))
r.stage_transitions = ['kickoff', 'claim', 'implement', 'verify', 'security', 'integration'].map((stage) => ({stage, entered_at:r.started_at, exit:'tooling blocker'}))
r.pr = {number:42, url:'https://github.com/o/r/pull/42'}
const content = { ...r.pr, bound_at:r.started_at }
r.pr_bindings = [{seq:0, ...content, prev_digest:'genesis', digest:chainDigest(content, 'genesis')}]
const outcome = {outcome:'escalated', at:'2026-01-01T00:01:00Z'}
r.outcome = outcome.outcome
r.outcome_transitions = [{seq:0, ...outcome, prev_digest:'genesis', digest:chainDigest(outcome,'genesis')}]
writeFileSync(file, JSON.stringify(r))
NODE
    original="$tmp/takeover-original.json"
    cp "$state/runs/run-takeover/run.json" "$original"
    acquire recovery bob --issues 77
    tk() {
        (cd "$repo" && node "$writer" "$@" --slate recovery --session bob --owner-token "$(token_for recovery)" --run-id run-takeover --number 42 --url https://github.com/o/r/pull/42)
    }
    expect_refused 'promotion without takeover' 'requires the recorded taking-over' tk takeover-promote --head "$head_sha" --fingerprint fp --gate "$gate_document"
    tk takeover --actor orchestrator-bob --reason 'tooling blocker' --at 2026-01-01T00:02:00Z >/dev/null
    cp "$state/runs/run-takeover/run.json" "$tmp/takeover-started.json"
    tk takeover --actor orchestrator-bob --reason 'tooling blocker' >/dev/null
    cmp -s "$state/runs/run-takeover/run.json" "$tmp/takeover-started.json" || fail 'takeover retry changed history'
    expect_refused 'conflicting reason' 'conflicting takeover retry' tk takeover --actor orchestrator-bob --reason other
    expect_refused 'backdated promotion' 'timestamp must not precede' tk takeover-promote --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:01:30Z
    expect_refused 'wrong gate head' 'same head and fingerprint' tk takeover-promote --head bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb --fingerprint fp --gate "$gate_document"
    tk takeover-promote --check --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:03:00Z >/dev/null
    cmp -s "$state/runs/run-takeover/run.json" "$tmp/takeover-started.json" || fail 'takeover precheck wrote state'
    tk takeover-promote --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:03:00Z >/dev/null
    cp "$state/runs/run-takeover/run.json" "$tmp/takeover-promoted.json"
    tk takeover-promote --head "$head_sha" --fingerprint fp --gate "$gate_document" >/dev/null
    cmp -s "$state/runs/run-takeover/run.json" "$tmp/takeover-promoted.json" || fail 'promotion retry changed history'
    expect_refused 'conflicting promotion time' 'conflicting takeover retry' tk takeover-promote --head "$head_sha" --fingerprint fp --gate "$gate_document" --at 2026-01-01T00:04:00Z
    diff -u <(jq -S . "$original") <(jq -S 'del(.takeover_history)' "$state/runs/run-takeover/run.json") || fail 'takeover rewrote original lane record'
    [ "$(cat "$state/runs/run-takeover/owner-slate")" = source ] || fail 'takeover transferred owner-slate'
    cp "$original" "$state/runs/run-takeover/run.json"
    expect_refused 'wrong bound PR' 'bound PR' bash -c 'cd "$1" && node "$2" takeover --slate recovery --session bob --owner-token "$3" --run-id run-takeover --number 99 --url https://github.com/o/r/pull/99 --actor bob --reason blocker' _ "$repo" "$writer" "$(token_for recovery)"
    for outcome in null abandoned ready-for-review capped; do
        # Keep the original record valid while varying the original outcome.
        OUTCOME="$outcome" INPUT="$original" OUTPUT="$state/runs/run-takeover/run.json" PLAN_WRITER="$writer" node --input-type=module <<'NODE'
import {readFileSync,writeFileSync} from 'node:fs'
const {chainDigest}=await import(process.env.PLAN_WRITER)
const r=JSON.parse(readFileSync(process.env.INPUT))
r.outcome=process.env.OUTCOME==='null'?null:process.env.OUTCOME
const c={outcome:r.outcome,at:'2026-01-01T00:01:00Z'}
r.outcome_transitions=r.outcome?[{seq:0,...c,prev_digest:'genesis',digest:chainDigest(c,'genesis')}]:[]
if(r.outcome==='ready-for-review')r.promotion={head:'a'.repeat(40),promoted_at:c.at,gate_fingerprint:'fp'}
writeFileSync(process.env.OUTPUT,JSON.stringify(r))
NODE
        if [ "$outcome" = capped ]; then
            tk takeover --actor bob --reason blocker --at 2026-01-01T00:02:00Z >/dev/null
        else
            expect_refused "ineligible $outcome" 'escalated or capped' tk takeover --actor bob --reason blocker
        fi
    done
    cp "$original" "$state/runs/run-takeover/run.json"
    expect_refused 'wrong owner token' 'token does not match' bash -c 'cd "$1" && node "$2" takeover --slate recovery --session bob --owner-token wrong --run-id run-takeover --number 42 --url https://github.com/o/r/pull/42 --actor bob --reason blocker' _ "$repo" "$writer"
    acquire recovery-other charlie --issues 88
    expect_refused 'unrelated issue scope' 'same qualified issue' bash -c 'cd "$1" && node "$2" takeover --slate recovery-other --session charlie --owner-token "$3" --run-id run-takeover --number 42 --url https://github.com/o/r/pull/42 --actor charlie --reason blocker' _ "$repo" "$writer" "$(token_for recovery-other)"
    expect_refused 'different session' 'locked by session bob' bash -c 'cd "$1" && node "$2" takeover --slate recovery --session eve --owner-token "$3" --run-id run-takeover --number 42 --url https://github.com/o/r/pull/42 --actor eve --reason blocker' _ "$repo" "$writer" "$(token_for recovery)"
    pass 'terminal takeover preserves original history, authorizes owner, binds PR and exact gate, and retries idempotently'
)

# The production transition commits before a failed GitHub label write. Its
# independent reconcile command repairs the mirror without rewriting run.json.
(
    projection_run=run-stage-labels
    new_run "$projection_run"
    PLAN_ISSUE_ORIGIN=https://github.com/example/repo write_plan stage-projection 900038:run-stage-labels
    acquire stage-projection alice --issues 900038
    projection_record="$state/runs/$projection_run/run.json"
    projection_labels="$tmp/projection-labels.json"
    printf '["stage:review"]\n' >"$projection_labels"
    (
        cd "$repo"
        RUN_RECORD_STAGE_STATE="$projection_labels" RUN_RECORD_STAGE_RUN="$projection_record" RUN_RECORD_STAGE_FAIL=1 \
            RUN_RECORD_OWNER_TOKEN="$(token_for stage-projection)" node "$writer" transition \
            --slate stage-projection --session alice --run-id "$projection_run" --stage claim \
            --exit resolved --at 2026-01-01T00:01:00Z >"$tmp/projection.out" 2>"$tmp/projection.err"
    ) || fail 'a failed label write refused the committed transition'
    [ "$(cat "$projection_labels.observed")" = claim ] || fail 'label write ran before the transition committed'
    grep -Fq 'record committed; projection failed' "$tmp/projection.err" || fail 'failed label write was not reported with recovery guidance'
    jq -e '.stage_transitions[-1].stage == "claim"' "$projection_record" >/dev/null || fail 'label failure lost the transition'
    jq -e '. == ["stage:review"]' "$projection_labels" >/dev/null || fail 'failed write unexpectedly changed the mirror'
    cp "$projection_record" "$tmp/projection-committed.json"
    RUN_RECORD_STAGE_STATE="$projection_labels" RUN_RECORD_STAGE_RUN="$projection_record" \
        node "$asset_dir/stage-labels.mjs" reconcile --record "$(dirname "$projection_record")" >/dev/null || fail 'reconcile did not repair failed stage-label write'
    jq -e '. == []' "$projection_labels" >/dev/null || fail 'claim reconcile retained a stale stage label'
    cmp -s "$projection_record" "$tmp/projection-committed.json" || fail 'reconcile rewrote the committed run record'
    pass 'transition commits before failed label write; independent reconcile repairs labels and preserves record bytes'
)

# Stage advance compare-and-swap (harmon-devkit#958): an advance out of
# challenge or review is bound to the active generation, the open from-stage
# and the exact bytes of the run.json its verdict was computed from.
(
    adv=run-advance
    new_run "$adv"
    write_plan s-advance 900958:run-advance
    acquire s-advance alice
    adv_dir="$state/runs/$adv"
    adv_run="$adv_dir/run.json"
    adv_pointer="$(pointer_for_run "$adv")"
    printf '{"branch":"fixture-%s"}\n' "$adv" >"$adv_dir/branch.json"
    aw() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-advance)" node "$writer" "$@" --slate s-advance --session alice --run-id "$adv") </dev/null; }
    adv_digest() {
        printf 'sha256:%s' "$(sha256_file "$adv_run")"
        return 0
    }
    minute=1
    for stage in claim implement verify challenge; do
        aw transition --stage "$stage" --exit fixture --at "2026-01-01T00:0${minute}:00Z" >/dev/null
        minute=$((minute + 1))
    done
    cp "$adv_run" "$tmp/advance-open.json"
    d0="$(adv_digest)"
    bind=(--from-stage challenge --record-digest "$d0" --generation 1)
    at=2026-01-01T00:10:00Z

    # The binding is required for an advance and all-or-nothing.
    expect_usage 'unbound advance' '--from-stage, --record-digest and --generation together' \
        aw transition --stage review --exit converged --at "$at"
    expect_usage 'partial binding' '--from-stage, --record-digest and --generation together' \
        aw transition --stage review --exit converged --at "$at" --from-stage challenge
    expect_usage 'malformed digest' '--record-digest must be sha256' \
        aw transition --stage review --exit converged --at "$at" --from-stage challenge --record-digest "$(sha256_file "$adv_run")" --generation 1
    expect_usage 'binding on another command' 'apply only to transition' \
        aw intervention --kind other --note x --at "$at" --generation 1
    cmp -s "$adv_run" "$tmp/advance-open.json" || fail 'a usage error changed the record'
    pass 'advance out of challenge requires --from-stage, --record-digest and --generation together'

    # Every stale binding refuses before canonical replacement.
    cp "$adv_pointer" "$tmp/advance-pointer.json"
    while IFS='|' read -r label pattern mutate args; do
        eval "$mutate"
        read -r -a extra <<<"$args"
        expect_refused "$label" "$pattern" aw transition --stage review --exit converged --at "$at" "${extra[@]}"
        cp "$tmp/advance-pointer.json" "$adv_pointer"
        printf '{"branch":"fixture-%s"}\n' "$adv" >"$adv_dir/branch.json"
        cmp -s "$adv_run" "$tmp/advance-open.json" || fail "$label: refusal changed the record"
        no_candidates "$label"
    done <<ROWS
stale generation|a stale generation cannot advance|:|--from-stage challenge --record-digest $d0 --generation 2
superseded run|a superseded run cannot advance|jq '.run_id = "run-other"' "\$tmp/advance-pointer.json" >"\$adv_pointer"|--from-stage challenge --record-digest $d0 --generation 1
retired pointer|active run pointer not found|rm "\$adv_pointer"|--from-stage challenge --record-digest $d0 --generation 1
unbound branch|cannot prove the active generation|rm "\$adv_dir/branch.json"|--from-stage challenge --record-digest $d0 --generation 1
wrong from-stage|run is in stage challenge, not review|:|--from-stage review --record-digest $d0 --generation 1
moved record|changed since the advance was computed|:|--from-stage challenge --record-digest sha256:$(printf '0%.0s' {1..64}) --generation 1
ROWS
    pass 'stale generation, superseded or unbound run, wrong from-stage and moved record refuse before replacement'

    # An upward override recorded after the verdict's read moves the digest:
    # the stale advance refuses and the override survives.
    aw intervention --kind other --note 'upward override: one more challenge pass (maintainer)' --at 2026-01-01T00:09:00Z >/dev/null
    cp "$adv_run" "$tmp/advance-override.json"
    expect_refused 'advance over an override' 'changed since the advance was computed' \
        aw transition --stage review --exit converged --at "$at" "${bind[@]}"
    cmp -s "$adv_run" "$tmp/advance-override.json" || fail 'refused advance rewrote the overridden record'
    jq -e '.stage_transitions[-1].stage == "challenge" and (.interventions[-1].note | startswith("upward override"))' "$adv_run" >/dev/null ||
        fail 'upward override was lost'
    pass 'an upward override recorded after the read refuses the stale advance and is preserved'

    # Two writers that read the same record race; exactly one publishes. A
    # retry of the same command (same exit and --at) adopts, anything else refuses.
    while IFS='|' read -r label exit_b at_b loser_rc; do
        cp "$tmp/advance-override.json" "$adv_run"
        d1="$(adv_digest)"
        race=(--from-stage challenge --record-digest "$d1" --generation 1)
        aw transition --stage review --exit converged-a --at "$at" "${race[@]}" >"$tmp/race-a.out" 2>&1 &
        pid_a=$!
        aw transition --stage review --exit "$exit_b" --at "$at_b" "${race[@]}" >"$tmp/race-b.out" 2>&1 &
        pid_b=$!
        rc_a=0 rc_b=0
        wait "$pid_a" || rc_a=$?
        wait "$pid_b" || rc_b=$?
        jq -e '[.stage_transitions[] | select(.stage == "review")] | length == 1' "$adv_run" >/dev/null ||
            fail "$label: race published more than one advance"
        jq -e '[.receipts[] | select(.kind == "transition" and .stage == "review")] | length == 1' "$adv_run" >/dev/null ||
            fail "$label: race published more than one transition receipt"
        published="$(jq -r '"\(.stage_transitions[-2].exit)@\(.stage_transitions[-1].entered_at)"' "$adv_run")"
        if [ "converged-a@$at" = "$exit_b@$at_b" ]; then
            # Identical writers are indistinguishable: both succeed, one adopts.
            [ "$rc_a" -eq 0 ] && [ "$rc_b" -eq 0 ] || fail "$label: identical writers exited $rc_a/$rc_b"
            [ "$(cat "$tmp/race-a.out" "$tmp/race-b.out" | grep -cF 'no change (already recorded)')" -eq 1 ] ||
                fail "$label: exactly one identical writer must adopt the other's advance"
        else
            if [ "$published" = "converged-a@$at" ]; then win=$rc_a lose=$rc_b out="$tmp/race-b.out"; else win=$rc_b lose=$rc_a out="$tmp/race-a.out"; fi
            [ "$published" = "converged-a@$at" ] || [ "$published" = "$exit_b@$at_b" ] || fail "$label: published $published"
            [ "$win" -eq 0 ] || fail "$label: the published writer reported $win"
            [ "$lose" -eq "$loser_rc" ] || fail "$label: the other writer exited $lose, expected $loser_rc: $(cat "$out")"
        fi
        no_candidates "$label"
    done <<ROWS
different verdicts|converged-b|$at|1
duplicate advance at another time|converged-a|2026-01-01T00:11:00Z|1
identical retry|converged-a|$at|0
ROWS
    pass 'concurrent writers on one record publish exactly one advance; only an identical retry adopts'

    # Retrying the landed advance is a no-op; the next advance needs a fresh read.
    cp "$adv_run" "$tmp/advance-landed.json"
    aw transition --stage review --exit converged-a --at "$at" --from-stage challenge --record-digest "$d1" --generation 1 >"$tmp/retry.out"
    grep -Fq 'no change (already recorded)' "$tmp/retry.out" || fail 'landed advance retry was not adopted'
    cmp -s "$adv_run" "$tmp/advance-landed.json" || fail 'adopted retry rewrote the record'
    # A replay with a defaulted --at is refused, never adopted: the default is
    # the current second, which a concurrent advance can share (#2437).
    expect_refused 'replay without --at' 'adopts it only with the explicit --at' \
        aw transition --stage review --exit converged-a --from-stage challenge --record-digest "$d1" --generation 1
    cmp -s "$adv_run" "$tmp/advance-landed.json" || fail 'a refused replay without --at rewrote the record'
    aw transition --stage implement --exit 'fix round' --at 2026-01-01T00:12:00Z >/dev/null ||
        fail 'review -> implement (a fix dispatch) required an advance binding'
    pass 'a landed advance adopts only on a retry with its explicit --at; a fix dispatch out of review needs no binding'
)

# Upward overrides (harmon-devkit#2437): bound to the open stage and its next
# unadjudicated round within the recorded cap, once, and outstanding until
# that round is adjudicated; no transition leaves the stage while one is.
(
    ov=run-override
    # Use the isolated tools repository's committed policy and real branch.
    repo="$tool_root"
    state="$repo/.git/dev-flow-v2"
    git -C "$repo" branch "fixture-$ov" HEAD
    new_run "$ov"
    write_plan s-override 902437:run-override
    acquire s-override alice
    ov_dir="$state/runs/$ov"
    ov_run="$ov_dir/run.json"
    printf '{"branch":"fixture-%s"}\n' "$ov" >"$ov_dir/branch.json"
    node "$asset_dir/devflow-policy.mjs" resolve --policy "$repo/.devflow.toml" --registry "$repo/agent-registry.json" \
        --taskfile-dir "$source_root" --rigor standard --json >"$tmp/ov-policy.json"
    cp "$tmp/ov-policy.json" "$ov_dir/policy.json"
    ow() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-override)" node "$writer" "$@" --slate s-override --session alice --run-id "$ov") </dev/null; }
    minute=1
    for stage in claim implement verify challenge; do
        ow transition --stage "$stage" --exit fixture --at "2026-01-01T00:0${minute}:00Z" >/dev/null
        minute=$((minute + 1))
    done
    cp "$ov_run" "$tmp/override-open.json"
    request=(upward-override --actor maintainer --instruction 'one more challenge pass' --at 2026-01-01T00:06:00Z)
    override=("${request[@]}" --policy .devflow.toml --merge-base-policy .devflow.toml)
    expect_usage 'override of a non-confidence stage' '--stage must be challenge or review' ow "${override[@]}" --stage verify --round 2
    expect_usage 'override without a round' '--round must be a positive integer' ow "${override[@]}" --stage challenge --round 0
    # Only a converged stage is overridden upward: never before its first
    # adjudicated round.
    expect_refused 'override before any adjudicated round' 'has no adjudicated round' ow "${override[@]}" --stage challenge --round 1
    cmp -s "$ov_run" "$tmp/override-open.json" || fail 'a refused round-1 override changed the record'
    adjudicate "$ov" defer
    while IFS='|' read -r label pattern mutate args; do
        eval "$mutate"
        read -r -a extra <<<"$args"
        expect_refused "$label" "$pattern" ow "${override[@]}" "${extra[@]}"
        cp "$tmp/ov-policy.json" "$ov_dir/policy.json"
        cmp -s "$ov_run" "$tmp/override-open.json" || fail "$label: refusal changed the record"
    done <<'ROWS'
stage not open|is not the run's open stage|:|--stage review --round 2
not the next round|next unadjudicated challenge round, 2|:|--stage challenge --round 3
above the cap|record a cap authorization (authorize-cap) instead|printf '{"rounds":{"challenge":1,"review":1}}\n' >"$ov_dir/policy.json"|--stage challenge --round 2
ROWS
    expect_refused 'adjudication filename without a converged verdict' 'converged' ow "${override[@]}" --stage challenge --round 2
    rm "$ov_dir/adjudications/challenge-r1.json"
    head="$(git -C "$repo" rev-parse HEAD)"
    jq --arg id "$ov" --arg head "$head" '
        .run.run_id = $id | .head = $head | .payload.reviewed_head = $head | .producer.tier = "apex"
        | .produced_at = "2026-01-01T00:05:00Z"
    ' "$repo/ai/schemas/fixtures/result.challenger.schema/valid/empty-findings.json" >"$tmp/ov-pass.json"
    jq -n --arg id "$ov" --arg head "$head" \
        '{schema:2,run_id:$id,stage:"challenge",round:1,reviewed_head:$head,adjudications:[]}' >"$tmp/ov-adj.json"
    # Exercise the writer under a resolved two-slot policy in this isolated
    # fixture, then restore the original override scenario.
    primary="$(jq -r '.payload.finder' "$tmp/ov-pass.json")"
    jq --arg primary "$primary" '.policy_schema_version = 3 | .run.breadth = {
        challenge_selected: {value: [$primary, "other"]}, challenge_finders: {value: 2},
        on_shortfall: {value: "disclose"}
    }' "$tmp/ov-policy.json" >"$ov_dir/policy.json"
    failed_slot=(slot-failure --stage challenge --round 1 --head "$head")
    expect_refused 'duplicate failure cannot stand for both slots' 'duplicate slot' ow "${failed_slot[@]}" --slot other,other
    expect_refused 'unknown slot in batch' 'not a configured challenge finder' ow "${failed_slot[@]}" --slot other,extra
    cmp -s "$ov_run" "$tmp/override-open.json" || fail 'a refused failure batch left pending evidence'
    ow "${failed_slot[@]}" --slot "$primary,other" >/dev/null
    ow "${failed_slot[@]}" --slot "other,$primary" >/dev/null
    jq -e --arg head "$head" --arg primary "$primary" '
        (.slot_failures | map(.slot)) == [$primary, "other"] and
        all(.slot_failures[]; .head == $head and .reason == "finder_unavailable")
    ' "$ov_run" >/dev/null || fail 'all-unavailable round was not recorded exactly once'
    expect_refused 'retry after all finders failed' 'exhausted' ow receipt --pass "$tmp/ov-pass.json"
    cp "$tmp/override-open.json" "$ov_run"
    # A failure before any receipt cannot pin a still-pending round to an old head.
    moved="$(git -C "$repo" -c user.name=t -c user.email=t@t commit-tree "$head^{tree}" -p "$head" -m 'other finder head')"
    moved_slot=(slot-failure --stage challenge --round 1 --head "$moved")
    git -C "$repo" update-ref "refs/heads/fixture-$ov" "$moved" "$head"
    expect_refused 'partial failure before any receipt' 'all configured slots' ow "${moved_slot[@]}" --slot other
    cmp -s "$ov_run" "$tmp/override-open.json" || fail 'a partial failure pinned the round'
    git -C "$repo" update-ref "refs/heads/fixture-$ov" "$head" "$moved"
    expect_refused 'unavailable batch on stale head' 'current head' ow "${moved_slot[@]}" --slot "$primary,other"
    ow receipt --pass "$tmp/ov-pass.json" >/dev/null
    cp "$ov_run" "$tmp/ov-one-pass.json"
    git -C "$repo" update-ref "refs/heads/fixture-$ov" "$moved" "$head"
    expect_refused 'failure cannot mix heads with receipt' 'current head' ow "${moved_slot[@]}" --slot other
    cmp -s "$ov_run" "$tmp/ov-one-pass.json" || fail 'a refused failure changed the receipted round'
    git -C "$repo" update-ref "refs/heads/fixture-$ov" "$head" "$moved"
    pass 'without receipts, failures are atomic and cannot strand a pending round after a head move'
    expect_refused 'pending finder' 'no slot_failures record' ow adjudicate --file "$tmp/ov-adj.json"
    expect_refused 'failure contradicts pass' 'already has a receipted pass' ow "${failed_slot[@]}" --slot "$primary"
    expect_refused 'unselected failure' 'not a configured challenge finder' ow "${failed_slot[@]}" --slot extra
    expect_refused 'stale slot failure' 'current head' ow slot-failure --stage challenge --round 1 --slot other --head "$(printf '%040d' 1)"
    ow "${failed_slot[@]}" --slot other >/dev/null
    ow "${failed_slot[@]}" --slot other >/dev/null
    jq -e --arg head "$head" '.slot_failures == [{stage:"challenge",round:1,slot:"other",reason:"finder_unavailable",head:$head}]' "$ov_run" >/dev/null ||
        fail 'terminal failure was dropped or recorded twice'
    jq '.payload.finder = "other" | .payload.slot = "other"' "$tmp/ov-pass.json" >"$tmp/ov-late.json"
    expect_refused 'late contradictory pass' 'already recorded as failed' ow receipt --pass "$tmp/ov-late.json"
    expect_refused "disclosed shortfall still owes adjudication" "receipted but not adjudicated" \
        ow directive --kind stop-stage --to-stage review --actor maintainer --source fixture --instruction "stop challenge" --head "$head"
    cp "$ov_dir/policy.json" "$tmp/ov-disclose.json"
    jq '.run.breadth.on_shortfall.value = "refuse"' "$tmp/ov-disclose.json" >"$ov_dir/policy.json"
    expect_refused 'refused shortfall' 'finder_unavailable' ow adjudicate --file "$tmp/ov-adj.json"
    cp "$tmp/ov-disclose.json" "$ov_dir/policy.json"
    ow adjudicate --file "$tmp/ov-adj.json" >/dev/null
    cmp -s "$ov_dir/adjudications/challenge-r1.json" "$tmp/ov-adj.json" || fail 'disclosed shortfall did not adjudicate'
    pass 'only a disclosed terminal failure with a completed pass permits a short round'
    rm "$ov_dir/adjudications/challenge-r1.json"
    cp "$tmp/ov-one-pass.json" "$ov_run"
    cp "$tmp/ov-policy.json" "$ov_dir/policy.json"
    ow adjudicate --file "$tmp/ov-adj.json" >/dev/null
    # Weaken only divergence detection. The retained round caps still match.
    sed '/^\[convergence\]$/,/^\[/s/count_rising", increases = 2/count_rising", increases = 9/' \
        "$repo/.devflow.toml" >"$tmp/weaker.toml"
    cmp -s "$repo/.devflow.toml" "$tmp/weaker.toml" && fail 'fixture did not weaken convergence'
    expect_usage 'unbound candidate policy' 'exactly one of --merge-base-policy' \
        ow "${request[@]}" --stage challenge --round 2 --policy "$tmp/weaker.toml"
    expect_usage 'conflicting merge-base inputs' 'exactly one of --merge-base-policy' \
        ow "${override[@]}" --stage challenge --round 2 --merge-base-policy-absent
    pass 'override requires an explicit merge-base choice even when round caps match'
    touch "$repo/.git/info/grafts"
    expect_refused 'override with grafts' 'grafted history' ow "${override[@]}" --stage challenge --round 2
    rm "$repo/.git/info/grafts"
    # One governing invocation must see the writer's refreshed ledger and
    # the same policy inputs as record-pass, even on an otherwise clean round.
    cat >"$tmp/override-engine.mjs" <<'JS'
import { existsSync, writeFileSync } from 'node:fs'
import assert from 'node:assert/strict'
const args = process.argv.slice(2)
const value = (key) => args[args.indexOf(key) + 1]
writeFileSync(import.meta.filename + '.called', '', { flag: 'wx' })
assert.ok(args.includes('--verification-only'))
assert.equal(value('--rigor'), 'standard')
assert.equal(value('--merge-base-policy'), value('--policy'))
assert.equal(value('--repo-root'), process.cwd())
for (const key of ['--history', '--heads']) assert.ok(existsSync(value(key)))
console.log(JSON.stringify({ stage: 'challenge', outcome: 'continue', action: 'dispatch', reason: 'governing_engine' }))
JS
    expect_refused 'override under a different governing engine' 'continue/governing_engine' \
        ow "${override[@]}" --stage challenge --round 2 --exit-engine "$tmp/override-engine.mjs" \
        --repo-root "$repo" --rigor deep
    ow "${override[@]}" --stage challenge --round 2 >/dev/null || fail 'the upward override was not recorded'
    jq -e '.upward_overrides == [{stage: "challenge", round: 2, actor: "maintainer", instruction: "one more challenge pass", at: "2026-01-01T00:06:00Z"}]' "$ov_run" >/dev/null ||
        fail 'the upward override was not recorded bound to its stage and round'
    # It is also a human touchpoint the retro and dev-flow stats count.
    jq -e '.interventions[-1] == {kind: "other", at: "2026-01-01T00:06:00Z", note: "upward override: challenge round 2 (maintainer): one more challenge pass"}' "$ov_run" >/dev/null ||
        fail 'the upward override did not record its kind:other intervention'
    expect_refused 'duplicate override' 'already has an upward override' ow "${override[@]}" --stage challenge --round 2
    pass 'an upward override follows an adjudicated round, binds the open stage, its next round and cap headroom, once, with its intervention'

    cp "$ov_run" "$tmp/override-recorded.json"
    binding=()
    while IFS= read -r line; do binding+=("$line"); done < <(bind_advance "$ov" challenge)
    expect_refused 'advance over an outstanding override' 'upward override of challenge round 2 (maintainer) is outstanding' \
        ow transition --stage review --exit converged --at 2026-01-01T00:07:00Z "${binding[@]}"
    # An unbound fix dispatch would otherwise walk the run past the owed pass.
    expect_refused 'fix dispatch over an outstanding override' 'upward override of challenge round 2 (maintainer) is outstanding' \
        ow transition --stage implement --exit 'fix round' --at 2026-01-01T00:07:00Z
    cmp -s "$ov_run" "$tmp/override-recorded.json" || fail 'a refused transition rewrote the overridden record'
    no_candidates 'transition over an outstanding override'
    pass 'no transition, bound advance or unbound fix dispatch, leaves a stage while its upward override is outstanding'
    withdraw=(revoke-upward-override --stage challenge --round 2 --actor supervisor --instruction 'withdraw mistaken extra pass')
    revoke=("${withdraw[@]}" --grant-at 2026-01-01T00:06:00Z)
    expect_usage 'unnamed revocation' '--grant-at' ow "${withdraw[@]}"
    expect_refused 'wrong grant' 'no outstanding' ow "${withdraw[@]}" --grant-at 2026-01-01T00:05:00Z
    expect_refused 'backdated revocation' 'before the override' ow "${revoke[@]}" --at 2026-01-01T00:05:00Z
    ow "${revoke[@]}" --at 2026-01-01T00:07:00Z >/dev/null
    jq -e '.upward_overrides[0] | .actor == "maintainer" and .revocation ==
        {actor:"supervisor", instruction:"withdraw mistaken extra pass", at:"2026-01-01T00:07:00Z"}' "$ov_run" >/dev/null ||
        fail 'revocation lost the grant or its attribution'
    expect_refused 'ambiguous grant timestamp' 'distinct --at' ow "${override[@]}" --stage challenge --round 2
    ow upward-override --policy .devflow.toml --merge-base-policy .devflow.toml --stage challenge --round 2 --actor maintainer \
        --instruction 'corrected request' --at 2026-01-01T00:08:00Z >/dev/null
    cp "$ov_run" "$tmp/regranted.json"
    ow "${revoke[@]}" >/dev/null
    cmp -s "$ov_run" "$tmp/regranted.json" || fail 'replaying withdrawal of A changed grant B'
    jq -e '.upward_overrides | length == 2 and .[0].revocation != null and .[1].revocation == null' "$ov_run" >/dev/null ||
        fail 'grant B is not active after replay'
    ow "${withdraw[@]}" --grant-at 2026-01-01T00:08:00Z --at 2026-01-01T00:09:00Z >/dev/null
    pass 'a replay naming the withdrawn grant leaves its replacement intact'
    expect_refused 'old binding after revocation' 'changed since the advance was computed' \
        ow transition --stage review --exit converged --at 2026-01-01T00:10:00Z "${binding[@]}"
    advance_bound "$ov" challenge ow transition --stage review --exit converged --at 2026-01-01T00:10:00Z >/dev/null
    pass 'an attributed revocation preserves the grant and permits a newly bound advance'
)

# The advance holds the monitor's pointer lock from its generation check
# through publication (harmon-devkit#2437). The lock is dev-flow-monitor.sh's
# own protocol, so each language waits on the other's live owner and breaks
# the other's dead one; these cases pin the two copies together.
# monitor_stamp PID PRINTED_START [BOOT_IDENTITY] (none: a stamp from before harmon-devkit#2563)
monitor_stamp() { printf '%s|%s|%s|n%s.fixture%s|%s\n' "$1" "$(hostname)" "$(id -u)" "$1" "${3:+.$3}" "$2"; }
boot_identity() {
    local stat fields
    stat="$(cat "/proc/$1/stat")"
    read -ra fields <<<"${stat##*)}"
    printf 't%s.%s\n' "${fields[19]}" "$(cat /proc/sys/kernel/random/boot_id)"
}
process_start() { LC_ALL=C TZ=UTC ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//;s/ *$//'; }
wait_for_file() {
    local attempt
    for attempt in $(seq 1 200); do
        [ ! -e "$1" ] || return 0
        sleep 0.05
    done
    fail "$2"
}
cat >"$tmp/hold-pointer-lock.mjs" <<'JS'
import { existsSync, writeFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
const [writer, pointer, held, release] = process.argv.slice(2)
const { acquirePointerLock } = await import(pathToFileURL(writer).href)
const unlock = acquirePointerLock(pointer)
writeFileSync(held, `${process.pid}\n`)
while (!existsSync(release)) await new Promise((resolve) => setTimeout(resolve, 50))
unlock()
JS
# Observe real owner probes. Fail only the specified owner's lookup, never
# the contender's own stamp. The 22nd observation is past the stale window.
# PRINTED_START answers that lookup with a fixed start time instead.
mkdir "$tmp/probe-bin"
cat >"$tmp/probe-bin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = "$OBSERVE_PID" ]; then
    if [ -n "${PRINTED_START:-}" ]; then
        echo "$PRINTED_START"
        exit 0
    fi
    echo x >>"$PROBES"
    if [ "$(wc -l <"$PROBES")" -ge "$OBSERVATIONS" ]; then touch "$PROBES.ready"; fi
    exit 1
fi
exec "$REAL_PS" "$@"
SH
# Count the monitor's reads of a watched lock, one per observation. HIDE_PROC
# makes the boot-relative identity unavailable, as on macOS.
cat >"$tmp/probe-bin/cat" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
/proc/*) [ -z "${HIDE_PROC:-}" ] || exit 1 ;;
"${WATCHED_LOCK:-unwatched}") echo x >>"$LOCK_READS" ;;
esac
exec "$REAL_CAT" "$@"
SH
chmod +x "$tmp/probe-bin/ps" "$tmp/probe-bin/cat"
export REAL_PS REAL_CAT
REAL_PS="$(command -v ps)"
REAL_CAT="$(command -v cat)"
(
    for language in node monitor; do
        xl="run-probe-$language"
        new_record "$xl"
        printf 'fixture\n' >"$state/runs/$xl/owner-slate"
        pointer="$(pointer_for_run "$xl")"
        touch "$tmp/$xl.release"
        if [ "$language" = node ]; then
            contender=(node "$tmp/hold-pointer-lock.mjs" "$writer" "$pointer" "$tmp/$xl.held" "$tmp/$xl.release")
        else
            contender=("$monitor" activate --active-state "$pointer" --run-id "$xl" --branch "fixture-$xl"
                --expected-predecessor absent --expected-generation 0 --registry-revision "$(git -C "$repo" rev-parse HEAD)"
                --writer feature-owner --repo-root "$repo")
        fi
        ln -s "$tmp/missing" "$pointer.lock"
        rc=0
        timeout 10 "${contender[@]}" >"$tmp/$xl.out" 2>&1 || rc=$?
        { [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ -L "$pointer.lock" ] && grep -qF 'lock is not a file' "$tmp/$xl.out"; } ||
            fail "$language did not refuse a dangling lock promptly (exit $rc): $(cat "$tmp/$xl.out")"
        rm "$pointer.lock"
        stamp="$(monitor_stamp "$$" "$(process_start "$$")")"
        printf '%s\n' "$stamp" >"$pointer.lock"
        PATH="$tmp/probe-bin:$PATH" OBSERVE_PID="$$" PROBES="$tmp/$xl.probes" OBSERVATIONS=22 \
            "${contender[@]}" >"$tmp/$xl.out" 2>&1 &
        child=$!
        track_background "$child"
        wait_for_file "$tmp/$xl.probes.ready" "$language failed to preserve a live owner through 22 failed probes"
        [ "$(cat "$pointer.lock")" = "$stamp" ] || fail "$language broke a live owner's lock on failed probes"
        rm "$pointer.lock"
        wait "$child" || fail "$language failed after release: $(cat "$tmp/$xl.out")"
        pass "$language refuses dangling locks and preserves the owner when ps fails"
    done
)
(
    lk=run-locks
    new_run "$lk"
    write_plan s-locks 902438:run-locks
    acquire s-locks alice
    lk_dir="$state/runs/$lk"
    lk_run="$lk_dir/run.json"
    lk_pointer="$(pointer_for_run "$lk")"
    # Keep activate's full branch binding and match the writer's owner slate.
    jq '.dispatch_admission.slate = "s-locks"' "$lk_run" >"$tmp/locks-run.json"
    mv "$tmp/locks-run.json" "$lk_run"
    lw() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for s-locks)" node "$writer" "$@" --slate s-locks --session alice --run-id "$lk") </dev/null; }
    minute=1
    for stage in claim implement verify challenge; do
        lw transition --stage "$stage" --exit fixture --at "2026-01-01T00:0${minute}:00Z" >/dev/null
        minute=$((minute + 1))
    done
    cp "$lk_run" "$tmp/locks-open.json"

    # The monitor (a live owner of its own stamp) bumps the generation while
    # the advance waits on its lock: the advance reads the bump and refuses.
    binding=()
    while IFS= read -r line; do binding+=("$line"); done < <(bind_advance "$lk" challenge)
    monitor_stamp "$$" "$(process_start "$$")" >"$lk_pointer.lock"
    lw transition --stage review --exit converged --at 2026-01-01T00:10:00Z "${binding[@]}" >"$tmp/locks-race.out" 2>&1 &
    racer=$!
    track_background "$racer"
    sleep 1
    kill -0 "$racer" 2>/dev/null || fail "the advance did not wait on the monitor's held pointer lock: $(cat "$tmp/locks-race.out")"
    jq '.generation = 2' "$lk_pointer" >"$lk_pointer.bumped"
    mv "$lk_pointer.bumped" "$lk_pointer"
    rm "$lk_pointer.lock"
    rc=0
    wait "$racer" || rc=$?
    { [ "$rc" -eq 1 ] && grep -qF 'a stale generation cannot advance' "$tmp/locks-race.out"; } ||
        fail "a generation bump during the advance was not refused (exit $rc): $(cat "$tmp/locks-race.out")"
    cmp -s "$lk_run" "$tmp/locks-open.json" || fail 'the refused advance rewrote the record'
    no_candidates 'generation bump during the advance'
    pass 'a generation bump while the advance waits on the pointer lock refuses the advance'

    # A dead monitor owner's stamp is broken by the Node writer, which publishes.
    dead_pid="$(sh -c 'echo $$')"
    monitor_stamp "$dead_pid" 'Thu Jan  1 00:00:00 2026' >"$lk_pointer.lock"
    binding=()
    while IFS= read -r line; do binding+=("$line"); done < <(bind_advance "$lk" challenge)
    lw transition --stage review --exit converged --at 2026-01-01T00:11:00Z "${binding[@]}" >/dev/null ||
        fail "the advance did not break a dead monitor owner's pointer lock"
    [ ! -e "$lk_pointer.lock" ] || fail 'the advance left the pointer lock behind'
    jq -e '.stage_transitions[-1].stage == "review"' "$lk_run" >/dev/null || fail 'the advance did not publish'
    pass "the advance breaks a dead monitor owner's pointer lock and releases its own"

    # Pause the real writer at the last possible point before publication.
    # A monitor that reads the writer's lock has lost the lock acquisition.
    cp "$tmp/locks-open.json" "$lk_run"
    cat >"$tmp/pause-rename.mjs" <<'JS'
import fs from 'node:fs'
import { syncBuiltinESMExports } from 'node:module'
const rename = fs.renameSync
fs.renameSync = (from, to) => {
  if (to === process.env.PAUSE_RUN) {
    fs.writeFileSync(to + '.paused', String(process.pid))
    const deadline = Date.now() + 30000
    while (!fs.existsSync(to + '.resume')) {
      if (Date.now() > deadline) throw Error('timed out waiting for the monitor')
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 25)
    }
  }
  return rename(from, to)
}
syncBuiltinESMExports()
JS
    PAUSE_RUN="$lk_run" NODE_OPTIONS="--import=\"$tmp/pause-rename.mjs\"" \
        lw transition --stage review --exit converged --at 2026-01-01T00:11:00Z "${binding[@]}" >"$tmp/paused.out" 2>&1 &
    racer=$!
    track_background "$racer"
    wait_for_file "$lk_run.paused" 'writer did not pause before rename'
    paused_pid="$(cat "$lk_run.paused")"
    [ "$(cut -d'|' -f1 "$lk_pointer.lock")" = "$paused_pid" ] || fail 'writer released the pointer lock before rename'
    PATH="$tmp/probe-bin:$PATH" WATCHED_LOCK="$lk_pointer.lock" LOCK_READS="$tmp/bump.reads" \
        "$monitor" activate --active-state "$lk_pointer" --run-id "$lk" --branch "fixture-$lk" \
        --expected-predecessor "$lk" --expected-generation 2 --registry-revision "$(git -C "$repo" rev-parse HEAD)" \
        --writer feature-owner --repo-root "$repo" >"$tmp/bump.out" 2>&1 &
    activator=$!
    track_background "$activator"
    wait_for_file "$tmp/bump.reads" 'monitor did not contend for the paused writer lock'
    cmp -s "$lk_run" "$tmp/locks-open.json" || fail 'advance published before resume'
    [ "$(jq .generation "$lk_pointer")" = 2 ] || fail 'monitor bumped generation during publication'
    touch "$lk_run.resume"
    wait "$racer" || fail "paused writer failed: $(cat "$tmp/paused.out")"
    wait "$activator" || fail "monitor failed after publication: $(cat "$tmp/bump.out")"
    [ "$(jq .generation "$lk_pointer")" = 3 ] && jq -e '.stage_transitions[-1].stage == "review"' "$lk_run" >/dev/null ||
        fail 'writer and monitor did not both publish after resume'
    pass 'a real activation cannot bump generation between the advance check and rename'
)
(
    # The monitor's activate waits on a live Node owner past its two-second
    # stale window, and breaks a killed Node owner's stamp.
    activate_fixture() {
        "$monitor" activate --active-state "$(pointer_for_run "$1")" --run-id "$1" --branch "fixture-$1" \
            --expected-predecessor absent --expected-generation 0 --registry-revision "$(git -C "$repo" rev-parse HEAD)" \
            --writer feature-owner --repo-root "$repo"
    }
    for xl in run-xlock-live run-xlock-dead; do
        new_record "$xl"
        printf 'fixture\n' >"$state/runs/$xl/owner-slate"
        xl_pointer="$(pointer_for_run "$xl")"
        node "$tmp/hold-pointer-lock.mjs" "$writer" "$xl_pointer" "$tmp/$xl.held" "$tmp/$xl.release" &
        holder=$!
        track_background "$holder"
        wait_for_file "$tmp/$xl.held" "$xl: the Node holder never took the pointer lock"
        [ "$(cut -d'|' -f1 "$xl_pointer.lock")" = "$holder" ] || fail "$xl: the lock does not carry the Node holder's stamp"
        if [ "$xl" = run-xlock-live ]; then
            activate_fixture "$xl" >"$tmp/$xl.out" 2>&1 &
            activator=$!
            track_background "$activator"
            sleep 3
            kill -0 "$activator" 2>/dev/null || fail "$xl: the monitor took a pointer lock a live Node owner held: $(cat "$tmp/$xl.out")"
            [ ! -e "$xl_pointer" ] || fail "$xl: the monitor activated under a live Node owner's lock"
            : >"$tmp/$xl.release"
            wait "$holder" || fail "$xl: the Node holder failed"
            wait "$activator" || fail "$xl: activation failed after the Node owner released: $(cat "$tmp/$xl.out")"
        else
            kill -9 "$holder"
            wait "$holder" 2>/dev/null || true
            [ -e "$xl_pointer.lock" ] || fail "$xl: the killed Node holder left no lock to break"
            activate_fixture "$xl" >"$tmp/$xl.out" 2>&1 || fail "$xl: the monitor did not break a dead Node owner's lock: $(cat "$tmp/$xl.out")"
        fi
        jq -e --arg run "$xl" '.run_id == $run and .generation == 1' "$xl_pointer" >/dev/null || fail "$xl: activation did not publish generation 1"
        [ ! -e "$xl_pointer.lock" ] || fail "$xl: the monitor left the pointer lock behind"
        rm "$state/runs/$xl/owner-slate"
    done
    pass "the monitor waits on a live Node pointer-lock owner and breaks a dead one's stamp"
)
# How a stamp identifies its owner (harmon-devkit#2563). A contender's reads of
# the lock count its observations in either language; 25 are past the stale
# window. watch-lock.mjs is the cat stub's counterpart for Node.
cat >"$tmp/probe-bin/ln" <<'SH'
#!/usr/bin/env bash
"$REAL_LN" "$@" || exit
if [ "${!#}" = "${PAUSE_LOCK:-}" ]; then
    touch "$PAUSE_LOCK.held"
    while [ ! -e "$PAUSE_LOCK.release" ]; do sleep 0.05; done
fi
SH
chmod +x "$tmp/probe-bin/ln"
export REAL_LN
REAL_LN="$(command -v ln)"
cat >"$tmp/watch-lock.mjs" <<'JS'
import fs from 'node:fs'
import { syncBuiltinESMExports } from 'node:module'
const read = fs.readFileSync
fs.readFileSync = (file, ...rest) => {
  if (process.env.HIDE_PROC && String(file).startsWith('/proc/')) throw Object.assign(Error('hidden'), { code: 'ENOENT' })
  if (file === process.env.WATCHED_LOCK) fs.appendFileSync(process.env.LOCK_READS, 'x\n')
  return read(file, ...rest)
}
syncBuiltinESMExports()
JS
(
    stamped='Mon Jan  5 10:00:00 2026'
    shifted='Mon Jan  5 10:00:03 2026'
    lock_fixture() {
        new_record "$1"
        printf 'fixture\n' >"$state/runs/$1/owner-slate"
        pointer="$(pointer_for_run "$1")"
    }
    activate_pointer() {
        exec timeout 60 "$monitor" activate --active-state "$pointer" --run-id "$1" --branch "fixture-$1" \
            --expected-predecessor absent --expected-generation 0 --registry-revision "$(git -C "$repo" rev-parse HEAD)" \
            --writer feature-owner --repo-root "$repo"
    }
    # contend LANGUAGE RUN OWNER_PID PRINTED_START HIDE_PROC — take and release
    # the pointer lock, seeing PRINTED_START whenever ps is asked for the owner.
    contend() {
        export PATH="$tmp/probe-bin:$PATH" OBSERVE_PID="$3" PRINTED_START="$4" HIDE_PROC="$5"
        export WATCHED_LOCK="$pointer.lock" LOCK_READS="$tmp/$2.reads"
        if [ "$1" = monitor ]; then activate_pointer "$2"; fi
        touch "$tmp/$2.go"
        export NODE_OPTIONS="--import=\"$tmp/watch-lock.mjs\""
        exec timeout 60 node "$tmp/hold-pointer-lock.mjs" "$writer" "$pointer" "$tmp/$2.took" "$tmp/$2.go"
    }
    # still_waiting RUN PID STAMP — PID observed the lock past the stale window
    # and left it alone.
    still_waiting() {
        : >>"$tmp/$1.reads"
        for _ in $(seq 1 1000); do
            [ "$(wc -l <"$tmp/$1.reads")" -lt 25 ] || break
            kill -0 "$2" 2>/dev/null || fail "$1: the contender took a live owner's lock: $(cat "$tmp/$1.out")"
            sleep 0.05
        done
        [ "$(wc -l <"$tmp/$1.reads")" -ge 25 ] || fail "$1: the contender stopped observing the lock"
        [ "$(cat "$pointer.lock")" = "$3" ] || fail "$1: a live owner's lock was broken"
    }
    # lock_case LANGUAGE NAME keep|break STAMP OWNER_PID PRINTED_START HIDE_PROC
    lock_case() {
        local xl="run-stamp-$1-$2" contender
        lock_fixture "$xl"
        printf '%s\n' "$4" >"$pointer.lock"
        contend "$1" "$xl" "$5" "$6" "$7" >"$tmp/$xl.out" 2>&1 &
        contender=$!
        track_background "$contender"
        if [ "$3" = keep ]; then
            still_waiting "$xl" "$contender" "$4"
            rm "$pointer.lock"
        fi
        wait "$contender" || fail "$xl: the contender did not take the lock: $(cat "$tmp/$xl.out")"
        [ ! -e "$pointer.lock" ] || fail "$xl: the contender left the lock behind"
    }
    # both NAME ARGS... — queue the same case for each language.
    cases=()
    both() {
        local language
        for language in monitor node; do
            (lock_case "$language" "$@") >"$tmp/stamp-$language-$1.log" 2>&1 &
            track_background "$!"
            cases+=("$!:$language-$1")
        done
    }
    settle_cases() {
        local entry
        for entry in "${cases[@]}"; do
            wait "${entry%%:*}" || fail "$(cat "$tmp/stamp-${entry#*:}.log")"
        done
        cases=()
    }

    identity="$(boot_identity "$$" 2>/dev/null)" || identity=''
    if [[ "$identity" =~ ^t[0-9]+\.[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]; then
        # A real owner of each language stamps its lock, then every later ps
        # answer for it differs: the wall clock stepped and stayed there.
        for language in monitor node; do
            xl="run-shift-$language-waits"
            lock_fixture "$xl"
            if [ "$language" = monitor ]; then
                node "$tmp/hold-pointer-lock.mjs" "$writer" "$pointer" "$pointer.lock.held" "$pointer.lock.release" &
            else
                (PATH="$tmp/probe-bin:$PATH" OBSERVE_PID=none PAUSE_LOCK="$pointer.lock" activate_pointer "$xl") >"$tmp/$xl.owner" 2>&1 &
            fi
            owner=$!
            track_background "$owner"
            wait_for_file "$pointer.lock.held" "$xl: the owner never took the pointer lock"
            stamp="$(cat "$pointer.lock")"
            contend "$language" "$xl" "${stamp%%|*}" "$shifted" '' >"$tmp/$xl.out" 2>&1 &
            contender=$!
            track_background "$contender"
            still_waiting "$xl" "$contender" "$stamp"
            # Five fields, printed start last: what an older reader parses.
            [[ "$stamp" =~ ^[0-9]+\|[^\|]+\|[0-9]+\|[^\|]+\|[A-Z][a-z]+\ [A-Z][a-z]+\ [\ 0-9][0-9]\ [0-9:]+\ [0-9]+$ ]] ||
                fail "$xl: an older reader cannot parse the stamp: $stamp"
            [[ "$stamp" == *".$(boot_identity "${stamp%%|*}")|"* ]] || fail "$xl: the stamp lacks its owner's boot identity: $stamp"
            touch "$pointer.lock.release"
            wait "$owner" || fail "$xl: the owner failed"
            wait "$contender" || fail "$xl: the contender failed after release: $(cat "$tmp/$xl.out")"
        done
        pass 'a lasting shift of the printed start time never breaks a live owner lock, in either direction'

        ticks="${identity%%.*}"
        both reused-pid break "$(monitor_stamp "$$" "$stamped" "${ticks}0.${identity#*.}")" "$$" "$stamped" ''
        both other-boot break "$(monitor_stamp "$$" "$stamped" "$ticks.00000000-0000-0000-0000-000000000000")" "$$" "$stamped" ''
        settle_cases
        pass 'a reused process id is stale by its start ticks or its boot, whatever ps prints'
        # 36 characters of the right kind, but not a boot id's layout.
        damaged="$ticks.000000000000-0000-0000-0000-00000000"
        both damaged-matches keep "$(monitor_stamp "$$" "$stamped" "$damaged")" "$$" "$stamped" ''
        both damaged-differs break "$(monitor_stamp "$$" "$stamped" "$damaged")" "$$" "$shifted" ''
        settle_cases
        pass 'a damaged identity leaves the printed start time to decide'
        both hidden-differs break "$(monitor_stamp "$$" "$stamped" "$identity")" "$$" "$shifted" 1
    else
        echo '  SKIP: this system has no boot-relative process identity'
    fi
    foreign='t1.00000000-0000-0000-0000-000000000000'
    both hidden-matches keep "$(monitor_stamp "$$" "$stamped" "$foreign")" "$$" "$stamped" 1
    settle_cases
    pass 'without a boot-relative identity the printed start time decides'
    both old-matches keep "$(monitor_stamp "$$" "$stamped")" "$$" "$stamped" ''
    both old-differs break "$(monitor_stamp "$$" "$stamped")" "$$" "$shifted" ''
    settle_cases
    pass 'both languages give an old stamp the same answer'
    dead_pid="$(sh -c 'echo $$')"
    both dead break "$(monitor_stamp "$dead_pid" "$stamped" "$foreign")" none '' ''
    settle_cases
    pass "both languages break a dead owner's lock"
)

# Criterion 1 (harmon-devkit#2517): close --outcome abandoned --ruling FILE
# accepts a recorded maintainer ruling in place of missing per-round issue
# evidence, refuses non-abandoned/forged/empty rulings without leaving stray
# ruling snapshots, and an abandoned run can never satisfy a promotion gate.
(
    repo="$tmp/abandoned-ruling-repo"
    git init -q -b main "$repo"
    cp "$asset_dir/../../../../../agent-registry.json" "$repo/agent-registry.json"
    git -C "$repo" add agent-registry.json
    git -C "$repo" -c user.name=test -c user.email=test@example.test commit -qm 'init'
    git -C "$repo" remote add origin https://github.com/example/repo
    git -C "$repo" update-ref refs/remotes/origin/main HEAD
    git -C "$repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    state="$repo/.git/dev-flow-v2"
    ab_run="run-abandoned-ruling-2517"
    ab_slate="s-abandoned-2517"
    new_run "$ab_run"
    write_plan "$ab_slate" "2517:$ab_run"
    acquire "$ab_slate" alice
    ab_rr() {
        (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for "$ab_slate")" \
            node "$writer" "$@" --slate "$ab_slate" --session alice --run-id "$ab_run")
    }
    ab_dir="$state/runs/$ab_run"
    resolve_fixture_policy "$ab_dir/policy.json" 0
    ab_head="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" branch "fixture-$ab_run" "$ab_head"
    ab_rr transition --stage claim --exit "claimed" --at 2026-01-01T00:00:10Z >/dev/null
    ab_rr transition --stage implement --exit "impl" --at 2026-01-01T00:00:20Z >/dev/null
    ab_rr transition --stage verify --exit "verified" --at 2026-01-01T00:00:30Z >/dev/null
    ab_rr transition --stage challenge --exit "enter challenge" --at 2026-01-01T00:00:40Z >/dev/null
    ab_pass="$tmp/ab-challenge-r1.json"
    jq -n --arg run "$ab_run" --arg head "$ab_head" '{
        schema: 2, role: "challenger", status: "completed", head: $head,
        produced_at: "2026-01-01T00:00:45Z",
        producer: { harness: "codex-cli", model: "fixture-model", tier: "apex" },
        run: { run_id: $run, initiated_by: "human" },
        payload: {
            stage: "challenge", round: 1, reviewed_head: $head,
            finder: "codex-adversarial", slot: "codex-adversarial",
            findings: [], counts: { P0: 0, P1: 0, P2: 0, P3: 0 },
            attack_scenarios: [{ id: "as-1", description: "fixture", outcome: "held", finding_id: null }]
        }
    }' >"$ab_pass"
    ab_rr receipt --pass "$ab_pass" >/dev/null
    ab_adj="$tmp/ab-challenge-r1-adj.json"
    jq -n --arg run "$ab_run" --arg head "$ab_head" '{
        schema: 2, run_id: $run, stage: "challenge", round: 1, reviewed_head: $head, adjudications: []
    }' >"$ab_adj"
    ab_rr adjudicate --file "$ab_adj" >/dev/null
    advance_bound "$ab_run" challenge ab_rr transition --stage security --exit "done challenge" --at 2026-01-01T00:00:50Z >/dev/null
    ab_rr transition --stage integration --exit "done security" --at 2026-01-01T00:01:00Z >/dev/null
    ab_rr bind-pr --number 2599 --url "https://github.com/example/repo/pull/2599" --at 2026-01-01T00:01:15Z >/dev/null

    ruling_file="$tmp/maintainer-abandon-ruling.md"
    printf 'Maintainer ruling: abandon superseded run without missing challenge-r1 issue comment.\n' >"$ruling_file"
    other_ruling="$tmp/maintainer-abandon-ruling-other.md"
    printf 'Maintainer ruling: different text.\n' >"$other_ruling"
    empty_ruling="$tmp/maintainer-abandon-ruling-empty.md"
    printf '   \n' >"$empty_ruling"

    # Without --ruling, close --outcome abandoned refuses because challenge-r1 has no issue evidence comment.
    expect_refused "abandoned close without ruling refused when round evidence missing" \
        'no evidence marker with destination "issue"' \
        ab_rr close --outcome abandoned --exit "operator stopped" --at 2026-01-01T00:02:00Z
    [ "$(jq -r '.outcome' "$ab_dir/run.json")" = "null" ] || fail "failed abandoned close mutated outcome"
    [ ! -d "$ab_dir/rulings" ] || fail "failed close created rulings directory"

    # Forging the prefix via intervention is refused.
    expect_refused "forged abandonment prefix on intervention refused" \
        'close --outcome abandoned --ruling' \
        ab_rr intervention --kind other --note "abandoned-without-round-evidence v1 sha256=$(printf 'a%.0s' {1..64})" \
        --at 2026-01-01T00:01:30Z

    # --ruling on non-abandoned outcomes is refused with usage error and leaves no ruling snapshot.
    expect_usage "capped close refuses --ruling" \
        '--ruling is accepted only with --outcome abandoned' \
        ab_rr close --outcome capped --exit "capped" --ruling "$ruling_file" --at 2026-01-01T00:02:00Z
    expect_usage "escalated close refuses --ruling" \
        '--ruling is accepted only with --outcome abandoned' \
        ab_rr close --outcome escalated --exit "escalated" --ruling "$ruling_file" --at 2026-01-01T00:02:00Z
    [ ! -d "$ab_dir/rulings" ] || fail "refused non-abandoned close left ruling snapshot"

    # Empty or missing ruling files are refused without leaving snapshots.
    expect_refused "empty ruling file refused" 'must not be empty' \
        ab_rr close --outcome abandoned --exit "abandoned" --ruling "$empty_ruling" --at 2026-01-01T00:02:00Z
    expect_refused "missing ruling file refused" 'ruling file not found' \
        ab_rr close --outcome abandoned --exit "abandoned" --ruling "$tmp/does-not-exist.md" --at 2026-01-01T00:02:00Z
    [ ! -d "$ab_dir/rulings" ] || fail "refused empty/missing ruling left ruling snapshot"

    # Accepted: close --outcome abandoned --ruling records the snapshot, closes the run, and retires the active pointer.
    ruling_digest="$(sha256sum "$ruling_file" | awk '{print $1}')"
    ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$ruling_file" --at 2026-01-01T00:02:00Z >/dev/null
    [ "$(jq -r '.outcome' "$ab_dir/run.json")" = "abandoned" ] || fail "abandoned outcome not written"
    cmp -s "$ruling_file" "$ab_dir/rulings/$ruling_digest" || fail "ruling snapshot missing or differs"
    [ ! -e "$(pointer_for_run "$ab_run")" ] || fail "abandoned close did not retire active pointer"
    node "$(dirname "$writer")/validate-result-schemas.mjs" run "$ab_dir/run.json" --receipts "$ab_dir/run.json" --adjudication "$ab_dir/adjudications/challenge-r1.json" >/dev/null ||
        fail "validator rejected abandoned run closed with maintainer ruling"

    # Idempotent retry with the same ruling succeeds; retry with a different ruling refuses.
    ab_rr close --outcome abandoned --ruling "$ruling_file" >/dev/null
    expect_refused "conflicting ruling retry on abandoned run refused" \
        'without this ruling; history is never rewritten' \
        ab_rr close --outcome abandoned --ruling "$other_ruling"

    # An abandoned run can NEVER satisfy a promotion gate (promote, promote --check, takeover, takeover-promote).
    ab_gate="$tmp/ab-pass-gate.json"
    jq -n --arg head "$ab_head" '{status: "pass", condition: "ready", head: $head, fingerprint: "ab-fp"}' >"$ab_gate"
    expect_refused "promote refuses abandoned run" 'run already ended with outcome abandoned' \
        ab_rr promote --head "$ab_head" --fingerprint "ab-fp" --gate "$ab_gate" --at 2026-01-01T00:03:00Z
    expect_refused "promote --check refuses abandoned run" 'run already ended with outcome abandoned' \
        ab_rr promote --check --head "$ab_head" --fingerprint "ab-fp" --gate "$ab_gate" --at 2026-01-01T00:03:00Z
    expect_refused "takeover refuses abandoned run" 'existing run outcome to be escalated or capped' \
        ab_rr takeover --actor "orchestrator" --reason "cannot take over abandoned" --number 2599 \
        --url "https://github.com/example/repo/pull/2599" --at 2026-01-01T00:03:00Z
    expect_refused "takeover-promote refuses abandoned run" 'existing run outcome to be escalated or capped' \
        ab_rr takeover-promote --number 2599 --url "https://github.com/example/repo/pull/2599" \
        --head "$ab_head" --fingerprint "ab-fp" --gate "$ab_gate" --at 2026-01-01T00:03:00Z

    (cd "$repo" && node "$writer" lock release --slate "$ab_slate" --session alice --owner-token "$(token_for "$ab_slate")") >/dev/null
    pass "close --outcome abandoned --ruling accepts a maintainer ruling in place of missing round evidence and can never satisfy a promotion gate"
)

# harmon-devkit#2551: repeating an identical `close --outcome abandoned --ruling`
# succeeds after the first close archived the orchestrator attempt directory,
# while differing bytes and missing paths outside that directory are still refused.
(
    repo="$tmp/abandoned-ruling-archived-retry-repo"
    git init -q -b main "$repo"
    cp "$asset_dir/../../../../../agent-registry.json" "$repo/agent-registry.json"
    git -C "$repo" add agent-registry.json
    git -C "$repo" -c user.name=test -c user.email=test@example.test commit -qm 'init'
    git -C "$repo" remote add origin https://github.com/example/repo
    git -C "$repo" update-ref refs/remotes/origin/main HEAD
    git -C "$repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    state="$repo/.git/dev-flow-v2"
    ab_run="run-abandoned-archived-2551"
    ab_slate="s-abandoned-2551"
    new_run "$ab_run"
    write_plan "$ab_slate" "2551:$ab_run"
    acquire "$ab_slate" alice
    ab_rr() {
        (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for "$ab_slate")" \
            node "$writer" "$@" --slate "$ab_slate" --session alice --run-id "$ab_run")
    }
    ab_dir="$state/runs/$ab_run"
    resolve_fixture_policy "$ab_dir/policy.json" 0
    ab_head="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" branch "fixture-$ab_run" "$ab_head"
    ab_rr transition --stage claim --exit "claimed" --at 2026-01-01T00:00:10Z >/dev/null
    ab_rr transition --stage implement --exit "impl" --at 2026-01-01T00:00:20Z >/dev/null
    ab_rr transition --stage verify --exit "verified" --at 2026-01-01T00:00:30Z >/dev/null
    ab_rr transition --stage challenge --exit "enter challenge" --at 2026-01-01T00:00:40Z >/dev/null
    ab_pass="$tmp/ab-2551-challenge-r1.json"
    jq -n --arg run "$ab_run" --arg head "$ab_head" '{
        schema: 2, role: "challenger", status: "completed", head: $head,
        produced_at: "2026-01-01T00:00:45Z",
        producer: { harness: "codex-cli", model: "fixture-model", tier: "apex" },
        run: { run_id: $run, initiated_by: "human" },
        payload: {
            stage: "challenge", round: 1, reviewed_head: $head,
            finder: "codex-adversarial", slot: "codex-adversarial",
            findings: [], counts: { P0: 0, P1: 0, P2: 0, P3: 0 },
            attack_scenarios: [{ id: "as-1", description: "fixture", outcome: "held", finding_id: null }]
        }
    }' >"$ab_pass"
    ab_rr receipt --pass "$ab_pass" >/dev/null
    ab_adj="$tmp/ab-2551-challenge-r1-adj.json"
    jq -n --arg run "$ab_run" --arg head "$ab_head" '{
        schema: 2, run_id: $run, stage: "challenge", round: 1, reviewed_head: $head, adjudications: []
    }' >"$ab_adj"
    ab_rr adjudicate --file "$ab_adj" >/dev/null
    advance_bound "$ab_run" challenge ab_rr transition --stage security --exit "done challenge" --at 2026-01-01T00:00:50Z >/dev/null

    attempt_dir="$state/slates/$ab_slate/orchestrator/$ab_run/a1"
    mkdir -p "$attempt_dir"
    ruling_file="$attempt_dir/abandon-ruling.md"
    other_archived_ruling="$attempt_dir/other-ruling.md"
    printf 'Maintainer ruling: abandon run 2551 after unrecoverable evidence loss.\n' >"$ruling_file"
    printf 'Maintainer ruling: a different archived file in the same attempt dir.\n' >"$other_archived_ruling"
    outside_ruling="$tmp/ab-2551-outside-different.md"
    printf 'Maintainer ruling: different bytes outside orchestrator dir.\n' >"$outside_ruling"

    # First close records the ruling snapshot and archives the attempt directory.
    ruling_digest="$(sha256sum "$ruling_file" | awk '{print $1}')"
    ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$ruling_file" --at 2026-01-01T00:02:00Z >/dev/null
    [ ! -e "$ruling_file" ] || fail "first close did not archive ruling file out of slate orchestrator dir"
    [ -f "$ab_dir/orchestrator/a1/abandon-ruling.md" ] || fail "archived ruling file missing under runs/<run-id>/orchestrator"
    cmp -s "$ab_dir/orchestrator/a1/abandon-ruling.md" "$ab_dir/rulings/$ruling_digest" || fail "archived ruling differs from ruling snapshot"

    # Criterion 1: identical retry with the original (now archived) path succeeds without mutating run.json.
    before_close_sha="$(sha256sum "$ab_dir/run.json" | awk '{print $1}')"
    ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$ruling_file" --at 2026-01-01T00:02:00Z >/dev/null
    after_close_sha="$(sha256sum "$ab_dir/run.json" | awk '{print $1}')"
    [ "$before_close_sha" = "$after_close_sha" ] || fail "idempotent abandoned close retry mutated run.json"

    # Criterion 2: retry with differing bytes is refused (both archived sibling and outside file).
    expect_refused "abandoned close retry with different archived sibling ruling refused" \
        'without this ruling; history is never rewritten' \
        ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$other_archived_ruling" --at 2026-01-01T00:02:00Z
    expect_refused "abandoned close retry with different existing outside ruling refused" \
        'without this ruling; history is never rewritten' \
        ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$outside_ruling" --at 2026-01-01T00:02:00Z

    # Missing paths outside the run's orchestrator directory (and nonexistent paths inside it) still fail.
    expect_refused "abandoned close retry with missing path outside attempt dir refused" \
        'ruling file not found' \
        ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$tmp/missing-outside-ruling.md" --at 2026-01-01T00:02:00Z
    expect_refused "abandoned close retry with missing path under sibling run dir refused" \
        'ruling file not found' \
        ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$state/slates/$ab_slate/orchestrator/${ab_run}-other/a1/abandon-ruling.md" --at 2026-01-01T00:02:00Z
    expect_refused "abandoned close retry with nonexistent path inside attempt dir refused" \
        'ruling file not found' \
        ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$attempt_dir/never-existed.md" --at 2026-01-01T00:02:00Z

    # challenge-r1-codex-adversarial-1: if a symlink exists at the archived orchestrator source path,
    # the retry refuses with not-found and does not archive anything from the symlink target.
    decoy_dir="$tmp/ab-2551-symlink-target"
    mkdir -p "$decoy_dir"
    decoy_file="$decoy_dir/abandon-ruling.md"
    printf 'Maintainer ruling: decoy file in symlink target.\n' >"$decoy_file"
    ln -s "$decoy_dir" "$state/slates/$ab_slate/orchestrator/$ab_run"
    expect_refused "abandoned close retry refuses when a symlink replaces the archived orchestrator dir" \
        'ruling file not found' \
        ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$ruling_file" --at 2026-01-01T00:02:00Z
    [ -f "$decoy_file" ] || fail "retry moved a file out of the symlink target directory"
    [ ! -e "$ab_dir/orchestrator/abandon-ruling.md" ] || fail "retry archived a decoy file from the symlink target"
    rm "$state/slates/$ab_slate/orchestrator/$ab_run"

    # challenge-r2-codex-adversarial-2: an empty real directory left at the archive source path
    # (as after an interrupted close) still lets the identical retry map to the archived ruling.
    mkdir -p "$state/slates/$ab_slate/orchestrator/$ab_run"
    ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$ruling_file" --at 2026-01-01T00:02:00Z >/dev/null
    [ ! -e "$state/slates/$ab_slate/orchestrator/$ab_run" ] || fail "retry did not remove leftover empty orchestrator dir"
    [ "$(sha256sum "$ab_dir/run.json" | awk '{print $1}')" = "$before_close_sha" ] || fail "retry after empty leftover dir mutated run.json"

    # If a file exists at the original path with differing bytes, it is read from where it is and refused.
    mkdir -p "$attempt_dir"
    printf 'Maintainer ruling: recreated with different bytes at original path.\n' >"$ruling_file"
    expect_refused "abandoned close retry reads existing file at original path and refuses differing bytes" \
        'without this ruling; history is never rewritten' \
        ab_rr close --outcome abandoned --exit "maintainer abandoned" --ruling "$ruling_file" --at 2026-01-01T00:02:00Z

    (cd "$repo" && node "$writer" lock release --slate "$ab_slate" --session alice --owner-token "$(token_for "$ab_slate")") >/dev/null
    pass "abandoned close retry succeeds for an archived orchestrator ruling while refusing differing bytes and missing external paths"
)

# An agent finder may name a tier below the role's (harmon-devkit#2298). Only
# the producer this run's own policy.json resolved for it passes the role's
# tier floor; its runner leaves a candidate file, so a refused envelope holds
# neither passes/ nor the slot. Real dispatcher, runner, validator and writer.
(
    af=run-agent-finder
    repo="$tmp/agent-finder-repo"
    git init -q -b main "$repo"
    state="$repo/.git/dev-flow-v2"
    # Only what the runner loads: the sandbox hashes the whole reviewed tree.
    support="$repo/ai/skills/universal/dev-flow-support/assets"
    mkdir -p "$repo/prompts" "$support"
    cp -R "$asset_dir"/{lib,schemas,*.mjs,stage-review.sh,finder-review.sh} "$support/"
    cp "$source_root/.devflow.toml" "$repo/"
    printf 'Attack the change.\n' >"$repo/prompts/challenger.md"
    printf 'Check the change.\n' >"$repo/prompts/reviewer.md"
    jq '(.families[] | select(.slug == "gemini") | .models[]) |= (.cli_ids = {antigravity: ("fixture-gemini-" + .slug)}) |
        (.families[] | select(.slug == "claude") | .models[]) |= (.cli_ids = {"claude-code": ("fixture-claude-" + .slug)}) |
        def reviewer($slug; $harness; $family): {slug: $slug, kind: "agent", display_name: $slug, stages: ["review"], role: "reviewer",
            trusted_actor_id: null, trusted_actor_login: null, result_schema: "ai/schemas/result.reviewer.schema.json",
            harness: $harness, family: $family, prompt_file: "prompts/reviewer.md"};
        .finders += [{slug: "gemini-low", kind: "agent", display_name: "Gemini", stages: ["challenge"], role: "challenger",
            trusted_actor_id: null, trusted_actor_login: null, result_schema: "ai/schemas/result.challenger.schema.json",
            harness: "antigravity", family: "gemini", prompt_file: "prompts/challenger.md", tier: "standard"},
            reviewer("gemini-reviewer"; "antigravity"; "gemini"), reviewer("claude-reviewer"; "claude-code"; "claude")]' \
        "$source_root/agent-registry.json" >"$repo/agent-registry.json"
    # The CLI finder of the round is lowered too, by a policy override.
    printf '\n[finder.codex-adversarial]\nmodel = "terra"\n' >>"$repo/.devflow.toml"
    git -C "$repo" add -A
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qm 'test: an agent finder below the role tier'
    git -C "$repo" update-ref refs/remotes/origin/main HEAD
    git -C "$repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    git -C "$repo" switch -q -c "fixture-$af"
    printf 'the change\n' >"$repo/change.txt"
    git -C "$repo" add change.txt
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qm 'test: the change'
    head="$(git -C "$repo" rev-parse HEAD)"

    new_run "$af"
    write_plan s-agent 902298:run-agent-finder
    acquire s-agent alice
    af_dir="$state/runs/$af"
    printf '{"version":1,"run_id":"%s","branch":"fixture-%s"}\n' "$af" "$af" >"$af_dir/branch.json"
    node "$asset_dir/devflow-policy.mjs" resolve --policy "$repo/.devflow.toml" --registry "$repo/agent-registry.json" \
        --taskfile-dir "$source_root" --rigor deep --add-finder challenge:gemini-low --json >"$af_dir/policy.json"
    slate=s-agent
    # shell-robustness: begin-exempt — a wrapper that must return the writer's own status
    aw() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$(token_for "$slate")" node "$writer" "$@" --slate "$slate" --session alice --run-id "$af") </dev/null; }
    # shell-robustness: end-exempt
    minute=1
    for stage in claim implement verify challenge; do
        aw transition --stage "$stage" --exit fixture --at "2026-01-01T00:0${minute}:00Z" >/dev/null
        minute=$((minute + 1))
    done

    # dispatch COUNTS — one pass through task challenge's own script; the stub
    # answers with a payload whose P1 count is COUNTS. The suite may itself run
    # on the bot profile, which makes every agent finder unavailable: the marker
    # is set here, so a dispatch that does not clear it fails on every host.
    export FOREMAN_DEVCONTAINER=bot
    dispatch() {
        {
            printf '#!/usr/bin/env bash\ncat <<'"'"'ANSWER'"'"'\n'
            jq -n --arg head "$head" --argjson p1 "$1" '{stage: "challenge", round: 1, reviewed_head: $head, finder: "gemini-low",
                slot: "gemini-low", findings: [], counts: {P0: 0, P1: $p1, P2: 0, P3: 0},
                attack_scenarios: [{id: "as-1", description: "stub attack", outcome: "held", finding_id: null}]} |
                {status: "SUCCESS", response: tojson}'
            printf 'ANSWER\n'
        } >"$tmp/bin/agy"
        chmod +x "$tmp/bin/agy"
        (cd "$repo" && FOREMAN_DEVCONTAINER='' "$support/stage-review.sh" challenge --policy "$af_dir/policy.json" --finder gemini-low --envelope \
            --run-id "$af" --head "$head" --stage challenge --round 1 --slot gemini-low --tier standard \
            --record-dir "$af_dir" --base main 2>"$tmp/agent-dispatch.err")
    }
    candidate="$(dispatch 0)" || fail "the agent finder's dispatch failed: $(cat "$tmp/agent-dispatch.err")"
    [ -f "$candidate" ] && [ "$(dirname "$candidate")" = "$af_dir/candidates" ] || fail "the dispatch left no candidate: $candidate"
    if dispatch 3 >"$tmp/agent-dispatch.out"; then fail "an invalid result was handed over: $(cat "$tmp/agent-dispatch.out")"; fi
    [ "$(find "$af_dir/candidates" -type f)" = "$candidate" ] || fail 'an invalid result left a candidate behind'

    cp "$af_dir/policy.json" "$tmp/agent-policy.json"
    not_resolved="is not the producer this run's policy resolved for agent finder gemini-low"
    # The role's tier is apex, the top rung; the last row is above a lower one.
    while IFS='@' read -r label text role_tier mutate; do
        jq --arg tier "$role_tier" '.roles.challenger.tier = $tier' "$tmp/agent-policy.json" >"$af_dir/policy.json"
        jq "$mutate" "$candidate" >"$tmp/agent-mutated.json"
        expect_refused "$label" "${text:-$not_resolved}" aw receipt --pass "$tmp/agent-mutated.json"
        [ -z "$(find "$af_dir/passes" -type f 2>/dev/null)" ] || fail "$label: a refused envelope reached passes/"
    done <<'ROWS'
an agent finder on another model@@apex@.producer.model = "fixture-gemini-neon"
an agent finder on another harness@@apex@.producer.harness = "claude-code"
an agent finder at another tier@@apex@.producer.tier = "frontier"
a new reviewer-shaped challenge pass@stage challenge is filled only by a challenger envelope@apex@.role = "reviewer" | del(.payload.attack_scenarios)
a primary agent finder in the slot of another primary@@apex@.payload.slot = "codex-adversarial" | .payload.substitutes_for = "codex-adversarial"
a primary cli finder below the role tier, exactly as an override resolved it@below the run's resolved challenger tier apex@apex@.producer = {harness: "codex-cli", model: "gpt-6.1-terra", tier: "standard"} | .payload.finder = "codex-adversarial" | .payload.slot = "codex-adversarial"
a lowered cli model labelled at the role tier@below the run's resolved challenger tier apex@apex@.producer = {harness: "codex-cli", model: "gpt-6.1-terra", tier: "apex"} | .payload.finder = "codex-adversarial" | .payload.slot = "codex-adversarial"
an agent finder on another harness at the role tier@@apex@.producer = {harness: "claude-code", model: "claude-opus-5-5", tier: "apex"}
an agent finder on its own harness and model, but at the role tier@@apex@.producer.tier = "apex"
an agent finder on another harness above the role tier@@frontier@.producer = {harness: "claude-code", model: "claude-opus-5-5", tier: "apex"}
ROWS
    cp "$tmp/agent-policy.json" "$af_dir/policy.json"
    jq -e '.finder_models.challenge[] | select(.finder == "codex-adversarial") | .cli_model == "gpt-6.1-terra" and .tier == "standard"' \
        "$af_dir/policy.json" >/dev/null || fail 'fixture: the cli finder is not lowered by its override'
    # A substitute under its own name needs the role's tier, and only that. An
    # admitted form stops at a later check here, so the slot stays free.
    jq '.producer = {harness: "codex-cli", model: "gpt-6.3-astra", tier: "apex"} | .payload.finder = "codex-adversarial" |
        .payload.substitutes_for = "gemini-low" | .payload.counts.P1 = 2' "$candidate" >"$tmp/agent-mutated.json"
    expect_refused 'a substitute at the role tier' 'failed receipt validation' aw receipt --pass "$tmp/agent-mutated.json"
    jq '.producer.tier = "frontier"' "$tmp/agent-mutated.json" >"$tmp/agent-substitute.json"
    expect_refused 'a substitute below the role tier' "below the run's resolved challenger tier apex" aw receipt --pass "$tmp/agent-substitute.json"
    # The producer matches, but the envelope itself does not validate.
    jq '.payload.counts.P1 = 2' "$candidate" >"$tmp/agent-mutated.json"
    expect_refused 'an invalid envelope from the right producer' 'failed receipt validation' aw receipt --pass "$tmp/agent-mutated.json"
    [ -z "$(find "$af_dir/passes" -type f 2>/dev/null)" ] || fail 'an invalid envelope reached passes/'
    # A run recorded before finder kinds were resolved keeps the role's floor,
    # and nothing but the floor.
    jq 'del(.finder_models[][].kind)' "$tmp/agent-policy.json" >"$af_dir/policy.json"
    expect_refused 'an older policy record' "below the run's resolved challenger tier apex" aw receipt --pass "$candidate"
    jq '.producer = {harness: "claude-code", model: "claude-opus-5-5", tier: "apex"} | .payload.counts.P1 = 2' "$candidate" >"$tmp/agent-mutated.json"
    expect_refused 'another producer at the role tier under an older policy record' 'failed receipt validation' aw receipt --pass "$tmp/agent-mutated.json"
    # Resolved as a fallback, it is admitted in a primary's slot only.
    jq '(.finder_models.challenge[] | select(.finder == "gemini-low")).slot = "fallback" | .stages.challenge.finders = ["codex-adversarial"]' \
        "$tmp/agent-policy.json" >"$af_dir/policy.json"
    expect_refused 'a fallback in its own slot' "$not_resolved" aw receipt --pass "$candidate"
    jq '.payload.slot = "codex-adversarial" | .payload.substitutes_for = "codex-adversarial" | .payload.counts.P1 = 2' "$candidate" >"$tmp/agent-mutated.json"
    expect_refused 'a fallback in the slot of a primary' 'failed receipt validation' aw receipt --pass "$tmp/agent-mutated.json"
    [ -z "$(find "$af_dir/passes" -type f 2>/dev/null)" ] || fail 'a refused fallback envelope reached passes/'
    cp "$tmp/agent-policy.json" "$af_dir/policy.json"

    aw receipt --pass "$candidate" >/dev/null || fail 'the agent finder was refused as its own policy resolved it'
    cmp -s "$candidate" "$af_dir/passes/challenge-r1-gemini-low.json" || fail 'the receipt did not publish the candidate unchanged'
    canonical="$af_dir/passes/challenge-r1-gemini-low.json"
    [ "$(jq -r '.receipts[-1].digest' "$af_dir/run.json")" = "sha256:$(sha256_file "$candidate")" ] ||
        fail "challenge receipt did not bind the exact accepted bytes"
    cp "$af_dir/run.json" "$tmp/digested-run.json"
    aw receipt --pass "$candidate" >/dev/null
    printf '\n' >>"$canonical"
    expect_refused 'modified canonical replay' 'different content' aw receipt --pass "$canonical"
    cmp -s "$af_dir/run.json" "$tmp/digested-run.json" || fail "receipt replay rewrote the original digest"
    cp "$candidate" "$canonical"
    jq 'del(.receipts[-1].digest)' "$tmp/digested-run.json" >"$af_dir/run.json"
    aw receipt --pass "$candidate" >/dev/null || fail "legacy receipt replay was refused"
    jq -e '.receipts[-1] | has("digest") | not' "$af_dir/run.json" >/dev/null ||
        fail "legacy replay minted a digest from unverified bytes"
    cp "$tmp/digested-run.json" "$af_dir/run.json"
    if dispatch 0 >/dev/null; then fail 'a receipted slot was dispatched again'; fi
    # The other readers of a run directory pass over candidates/.
    jq '.producer = {harness: "codex-cli", model: "gpt-6.3-astra", tier: "apex"} | .payload.finder = "codex-adversarial" | .payload.slot = "codex-adversarial"' \
        "$candidate" >"$tmp/agent-mutated.json"
    aw receipt --pass "$tmp/agent-mutated.json" >/dev/null
    aw ledger --stage challenge >/dev/null
    node "$asset_dir/validate-result-schemas.mjs" run "$af_dir/run.json" --receipts "$af_dir/run.json" --no-adjudications >/dev/null ||
        fail 'the run record does not validate beside candidates/'
    (cd "$repo" && node "$asset_dir/dev-flow-exit.mjs" --run "$af_dir" --stage challenge --policy .devflow.toml --rigor deep \
        --current-head "$head" --history "$af_dir/history.challenge.json" --heads "$af_dir/heads.json" --repo-root . \
        --verification-only --registry agent-registry.json --add-finder challenge:gemini-low --json) >"$tmp/agent-exit.json" 2>&1 || true
    jq -e '.action == "adjudicate" and .stage == "challenge"' "$tmp/agent-exit.json" >/dev/null ||
        fail "the exit engine does not count the agent finder's pass: $(head -c 900 "$tmp/agent-exit.json")"
    pass "an agent finder's candidate is receipted only as the producer its run's policy resolved, and every other pass needs the role's tier"

    # The review stage, once per harness: both fill their slots of one round.
    af=run-agent-reviewer slate=s-agent-reviewer
    af_dir="$state/runs/$af"
    new_run "$af"
    write_plan "$slate" "902299:$af"
    acquire "$slate" alice
    jq --arg run "$af" '.run_id = $run' "$state/runs/run-agent-finder/branch.json" >"$af_dir/branch.json"
    node "$asset_dir/devflow-policy.mjs" resolve --policy "$repo/.devflow.toml" --registry "$repo/agent-registry.json" --taskfile-dir "$source_root" \
        --rigor deep --add-finder review:gemini-reviewer --add-finder review:claude-reviewer --json >"$af_dir/policy.json"
    for step in claim:1 implement:2 verify:3 review:4; do
        aw transition --stage "${step%:*}" --exit fixture --at "2026-01-01T00:0${step#*:}:00Z" >/dev/null
    done
    while read -r tool harness finder; do
        entry="$(jq -c --arg finder "$finder" '.finder_models.review[] | select(.finder == $finder)' "$af_dir/policy.json")"
        {
            printf '#!/usr/bin/env bash\ngrep -q VERIFICATION-CHECKPOINT <<<"$*" && grep -q "Check the change." <<<"$*" || exit 9\ncat <<'"'"'ANSWER'"'"'\n'
            jq -n --arg head "$head" --arg finder "$finder" --arg tool "$tool" --argjson entry "$entry" '{stage: "review", round: 1, reviewed_head: $head,
                finder: $finder, slot: $finder, findings: [], counts: {P0: 0, P1: 0, P2: 0, P3: 0}} | tojson |
                if $tool == "agy" then {status: "SUCCESS", response: .}
                else {type: "result", subtype: "success", is_error: false, result: ., modelUsage: {($entry.cli_model): {}}} end'
            printf 'ANSWER\n'
        } >"$tmp/bin/$tool"
        chmod +x "$tmp/bin/$tool"
        candidate="$(cd "$repo" && FOREMAN_DEVCONTAINER='' "$support/stage-review.sh" review --policy "$af_dir/policy.json" --finder "$finder" --envelope \
            --run-id "$af" --head "$head" --stage review --round 1 --slot "$finder" --tier "$(jq -r .tier <<<"$entry")" \
            --record-dir "$af_dir" --base main 2>"$tmp/agent-dispatch.err")" || fail "$finder failed in the review stage: $(cat "$tmp/agent-dispatch.err")"
        jq -e --arg harness "$harness" --argjson entry "$entry" '.role == "reviewer" and .payload.stage == "review" and
            .producer == {harness: $harness, model: $entry.cli_model, tier: $entry.tier}' "$candidate" >/dev/null || fail "wrong reviewer envelope: $(cat "$candidate")"
        aw receipt --pass "$candidate" >/dev/null || fail "the receipt refused $finder in the review stage"
        cmp -s "$candidate" "$af_dir/passes/review-r1-$finder.json" || fail "the receipt did not publish the pass of $finder"
        [ "$(jq -r '.receipts[-1].digest' "$af_dir/run.json")" = "sha256:$(sha256_file "$candidate")" ] ||
            fail "review receipt did not bind the exact accepted bytes"
        rm "$tmp/bin/$tool"
    done <<'ROWS'
agy antigravity gemini-reviewer
claude claude-code claude-reviewer
ROWS
    pass 'an agent finder of each harness runs in the review stage, and the receipt accepts its reviewer envelope'
)
