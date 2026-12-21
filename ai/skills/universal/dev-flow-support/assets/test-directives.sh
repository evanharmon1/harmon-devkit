#!/usr/bin/env bash
# test-directives.sh — regression tests for persisted human workflow
# directives (harmon-devkit#1008): run-record.mjs `directive`/`directive-state`,
# the transition/receipt/override/close guards, stage epochs, the semantic
# validator, the exit engine's dispatch refusal, the renderer's directive,
# stage-ledger and carried-findings projections, and the stage-outcome guard.
#
# The acceptance cases it covers, by name: interruption immediately before
# and after persistence, conflicting directives, a changed head, context
# compaction (every assertion after a directive is read back by a fresh
# process from run.json alone), and attempted default-path re-entry.
#
# Every writer case runs in a temporary fixture repository with a scrubbed Git
# environment, exactly as test-run-record.sh does. Run by task test:directives.
set -euo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

source_assets="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
source_root="$(git -C "$source_assets" rev-parse --show-toplevel)"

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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/directives.XXXXXX")"
tmp="$(cd "$tmp" && pwd -P)"
trap '[ -n "${KEEP_TMP:-}" ] || rm -rf "$tmp"' EXIT

# Execute tools from a current, isolated Git root, independent of the outer branch.
tool_root="$tmp/tool-root"
mkdir -p "$tool_root"
cp -R "$source_root/ai" "$tool_root/ai"
cp "$source_root/.devflow.toml" "$source_root/agent-registry.json" "$tool_root/"
git init -q -b main "$tool_root"
git -C "$tool_root" add ai .devflow.toml agent-registry.json
git -C "$tool_root" -c user.name=test -c user.email=test@example.test commit -qm 'controlled executing tools'
git -C "$tool_root" update-ref refs/remotes/origin/main HEAD
git -C "$tool_root" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
assets="$tool_root/ai/skills/universal/dev-flow-support/assets"
writer="$assets/run-record.mjs"
validator="$assets/validate-result-schemas.mjs"
engine="$assets/dev-flow-exit.mjs"
renderer="$assets/render-dev-flow.mjs"
monitor="$assets/../../orchestrate/assets/dev-flow-monitor.sh"

# Lifecycle fixtures stay offline: stage-label projection reads an open issue
# with no labels, and nothing else is reached.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
if [ "$1" = "label" ] && [ "$2" = "list" ]; then printf '[]\n'; else printf '%s\n' '{"state":"OPEN","labels":[]}'; fi
GH
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

repo="$tmp/repo"
git init -q -b main "$repo"
git -C "$repo" config user.name t
git -C "$repo" config user.email t@t
git -C "$repo" commit -q --allow-empty -m init
printf '{"trusted_orchestrator_actor_ids": [12345]}\n' >"$repo/agent-registry.json"
git -C "$repo" add agent-registry.json
git -C "$repo" commit -q -m registry
git -C "$repo" update-ref refs/remotes/origin/main HEAD
git -C "$repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
state="$repo/.git/dev-flow-v2"

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# new_run RUN — a kicked-off record, activated on branch fixture-RUN, whose
# branch exists in the fixture so the writer can read its live head.
new_run() {
    local run_id="$1" branch="fixture-$1" active_state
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
    printf 'fixture\n' >"$state/runs/$run_id/owner-slate"
    active_state="$("$monitor" active-path --branch "$branch" --repo-root "$repo")"
    "$monitor" activate --active-state "$active_state" --run-id "$run_id" --branch "$branch" \
        --expected-predecessor absent --expected-generation 0 --registry-revision "$(git -C "$repo" rev-parse HEAD)" \
        --writer feature-owner --repo-root "$repo" >/dev/null
    rm "$state/runs/$run_id/owner-slate"
    git -C "$repo" branch -f "$branch" HEAD
    printf '{"version":1,"run_id":"%s","branch":"%s"}\n' "$run_id" "$branch" >"$state/runs/$run_id/branch.json"
}

write_plan() {
    local slate="$1"
    shift
    mkdir -p "$state/slates/$slate"
    PLAN_SLATE="$slate" PLAN_LANES="$*" PLAN_WRITER="$writer" node --input-type=module -e '
      const { chainDigest } = await import(process.env.PLAN_WRITER)
      const entries = process.env.PLAN_LANES.split(" ").map((pair) => pair.split(":"))
      const policy = {
        rigor: "deep", rigor_source: "default",
        caps: { challenge: 1, review: 1, integration: 1, remediation: 1, min_rounds: 1, wall_clock_min: 60 },
        breadth: { max_agent_runs: 20, max_parallel_agents: 1 },
        strategy: "plan", strategy_source: "default",
        role_tiers: { orchestrator: "apex", implementer: "frontier", challenger: "apex", reviewer: "frontier", integrator: "economy" },
        operator_pins: [],
      }
      const plan = {
        base_sha: "a".repeat(40), policy,
        dispatcher: { kind: "interactive", parallel_cap: 1, foreman_max_parallel: null },
        issues: entries.map(([n]) => ({ number: Number(n), title: `Issue ${n}`, url: `https://example.test/issues/${n}`,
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
}

(cd "$repo" && node "$writer" lock acquire --slate s1 --session alice --issues 21,22,23,24,25,26,27,28,29,30,31,32,33) >"$tmp/token"
token="$(cat "$tmp/token")"
[[ "$token" =~ ^[0-9a-f]{64}$ ]] || fail "lock acquire printed no token"
write_plan s1 21:run-d 22:run-e 23:run-f 24:run-g 25:run-h 26:run-i 27:run-j 28:run-k 29:run-l 30:run-m 31:run-n 32:run-o 33:run-p
new_run run-d
new_run run-e
new_run run-f
new_run run-g
new_run run-h
new_run run-i
new_run run-j
new_run run-k
new_run run-l
new_run run-m
new_run run-n
new_run run-o
new_run run-p

# The fixture issue has no GitHub identity, so the best-effort stage-label
# projection reports a skip on stderr after each committed write; drop only that.
rr() { (cd "$repo" && RUN_RECORD_OWNER_TOKEN="$token" node "$writer" "$@" --slate s1 --session alice) 2> >(grep -v '^stage-labels: ' >&2); }
dstate() { (cd "$repo" && node "$writer" directive-state --run-id "$1"); }
head_of() { git -C "$repo" rev-parse "refs/heads/fixture-$1"; }
expect_refused() {
    local label="$1" pattern="$2" output rc=0
    shift 2
    output="$("$@" 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || fail "$label: expected refusal (exit 1), got $rc: $output"
    grep -qF -- "$pattern" <<<"$output" || fail "$label: refusal did not mention '$pattern': $output"
}
no_candidates() {
    [ -z "$(find "$state" -name '*.candidate.*')" ] || fail "$1: a candidate file was left behind"
}
bind() {
    local dir="$state/runs/$1" pointer
    pointer="$("$monitor" active-path --branch "fixture-$1" --repo-root "$repo")"
    printf '%s\n' --from-stage "$2" --record-digest "sha256:$(sha256_file "$dir/run.json")" --generation "$(jq -r .generation "$pointer")"
}
advance() {
    local run_id="$1" from="$2" binding=() line
    shift 2
    while IFS= read -r line; do binding+=("$line"); done < <(bind "$run_id" "$from")
    rr transition --run-id "$run_id" "$@" "${binding[@]}"
}

d_run="$state/runs/run-d/run.json"
e_run="$state/runs/run-e/run.json"
f_run="$state/runs/run-f/run.json"

# -- walk run-d into challenge: the first challenge entry opens epoch 1 -------
for step in "claim:kicked:00:01" "implement:claimed:00:02" "verify:implemented:00:03" "challenge:verified:00:04"; do
    IFS=: read -r stage exit mm ss <<<"$step"
    rr transition --run-id run-d --stage "$stage" --exit "$exit" --at "2026-01-01T00:${mm}:${ss}Z" >/dev/null
done
[ "$(jq -c '.stage_transitions[-1].epoch' "$d_run")" = '{"number":1,"round":1,"invocations":0}' ] ||
    fail "the first challenge entry did not record epoch 1, round 1, 0 invocations: $(jq -c '.stage_transitions[-1]' "$d_run")"
[ "$(jq -c '.stage_transitions[3] | has("epoch")' "$d_run")" = false ] || fail "a verify entry recorded an epoch"
pass "a challenge transition records its epoch, round-within-epoch and run-wide invocations"

# Round 1 is receipted (a pass the orchestrator collected) but not adjudicated.
jq '.receipts += [{kind: "pass", file: "challenge-r1-codex-adversarial"}]' "$d_run" >"$tmp/r.json" && mv "$tmp/r.json" "$d_run"
head_d="$(head_of run-d)"
stop=(directive --run-id run-d --kind stop-stage --to-stage review --actor maintainer --source 'operator session dec21'
    --instruction 'Fix the round-one findings and move straight to review; no more challenge rounds.' --head "$head_d")

# -- interruption immediately BEFORE persistence -----------------------------
cp "$d_run" "$tmp/d-before.json"
expect_refused "unadjudicated round" "challenge round 1 is receipted but not adjudicated" \
    rr "${stop[@]}" --at 2026-01-01T00:05:00Z
cmp -s "$d_run" "$tmp/d-before.json" || fail "a refused directive changed run.json"
mkdir -p "$state/runs/run-d/adjudications"
jq -n '{schema: 2, run_id: "run-d", stage: "challenge", round: 1, reviewed_head: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  adjudications: [
    {finding_id: "challenge-r1-codex-adversarial-1", reviewer_priority: "P1", adjudicated_priority: "P1", disposition: "fix", reason: "r", evidence: "e", override: null},
    {finding_id: "challenge-r1-codex-adversarial-2", reviewer_priority: "P2", adjudicated_priority: "P2", disposition: "decline", reason: "r", evidence: "e", override: null}
  ]}' >"$state/runs/run-d/adjudications/challenge-r1.json"
expect_refused "changed head" "is not the branch head" \
    rr directive --run-id run-d --kind stop-stage --to-stage review --actor maintainer --source s --instruction i \
    --head "$(printf 'c%.0s' {1..40})" --at 2026-01-01T00:05:00Z
expect_refused "unknown carry" "--carry challenge-r9-x-1 is not an adjudicated finding" \
    rr "${stop[@]}" --carry challenge-r9-x-1 --at 2026-01-01T00:05:00Z
cmp -s "$d_run" "$tmp/d-before.json" || fail "a refused directive changed run.json"
no_candidates "refused directives"
[ "$(dstate run-d | jq -c '[.directives, .ended_stages, .pending_destination]')" = '[0,{},null]' ] ||
    fail "a resumed reader saw a directive that was never persisted"
pass "interruption before persistence: refusals (unadjudicated round, changed head, unknown carry) leave run.json byte-identical and no directive in force"

# -- persistence --------------------------------------------------------------
out="$(rr "${stop[@]}" --at 2026-01-01T00:05:00Z)"
[[ "$out" == *"directive #0 (stop-stage by maintainer)"* ]] || fail "directive write reported: $out"
jq -e --arg head "$head_d" '.directives == [{
    seq: 0, kind: "stop-stage", actor: "maintainer",
    instruction: "Fix the round-one findings and move straight to review; no more challenge rounds.",
    source: "operator session dec21", at: "2026-01-01T00:05:00Z", head: $head, transition_index: 4,
    from_stage: "challenge", to_stage: "review", ended_stages: ["challenge"], cap: null,
    carried_findings: [{finding_id: "challenge-r1-codex-adversarial-1", adjudicated_priority: "P1"}],
    prev_digest: "genesis", digest: .directives[0].digest}]' "$d_run" >/dev/null ||
    fail "the directive did not persist every field: $(jq -c '.directives' "$d_run")"
[ "$(jq '.stage_transitions | length' "$d_run")" = 5 ] || fail "persisting a directive also moved the run"
[ "$(jq -r '.stage_transitions[-1] | has("exit")' "$d_run")" = false ] || fail "the directive closed the open stage itself"
pass "a stop-stage directive persists actor, timestamp, source, head, source/destination stage and the computed carry before any transition"

# -- interruption immediately AFTER persistence, then a head move ---------------
cp "$d_run" "$tmp/d-after.json"
[ "$(rr "${stop[@]}" --at 2026-01-01T00:05:00Z)" = "no change (already recorded)" ] || fail "an exact replay was not a no-op"
git -C "$repo" commit -q --allow-empty -m "round-one fix"
git -C "$repo" branch -f fixture-run-d HEAD
[ "$(rr "${stop[@]}")" = "no change (already recorded)" ] || fail "a replay after the fix push moved the head was not a no-op"
cmp -s "$d_run" "$tmp/d-after.json" || fail "a replay changed run.json"
summary="$(dstate run-d)"
[ "$(jq -c '[.open_stage, .ended_stages.challenge.seq, .pending_destination.stage, .carried_findings[0].finding_id]' <<<"$summary")" = \
    '["challenge",0,"review","challenge-r1-codex-adversarial-1"]' ] || fail "a fresh reader did not reconstruct the directive: $summary"
pass "interruption after persistence: a replay (same --at, or after the head moved) is a no-op, and a fresh process reconstructs the ended stage and destination from run.json alone"

# -- the ended stage takes no more work --------------------------------------
printf '%s\n' '{"role":"challenger","payload":{"stage":"challenge","round":2,"finder":"codex-adversarial"}}' >"$tmp/pass.json"
expect_refused "receipt into an ended stage" "challenge was ended by directive #0" rr receipt --run-id run-d --pass "$tmp/pass.json"
expect_refused "upward override of an ended stage" "challenge was ended by directive #0" \
    rr upward-override --run-id run-d --stage challenge --round 2 --actor maintainer --instruction 'one more' \
    --policy "$tool_root/.devflow.toml" --merge-base-policy-absent
cmp -s "$d_run" "$tmp/d-after.json" || fail "a refused write changed run.json"
pass "an ended stage admits no new pass and no upward override"

# -- attempted default-path re-entry ------------------------------------------
rr transition --run-id run-d --stage implement --exit "ended by directive #0" --at 2026-01-01T00:06:00Z >/dev/null
rr transition --run-id run-d --stage verify --exit fixed --at 2026-01-01T00:07:00Z >/dev/null
cp "$d_run" "$tmp/d-verify.json"
expect_refused "default re-entry" "stage challenge was ended by directive #0 (stop-stage by maintainer); re-entering it needs a newer directive" \
    rr transition --run-id run-d --stage challenge --exit green --at 2026-01-01T00:08:00Z
expect_refused "bypassed destination" "directs the run to review; security is not on the way there" \
    rr transition --run-id run-d --stage security --exit green --at 2026-01-01T00:08:00Z
cmp -s "$d_run" "$tmp/d-verify.json" || fail "a refused re-entry changed run.json"
rr transition --run-id run-d --stage review --exit green --at 2026-01-01T00:08:00Z >/dev/null
[ "$(jq -c '.stage_transitions[-1] | [.stage, .epoch]' "$d_run")" = '["review",{"number":1,"round":1,"invocations":0}]' ] ||
    fail "review did not open its own epoch 1"
[ "$(dstate run-d | jq -c '.pending_destination')" = null ] || fail "reaching the destination left it pending"
pass "after a restart the default flow cannot re-enter the ended challenge or bypass the destination; the destination opens normally"

# -- conflicting directives: a newer instruction reopens, a newer one ends ----
head_d="$(head_of run-d)"
rr directive --run-id run-d --kind move-to-stage --to-stage challenge --actor maintainer --source 'operator session dec21' \
    --instruction 'Actually run one more challenge pass first.' --head "$head_d" --at 2026-01-01T00:09:00Z >/dev/null
rr transition --run-id run-d --stage implement --exit "redirected by directive #1" --at 2026-01-01T00:10:00Z >/dev/null
rr transition --run-id run-d --stage verify --exit green --at 2026-01-01T00:11:00Z >/dev/null
rr transition --run-id run-d --stage challenge --exit green --at 2026-01-01T00:12:00Z >/dev/null
[ "$(jq -c '.stage_transitions[-1].epoch' "$d_run")" = '{"number":2,"round":1,"invocations":1}' ] ||
    fail "the directive-authorized reopen did not open epoch 2 at invocation 1: $(jq -c '.stage_transitions[-1]' "$d_run")"
rr directive --run-id run-d --kind stop-stage --to-stage review --actor maintainer --source 'operator session dec21' \
    --instruction 'Stop challenge again; go to review.' --head "$head_d" --at 2026-01-01T00:13:00Z >/dev/null
advance run-d challenge --stage review --exit "ended by directive #2" --at 2026-01-01T00:14:00Z >/dev/null
# An explicit redirect into review, which already ran, is a human reopen: epoch 2.
[ "$(jq -c '.stage_transitions[-1].epoch' "$d_run")" = '{"number":2,"round":1,"invocations":0}' ] ||
    fail "the directive-authorized return to review did not open review epoch 2: $(jq -c '.stage_transitions[-1]' "$d_run")"
rr transition --run-id run-d --stage implement --exit fixing --at 2026-01-01T00:15:00Z >/dev/null
rr transition --run-id run-d --stage verify --exit green --at 2026-01-01T00:16:00Z >/dev/null
expect_refused "re-entry after the newest directive ended it again" "stage challenge was ended by directive #2" \
    rr transition --run-id run-d --stage challenge --exit green --at 2026-01-01T00:17:00Z
pass "conflicting directives resolve latest-first: a newer redirect reopens challenge in epoch 2, a newer stop ends it again"

# -- extend-cap projects into cap_authorizations in the same write -----------
rr transition --run-id run-d --stage review --exit green --at 2026-01-01T00:17:00Z >/dev/null
rr directive --run-id run-d --kind extend-cap --cap-stage review --cap-round 2 --actor maintainer --source 'operator session dec21' \
    --instruction 'Authorize review round 2 above the cap.' --head "$head_d" --at 2026-01-01T00:18:00Z >/dev/null
jq -e '.cap_authorizations == [{stage: "review", round: 2, actor: "maintainer", instruction: "Authorize review round 2 above the cap.", at: "2026-01-01T00:18:00Z"}]
    and .directives[-1].cap == {stage: "review", round: 2} and .directives[-1].to_stage == null' "$d_run" >/dev/null ||
    fail "extend-cap did not project its cap authorization"
expect_refused "duplicate cap authorization" "duplicates cap_authorizations" \
    rr directive --run-id run-d --kind extend-cap --cap-stage review --cap-round 2 --actor other --source s --instruction again --head "$head_d"
pass "extend-cap records the directive and its identical cap_authorizations[] entry; the cap predicate is unchanged"
cp "$d_run" "$tmp/d-final.json"

# -- A, B, A: a renewed instruction is recorded; an exact replay is not -----
count() { jq '.directives | length' "$d_run"; }
before="$(count)"
renew=(--run-id run-d --kind move-to-stage --actor maintainer --source 'operator session dec21' --head "$head_d")
rr directive "${renew[@]}" --to-stage security --instruction 'After this review, go to security.' --at 2026-01-01T00:19:00Z >/dev/null
rr directive "${renew[@]}" --to-stage implement --instruction 'No: fix the review findings first.' --at 2026-01-01T00:20:00Z >/dev/null
rr directive "${renew[@]}" --to-stage security --instruction 'After this review, go to security.' --at 2026-01-01T00:21:00Z >/dev/null
[ "$(count)" = "$((before + 3))" ] || fail "A, B, A recorded $(($(count) - before)) directives, not 3 — the renewed A was lost"
[ "$(dstate run-d | jq -r '.pending_destination.stage')" = security ] || fail "the renewed instruction is not the one in force"
cp "$d_run" "$tmp/d-aba.json"
[ "$(rr directive "${renew[@]}" --to-stage implement --instruction 'No: fix the review findings first.' --at 2026-01-01T00:20:00Z)" = "no change (already recorded)" ] ||
    fail "an exact replay of an earlier directive was appended again"
[ "$(rr directive "${renew[@]}" --to-stage security --instruction 'After this review, go to security.')" = "no change (already recorded)" ] ||
    fail "a retry of the most recent directive without --at was appended again"
cmp -s "$d_run" "$tmp/d-aba.json" || fail "a replay changed run.json"
pass "A, B, A on an unchanged stage and head records the renewed instruction; exact replays and a retry of the latest stay no-ops"

# -- an unfulfilled upward override is withdrawn by the stop that ends its stage
for step in "claim:kicked:00:01" "implement:claimed:00:02" "verify:implemented:00:03" "challenge:verified:00:04"; do
    IFS=: read -r stage exit mm ss <<<"$step"
    rr transition --run-id run-f --stage "$stage" --exit "$exit" --at "2026-01-01T00:${mm}:${ss}Z" >/dev/null
done
mkdir -p "$state/runs/run-f/adjudications"
jq -n '{schema: 2, run_id: "run-f", stage: "challenge", round: 1, reviewed_head: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  adjudications: [{finding_id: "challenge-r1-codex-adversarial-1", reviewer_priority: "P2", adjudicated_priority: "P2", disposition: "decline", reason: "r", evidence: "e", override: null}]}' \
    >"$state/runs/run-f/adjudications/challenge-r1.json"
# The converged round 1, then an operator's extra pass (the shape upward-override writes).
jq '.receipts += [{kind: "pass", file: "challenge-r1-codex-adversarial"}]
    | .upward_overrides = [{stage: "challenge", round: 2, actor: "maintainer", instruction: "one more challenge pass", at: "2026-01-01T00:05:00Z"}]
    | .interventions += [{kind: "other", at: "2026-01-01T00:05:00Z", note: "upward override: challenge round 2 (maintainer): one more challenge pass"}]' \
    "$f_run" >"$tmp/f.json" && mv "$tmp/f.json" "$f_run"
expect_refused "leaving with an override owed" "an upward override of challenge round 2 (maintainer) is outstanding" \
    rr transition --run-id run-f --stage implement --exit stopping --at 2026-01-01T00:06:00Z
# A redirect that leaves challenge open withdraws the grant by the same
# admission rule as dispatch: routed to implement (off the route) it is
# revoked in the same write and the run can leave; routed to review (on the
# way) it stays. Both probes run on a snapshot, restored before the stop below.
cp "$f_run" "$tmp/f-granted.json"
rr directive --run-id run-f --kind move-to-stage --to-stage review --actor maintainer --source 'operator session dec21' \
    --instruction 'Then go to review.' --head "$(head_of run-f)" --at 2026-01-01T00:05:30Z >/dev/null ||
    fail "a redirect on the way past challenge was refused"
jq -e '.upward_overrides[0].revocation == null' "$f_run" >/dev/null || fail "a grant on the route was withdrawn"
cp "$tmp/f-granted.json" "$f_run"
rr directive --run-id run-f --kind move-to-stage --to-stage implement --actor maintainer --source 'operator session dec21' \
    --instruction 'Go fix it first.' --head "$(head_of run-f)" --at 2026-01-01T00:05:30Z >/dev/null ||
    fail "a redirect off the route was refused"
jq -e '.upward_overrides[0].revocation == {actor: "maintainer", instruction: "superseded by directive #0 (move-to-stage by maintainer): Go fix it first.", at: "2026-01-01T00:05:30Z"}
    and (.interventions[-1].note == "revoked upward override: challenge round 2 (maintainer): superseded by directive #0 (move-to-stage by maintainer)")' \
    "$f_run" >/dev/null || fail "an off-route redirect left the grant outstanding: $(jq -c '.upward_overrides' "$f_run")"
rr transition --run-id run-f --stage implement --exit "directive #0 destination" --at 2026-01-01T00:05:40Z >/dev/null ||
    fail "the run could not follow the redirect"
cp "$tmp/f-granted.json" "$f_run"
pass "a redirect withdraws an upward override it takes off the route in the same write, and keeps one on the way"
rr directive --run-id run-f --kind stop-stage --to-stage review --actor maintainer --source 'operator session dec21' \
    --instruction 'Skip the extra pass; go to review.' --head "$(head_of run-f)" --at 2026-01-01T00:06:00Z >/dev/null
jq -e '.upward_overrides[0].revocation == {actor: "maintainer", instruction: "superseded by directive #0 (stop-stage by maintainer): Skip the extra pass; go to review.", at: "2026-01-01T00:06:00Z"}
    and (.interventions[-1].note == "revoked upward override: challenge round 2 (maintainer): superseded by directive #0 (stop-stage by maintainer)")
    and (.directives | length) == 1' "$f_run" >/dev/null ||
    fail "the stop did not withdraw the unfulfilled override in the same write: $(jq -c '[.upward_overrides, .interventions[-1], (.directives|length)]' "$f_run")"
WRITER="$writer" node --input-type=module - "$f_run" <<'NODE'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { dirname } from 'node:path'
const { outstandingOverrides } = await import(process.env.WRITER)
const file = process.argv[2]
assert.deepEqual(outstandingOverrides(JSON.parse(readFileSync(file, 'utf8')), dirname(file), 'challenge'), [],
  'advance-to-integration and checkAdvanceBinding still see an outstanding override')
NODE
advance run-f challenge --stage review --exit "ended by directive #0" --at 2026-01-01T00:07:00Z >/dev/null
[ "$(jq -r '.stage_transitions[-1].stage' "$f_run")" = review ] || fail "the stopped stage could not be left"
node "$validator" run "$f_run" --receipts "$f_run" --adjudication "$state/runs/run-f/adjudications/challenge-r1.json" >/dev/null ||
    fail "the reconciled record does not validate"
pass "a stop-stage withdraws an unfulfilled upward override of the stage it ends in the same write, so the run is not deadlocked"

# -- an order the lifecycle cannot carry out is refused before persistence ---
# verify -> implement is no lifecycle edge, and fix-first never manufactures a
# route through another review or security, so "go back and fix" given at
# verify is refused with the reachable destinations and run.json unchanged.
# The legal fix path challenge -> implement -> verify -> review is covered by
# the restart and conflicting-directive cases above.
rr transition --run-id run-f --stage implement --exit "review findings to fix" --at 2026-01-01T00:08:00Z >/dev/null
rr transition --run-id run-f --stage verify --exit green --at 2026-01-01T00:09:00Z >/dev/null
cp "$f_run" "$tmp/f-before.json"
expect_refused "verify to implement" "move-to-stage no legal route from verify to implement" \
    rr directive --run-id run-f --kind move-to-stage --to-stage implement --actor maintainer --source 'operator session dec21' \
    --instruction 'Go back and fix the flaky test first.' --head "$(head_of run-f)" --at 2026-01-01T00:10:00Z
out="$(rr directive --run-id run-f --kind move-to-stage --to-stage implement --actor maintainer --source s --instruction i \
    --head "$(head_of run-f)" --at 2026-01-01T00:10:00Z 2>&1)" || true
grep -qF "name a destination reachable from verify: review, security, integration" <<<"$out" ||
    fail "the refusal does not name the reachable destinations: $out"
expect_usage() {
    local label="$1" pattern="$2" output rc=0
    shift 2
    output="$("$@" 2>&1)" || rc=$?
    [ "$rc" -eq 2 ] || fail "$label: expected usage refusal (exit 2), got $rc: $output"
    grep -qF -- "$pattern" <<<"$output" || fail "$label: refusal did not mention '$pattern': $output"
}
expect_usage "destination is the open stage" "names the open stage verify as its destination" \
    rr directive --run-id run-f --kind skip-stage --end review --to-stage verify --actor maintainer --source s \
    --instruction 'skip review' --head "$(head_of run-f)" --at 2026-01-01T00:10:00Z
cmp -s "$f_run" "$tmp/f-before.json" || fail "a refused order changed run.json"
[ "$(dstate run-f | jq -c '[.directives, .pending_destination]')" = '[1,null]' ] || fail "a refused order is in force"
# The same impossible order written by hand, correctly chained, is rejected too.
WRITER="$writer" node --input-type=module - "$tmp/f-before.json" "$tmp/f-forged.json" "$(head_of run-f)" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const { chainDigest } = await import(process.env.WRITER)
const { DIRECTIVE_CONTENT_FIELDS } = await import(new URL('lib/directives.mjs', `file://${process.env.WRITER}`).href)
const [source, target, head] = process.argv.slice(2)
const run = JSON.parse(readFileSync(source, 'utf8'))
const content = { kind: 'move-to-stage', actor: 'maintainer', instruction: 'Go back and fix.', source: 'operator session',
  at: '2026-01-01T00:10:00Z', head, transition_index: run.stage_transitions.length - 1, from_stage: 'verify',
  to_stage: 'implement', ended_stages: [], cap: null, carried_findings: [] }
const prev = run.directives.at(-1).digest
run.directives.push({ seq: run.directives.length, ...content, prev_digest: prev,
  digest: chainDigest(Object.fromEntries(DIRECTIVE_CONTENT_FIELDS.map((field) => [field, content[field]])), prev) })
writeFileSync(target, JSON.stringify(run))
NODE
forged="$(node "$validator" run "$tmp/f-forged.json" 2>&1)" && fail "the validator accepted a hand-written impossible order"
grep -qF "to_stage: no legal route from verify to implement" <<<"$forged" || fail "wrong rejection for the forged order: $forged"
# The legal subsequent instruction: once the run is in a stage that can
# enter implement, the same order is recorded and carried out.
rr transition --run-id run-f --stage review --exit green --at 2026-01-01T00:11:00Z >/dev/null
rr directive --run-id run-f --kind move-to-stage --to-stage implement --actor maintainer --source 'operator session dec21' \
    --instruction 'Go back and fix the flaky test first.' --head "$(head_of run-f)" --at 2026-01-01T00:12:00Z >/dev/null
rr transition --run-id run-f --stage implement --exit "directive #1 destination" --at 2026-01-01T00:13:00Z >/dev/null
[ "$(dstate run-f | jq -c '[.open_stage, .directives, .pending_destination]')" = '["implement",2,null]' ] ||
    fail "the legal subsequent order was not carried out"
node "$validator" run "$f_run" --receipts "$f_run" --adjudication "$state/runs/run-f/adjudications/challenge-r1.json" >/dev/null ||
    fail "the record does not validate after the legal order"
pass "an impossible order (verify to implement, or the open stage) is refused before persistence; the same order from review is recorded and carried out"

# -- the exit engine and skip-stage -------------------------------------------
for step in "claim:kicked:00:01" "implement:claimed:00:02" "verify:implemented:00:03"; do
    IFS=: read -r stage exit mm ss <<<"$step"
    rr transition --run-id run-e --stage "$stage" --exit "$exit" --at "2026-01-01T00:${mm}:${ss}Z" >/dev/null
done
rr directive --run-id run-e --kind skip-stage --end challenge --to-stage review --actor maintainer --source 'operator session dec21' \
    --instruction 'Skip challenge for this docs-only change.' --head "$(head_of run-e)" --at 2026-01-01T00:04:00Z >/dev/null
exit_engine() {
    rc=0
    out="$(node "$engine" --run "$state/runs/run-e" --policy "$tool_root/.devflow.toml" --current-head "$(head_of run-e)" --json "$@" 2>/dev/null)" || rc=$?
}
exit_engine --stage challenge
[ "$rc" = 2 ] || fail "the exit engine computed a challenge verdict for a skipped stage (exit $rc): $out"
[ "$(jq -r .code <<<"$out")" = stage-ended-by-directive ] || fail "the refusal carried no stage-ended-by-directive code: $out"
exit_engine --stage challenge --verification-only
[ "$rc" = 2 ] || fail "verification-only dispatched an ended stage (exit $rc): $out"
rr transition --run-id run-e --stage review --exit "skipped challenge by directive #0" --at 2026-01-01T00:05:00Z >/dev/null
exit_engine --stage review
[ "$rc" = 0 ] && [ "$(jq -r .outcome <<<"$out")" = continue ] ||
    fail "a directive-authorized verify -> review skip was read as illegal stage-skipping (exit $rc): $out"
pass "the exit engine refuses to dispatch a directive-ended stage and accepts the directive-authorized skip"

# -- cancel-workflow is final ---------------------------------------------------
rr directive --run-id run-e --kind cancel-workflow --actor maintainer --source 'operator session dec21' \
    --instruction 'Cancel this run.' --head "$(head_of run-e)" --at 2026-01-01T00:06:00Z >/dev/null
cancel=(directive --run-id run-e --kind cancel-workflow --actor maintainer --source 'operator session dec21'
    --instruction 'Cancel this run.' --head "$(head_of run-e)" --at 2026-01-01T00:06:00Z)
cp "$e_run" "$tmp/e-cancelled.json"
[ "$(rr "${cancel[@]}")" = "no change (already recorded)" ] || fail "an exact replay of the cancellation was refused or appended"
# The ordinary retry, without --at, matches the latest directive too.
[ "$(rr "${cancel[@]:0:${#cancel[@]}-2}")" = "no change (already recorded)" ] || fail "a retry of the cancellation without --at was refused or appended"
# A different --carry is a different instruction: refused after cancellation, never silently dropped.
expect_refused "cancellation retried with a different carry" "refused:" \
    rr "${cancel[@]}" --carry review-r1-codex-cli-1
expect_refused "new directive after cancel" "cancelled by directive #1" \
    rr directive --run-id run-e --kind move-to-stage --to-stage implement --actor maintainer --source s --instruction i \
    --head "$(head_of run-e)" --at 2026-01-01T00:06:30Z
cmp -s "$e_run" "$tmp/e-cancelled.json" || fail "a replay or refused directive after cancel changed run.json"
expect_refused "transition after cancel" "cancelled by directive #1" \
    rr transition --run-id run-e --stage implement --exit x --at 2026-01-01T00:07:00Z
expect_refused "cap authorization after cancel" "cancelled by directive #1" \
    rr authorize-cap --run-id run-e --stage review --round 2 --actor m --instruction i --at 2026-01-01T00:07:00Z
expect_refused "escalated close after cancel" "it ends only as abandoned" \
    rr close --run-id run-e --outcome escalated --exit cancelled --at 2026-01-01T00:07:00Z
rr close --run-id run-e --outcome abandoned --exit "cancelled by directive #1" --at 2026-01-01T00:07:00Z >/dev/null
[ "$(jq -r .outcome "$e_run")" = abandoned ] || fail "the cancelled run did not close abandoned"
cp "$e_run" "$tmp/e-closed.json"
[ "$(rr "${cancel[@]}")" = "no change (already recorded)" ] || fail "an exact replay of the cancellation after close was refused"
cmp -s "$e_run" "$tmp/e-closed.json" || fail "a replay after close changed run.json"
pass "after cancel-workflow nothing is entered or authorized, the run ends only as abandoned, and an exact replay of the cancellation stays a no-op"

# -- the validator: tampering, removal, replay and epoch rules ----------------
validate() { node "$validator" run "$1" --receipts "$1" --adjudication "$state/runs/run-d/adjudications/challenge-r1.json" 2>&1; }
expect_invalid() {
    local label="$1" pattern="$2" file="$3" output rc=0
    output="$(validate "$file")" || rc=$?
    [ "$rc" -ne 0 ] || fail "$label: the validator accepted it"
    grep -qF -- "$pattern" <<<"$output" || fail "$label: rejection did not mention '$pattern': $output"
}
validate "$tmp/d-final.json" >/dev/null || fail "the writer's own record does not validate: $(validate "$tmp/d-final.json")"
jq '.directives[0].ended_stages = []' "$tmp/d-final.json" >"$tmp/v.json"
expect_invalid "edited directive" "directives[0].digest: does not match its own content" "$tmp/v.json"
jq 'del(.directives[0])' "$tmp/d-final.json" >"$tmp/v.json"
expect_invalid "removed directive" "directives" "$tmp/v.json"
# The default-flow return to review continues epoch 2; claiming a third is a lie.
[ "$(jq -c '.stage_transitions[-1].epoch' "$tmp/d-final.json")" = '{"number":2,"round":1,"invocations":0}' ] ||
    fail "a default-flow re-entry did not continue the current epoch"
jq '.stage_transitions[-1].epoch.number = 3' "$tmp/d-final.json" >"$tmp/v.json"
expect_invalid "re-numbered epoch" "epoch.number: 3 disagrees with the directive replay (2)" "$tmp/v.json"
jq '.stage_transitions[-1].epoch.round = 2' "$tmp/d-final.json" >"$tmp/v.json"
expect_invalid "epoch round out of step" "within epoch 2 the round advances with invocations" "$tmp/v.json"
jq '.stage_transitions += [{stage: "challenge", entered_at: "2026-01-01T00:19:00Z"}] | .stage_transitions[-2].exit = "x"' "$tmp/d-verify.json" >"$tmp/v.json"
expect_invalid "hand-written re-entry" "stage challenge was ended by directive #0" "$tmp/v.json"
jq '.cap_authorizations = []' "$tmp/d-final.json" >"$tmp/v.json"
expect_invalid "extend-cap without its projection" "has no identical cap_authorizations[] entry" "$tmp/v.json"
# A rescaled carry re-signed with a valid chain is still the wrong priority.
WRITER="$writer" node --input-type=module - "$tmp/d-final.json" "$tmp/v.json" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const { chainDigest } = await import(process.env.WRITER)
const { DIRECTIVE_CONTENT_FIELDS } = await import(new URL('lib/directives.mjs', `file://${process.env.WRITER}`).href)
const [source, target] = process.argv.slice(2)
const record = JSON.parse(readFileSync(source, 'utf8'))
record.directives[0].carried_findings[0].adjudicated_priority = 'P2'
let prev = 'genesis'
for (const entry of record.directives) {
  entry.prev_digest = prev
  entry.digest = chainDigest(Object.fromEntries(DIRECTIVE_CONTENT_FIELDS.map((field) => [field, entry[field]])), prev)
  prev = entry.digest
}
writeFileSync(target, JSON.stringify(record))
NODE
expect_invalid "rescaled carry" "a directive never rescales a finding" "$tmp/v.json"
pass "the validator rejects an edited or removed directive, a re-numbered epoch, a hand-written re-entry, an unprojected extend-cap and a rescaled carry"

# -- the renderer: one directive line in the ledger and the handoff ----------
record="$tmp/record"
cp -R "$source_root/ai/schemas/fixtures/render/record" "$record"
WRITER="$writer" node --input-type=module - "$record/run.json" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const { chainDigest } = await import(process.env.WRITER)
const { DIRECTIVE_CONTENT_FIELDS } = await import(new URL('lib/directives.mjs', `file://${process.env.WRITER}`).href)
const [file] = process.argv.slice(2)
const run = JSON.parse(readFileSync(file, 'utf8'))
const content = {
  kind: 'stop-stage', actor: 'maintainer', instruction: 'Fix it | then go to review', source: 'operator session',
  at: '2026-08-30T11:30:00Z', head: '1'.repeat(40), transition_index: 4, from_stage: 'challenge', to_stage: 'review',
  ended_stages: ['challenge'], cap: null,
  carried_findings: [{ finding_id: 'challenge-r1-codex-cli-1', adjudicated_priority: 'P1' }],
}
const digest = chainDigest(Object.fromEntries(DIRECTIVE_CONTENT_FIELDS.map((field) => [field, content[field]])), 'genesis')
run.directives = [{ seq: 0, ...content, prev_digest: 'genesis', digest }]
writeFileSync(file, JSON.stringify(run, null, 2))
NODE
render() { node "$renderer" "$@" --record "$record" 2>&1; }
deferred="$(render deferred-findings)" || fail "deferred-findings failed: $deferred"
grep -qF -- '- [ ] `challenge-r1-codex-cli-1`' <<<"$deferred" || fail "the carried P1 is not an unchecked deferred finding: $deferred"
grep -qF -- 'carried: directive #0 (stop-stage by maintainer)' <<<"$deferred" || fail "the carry reason is not rendered: $deferred"
readiness="$(render readiness-input --head "$(printf '2%.0s' {1..40})")" || fail "readiness-input failed: $readiness"
jq -e '.deferred_findings.unsettled | any(.finding_id == "challenge-r1-codex-cli-1" and .carried_by == 0 and .adjudicated_priority == "P1")' <<<"$readiness" >/dev/null ||
    fail "readiness-input does not hold the carried finding open: $readiness"
section="$(render directives)" || fail "directives failed: $section"
ledger="$(render stage-ledger)" || fail "stage-ledger failed: $ledger"
line="$(grep -F -- '- #0 ' <<<"$section" | sed 's/^- //')"
[ -n "$line" ] || fail "the directives section rendered no directive: $section"
grep -qF -- "| **Directive** | $line |" <<<"$ledger" || fail "the ledger's directive row is not the handoff's line
section: $line
ledger: $ledger"
grep -qF -- 'Fix it \| then go to review' <<<"$line" || fail "an instruction pipe was not escaped: $line"
grep -qF -- '| **Next** | default flow — no pending directive; never re-enter challenge without a newer directive |' <<<"$ledger" ||
    fail "the ledger's Next row does not carry the ended stage: $ledger"
# A carry at its adjudicated priority whose source adjudication is not supplied
# is an error on every actionable projection, never an empty unsettled list:
# for a run.json supplied with no adjudication at all (here with the verdict
# and policy blocker-comment needs), and for partial data that omits the
# carried round while supplying others.
nosource="$tmp/record-nosource"
cp -R "$record" "$nosource"
rm "$nosource/adjudications/challenge-r1.json" "$nosource/passes/challenge-r1-codex-cli.json"
alone="$tmp/record-alone"
mkdir -p "$alone"
cp "$source_root/ai/schemas/fixtures/run.schema/valid/directives-extend-cap-then-stop.json" "$alone/run.json"
cp "$record/policy.json" "$record/verdict.json" "$alone/"
for which in alone nosource; do
    for command in deferred-findings readiness-input blocker-comment; do
        dir="$alone"
        [ "$which" = alone ] || dir="$nosource"
        out="$(node "$renderer" "$command" --record "$dir" --head "$(printf '2%.0s' {1..40})" 2>&1)" &&
            fail "$which $command rendered a carried finding without its source adjudication: $out"
        if [ "$which" = alone ]; then
            grep -qF 'needs its source adjudication' <<<"$out" || fail "$which $command failed for another reason: $out"
        else
            grep -qE 'needs its source adjudication|no supplied adjudication document adjudicates' <<<"$out" ||
                fail "$which $command failed for another reason: $out"
        fi
    done
done
pass "a carried adjudicated finding without its source adjudication is refused by every actionable projection"
jq '.settlements += [{finding_id: "challenge-r1-codex-cli-1", disposition: "fix", settled_at: "2026-08-30T13:08:00Z", reference: {type: "sha", value: "c0ffeec0ffeec0ffeec0ffeec0ffeec0ffeec0ff"}}]' \
    "$record/run.json" >"$tmp/run.json" && mv "$tmp/run.json" "$record/run.json"
deferred="$(render deferred-findings)" || fail "a carried finding's settlement was refused: $deferred"
grep -qF -- '- [x] `challenge-r1-codex-cli-1`' <<<"$deferred" || fail "a settled carry is not checked: $deferred"
jq '.directives[0].carried_findings[0].adjudicated_priority = "P2"' "$record/run.json" >"$tmp/run.json" && mv "$tmp/run.json" "$record/run.json"
out="$(render deferred-findings)" && fail "the renderer accepted a tampered carry: $out"
pass "the ledger and the PR handoff render the same persisted directive; carried findings stay unchecked until settled"

# -- the stage-outcome guard --------------------------------------------------
STAGE_OUTCOME="$assets/lib/stage-outcome.mjs" node --input-type=module - "$tmp/d-verify.json" <<'NODE'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
const { mapStageExit } = await import(process.env.STAGE_OUTCOME)
const record = JSON.parse(readFileSync(process.argv[2], 'utf8'))
const context = { run: { run_id: 'run-d', generation: 1 }, head: 'a'.repeat(40), record }
const blocked = mapStageExit('push-fix-round.sh', 0, { ...context, nextStage: 'challenge' })
assert.equal(blocked.outcome, 'terminal-blocker')
assert.match(blocked.next_action.reason, /ended by directive #0/)
assert.equal(mapStageExit('push-fix-round.sh', 0, { ...context, nextStage: 'review' }).next_action.stage, 'review')
const { record: _omitted, ...legacy } = context
assert.equal(mapStageExit('push-fix-round.sh', 0, { ...legacy, nextStage: 'challenge' }).outcome, 'progress')
NODE
pass "a stage-outcome progress row never continues into a directive-ended stage when the record is supplied"

# -- legacy records: the first stamped entry after an epochless fix round -----
legacy="$source_root/ai/schemas/fixtures/run.schema/valid/epoch-first-stamp-after-legacy-fix-round.json"
DIRECTIVES="$assets/lib/directives.mjs" node --input-type=module - "$legacy" <<'NODE'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
const { epochErrors, nextEpoch } = await import(process.env.DIRECTIVES)
const record = JSON.parse(readFileSync(process.argv[2], 'utf8'))
const stamped = record.stage_transitions.at(-1)
const before = { ...record, stage_transitions: record.stage_transitions.slice(0, -1) }
// What the writer stamps after a record written before #1008 ...
assert.deepEqual(nextEpoch(before, 'challenge', 1), stamped.epoch)
// ... is exactly what the validator accepts, and an off-by-one is not.
assert.deepEqual(epochErrors(record), [])
const skewed = structuredClone(record)
skewed.stage_transitions.at(-1).epoch.round = 1
assert.match(epochErrors(skewed)[0], /epoch 1 starts at invocation 0/)
NODE
node "$validator" run "$legacy" >/dev/null || fail "a legacy record's first stamped epoch is rejected"
pass "after a legacy (epochless) fix round the writer stamps epoch 1 round 2 and the validator accepts exactly that"

# -- a reopened epoch after finder exhaustion: one current-epoch view ---------
# Review epoch 1 ended on an exhausted slot (round 2). A directive redirected
# the run back into review, opening epoch 2 with no fresh round. Every decision
# path — the normal verdict and --verification-only alike — must judge the
# current epoch, never the earlier epoch's stale incomplete round, while the
# cap, rounds_counted and next_round stay cumulative.
exhausted="$source_root/ai/schemas/fixtures/exit/capped-breadth-exhausted"
reopened="$tmp/reopened-exhausted"
mkdir -p "$reopened"
cp -R "$exhausted/run" "$reopened/run"
WRITER="$writer" node --input-type=module - "$reopened/run/run.json" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const { chainDigest } = await import(process.env.WRITER)
const { DIRECTIVE_CONTENT_FIELDS } = await import(new URL('lib/directives.mjs', `file://${process.env.WRITER}`).href)
const file = process.argv[2]
const run = JSON.parse(readFileSync(file, 'utf8'))
const at = (m) => `2026-09-19T12:${String(m).padStart(2, '0')}:00Z`
run.stage_transitions = [
  { stage: 'kickoff', entered_at: at(0), exit: 'claimed' },
  { stage: 'claim', entered_at: at(1), exit: 'implementing' },
  { stage: 'implement', entered_at: at(2), exit: 'verified' },
  { stage: 'verify', entered_at: at(3), exit: 'green' },
  { stage: 'challenge', entered_at: at(4), epoch: { number: 1, round: 1, invocations: 0 }, exit: 'converged' },
  { stage: 'review', entered_at: at(5), epoch: { number: 1, round: 1, invocations: 0 }, exit: 'capped: breadth_exhausted' },
  { stage: 'security', entered_at: at(20), exit: 'redirected to review by directive #0' },
  { stage: 'implement', entered_at: at(22), exit: 'fixed' },
  { stage: 'verify', entered_at: at(23), exit: 'green' },
  { stage: 'review', entered_at: at(24), epoch: { number: 2, round: 1, invocations: 2 } },
]
const content = {
  kind: 'move-to-stage', actor: 'maintainer', instruction: 'Retry review now that the finder is back.', source: 'operator session',
  at: at(21), head: '02'.repeat(20), transition_index: 6, from_stage: 'security', to_stage: 'review',
  ended_stages: [], cap: null, carried_findings: [],
}
run.directives = [{ seq: 0, ...content, prev_digest: 'genesis',
  digest: chainDigest(Object.fromEntries(DIRECTIVE_CONTENT_FIELDS.map((field) => [field, content[field]])), 'genesis') }]
run.receipts = [{ kind: 'transition', stage: 'challenge' }, { kind: 'transition', stage: 'review' }, { kind: 'pass', file: 'review-r1-codex-cli' },
  ...['security', 'implement', 'verify', 'review'].map((stage) => ({ kind: 'transition', stage }))]
writeFileSync(file, JSON.stringify(run, null, 2))
NODE
reopened_verdict() {
    rc=0
    out="$(node "$engine" --run "$reopened/run" --stage review --policy "$exhausted/policy.toml" --heads "$exhausted/heads.json" \
        --current-head "$(printf '02%.0s' {1..20})" --json "$@" 2>/dev/null)" || rc=$?
}
for mode in normal verification-only; do
    flag=()
    [ "$mode" = normal ] || flag=(--verification-only)
    reopened_verdict "${flag[@]}"
    [ "$(jq -c '[.outcome, .reason, .action, .rounds_counted]' <<<"$out")" = '["capped","epoch_unreviewed","escalate",1]' ] ||
        fail "$mode: a reopened epoch at the cap judged the earlier epoch's evidence (exit $rc): $out"
done
jq '.cap_authorizations = [{stage: "review", round: 3, actor: "maintainer", instruction: "authorize review round 3", at: "2026-09-19T12:21:00Z"}]' \
    "$reopened/run/run.json" >"$tmp/reopened.json" && mv "$tmp/reopened.json" "$reopened/run/run.json"
for mode in normal verification-only; do
    flag=()
    [ "$mode" = normal ] || flag=(--verification-only)
    reopened_verdict "${flag[@]}"
    [ "$rc" = 0 ] && [ "$(jq -c '[.outcome, .reason, .action, .next_round, .rounds_counted]' <<<"$out")" = '["continue","no_rounds_in_epoch","dispatch",3,1]' ] ||
        fail "$mode: an authorized reopened epoch did not dispatch its fresh round 3 (exit $rc): $out"
done
pass "after finder exhaustion a reopened epoch is judged on its own evidence in both the normal and the verification-only verdict"

# -- a stop over a round one finder could not complete ------------------------
# The finder-unavailable-one-of-two-slots fixture: review round 1 has codex-cli's
# receipted pass (a P1) and a recorded finder_unavailable failure for
# gemini-cli. The round can never be adjudicated (adjudicate refuses an
# incomplete round), so an explicit stop carries every received finding with
# its reported priority — no adjudication fabricated, no evidence hidden.
partial="$source_root/ai/schemas/fixtures/exit/finder-unavailable-one-of-two-slots"
partial_run() {
    local run_id="$1" findings="$2" dir="$state/runs/$1" step stage exit mm ss
    for step in "claim:kicked:00:01" "implement:claimed:00:02" "verify:implemented:00:03" "challenge:verified:00:04"; do
        IFS=: read -r stage exit mm ss <<<"$step"
        rr transition --run-id "$run_id" --stage "$stage" --exit "$exit" --at "2026-01-01T00:${mm}:${ss}Z" >/dev/null
    done
    advance "$run_id" challenge --stage review --exit converged --at 2026-01-01T00:00:05Z >/dev/null
    printf '%s\n' '{"stages":{"review":{"finders":["codex-cli","gemini-cli"]}}}' >"$dir/policy.json"
    mkdir -p "$dir/passes"
    jq --arg id "$run_id" --argjson keep "$findings" '.run.run_id = $id | if $keep then . else .payload.findings = [] end' \
        "$partial/run/passes/review-r1-codex-cli.json" >"$dir/passes/review-r1-codex-cli.json"
    jq '.receipts += [{kind: "pass", file: "review-r1-codex-cli"}]' "$dir/run.json" >"$tmp/p.json" && mv "$tmp/p.json" "$dir/run.json"
}
g_run="$state/runs/run-g/run.json"
partial_run run-g true
stop_g=(directive --run-id run-g --kind stop-stage --to-stage security --actor maintainer --source 'operator session dec21'
    --instruction 'gemini is down; stop review here and go to security.' --head "$(head_of run-g)" --at 2026-01-01T00:00:06Z)
# Without the recorded slot failure the round is merely in progress: refused.
expect_refused "unexhausted partial round" "review round 1 is receipted but not adjudicated" rr "${stop_g[@]}"
# A complete but unadjudicated round (only codex-cli configured) is still refused.
cp "$state/runs/run-g/policy.json" "$tmp/g-policy.json"
printf '%s\n' '{"stages":{"review":{"finders":["codex-cli"]}}}' >"$state/runs/run-g/policy.json"
expect_refused "complete unadjudicated round" "review round 1 is receipted but not adjudicated" rr "${stop_g[@]}"
mv "$tmp/g-policy.json" "$state/runs/run-g/policy.json"
jq --slurpfile fixture "$partial/run/run.json" '.slot_failures = $fixture[0].slot_failures' "$g_run" >"$tmp/g.json" && mv "$tmp/g.json" "$g_run"
cp "$g_run" "$tmp/g-before.json"
rr "${stop_g[@]}" >/dev/null || fail "the stop over an exhausted partial round was refused"
jq -e '.directives[0].carried_findings == [{finding_id: "review-r1-codex-cli-1", reported_priority: "P1"}]' "$g_run" >/dev/null ||
    fail "the received P1 was not carried with its reported priority: $(jq -c '.directives[0].carried_findings' "$g_run")"
[ ! -e "$state/runs/run-g/adjudications/review-r1.json" ] || fail "an adjudication was fabricated for the incomplete round"
[ "$(dstate run-g | jq -c '.carried_findings')" = '[{"finding_id":"review-r1-codex-cli-1","reported_priority":"P1","directive":0}]' ] ||
    fail "a fresh reader did not reconstruct the partial carry"
node "$validator" run "$g_run" --receipts "$g_run" --no-adjudications >/dev/null || fail "the partial carry does not validate"
# The same round with no findings from its received pass: the stop persists, carrying nothing.
partial_run run-h false
jq --slurpfile fixture "$partial/run/run.json" '.slot_failures = $fixture[0].slot_failures' "$state/runs/run-h/run.json" >"$tmp/h.json" &&
    mv "$tmp/h.json" "$state/runs/run-h/run.json"
rr directive --run-id run-h --kind stop-stage --to-stage security --actor maintainer --source 'operator session dec21' \
    --instruction 'gemini is down; stop review here.' --head "$(head_of run-h)" --at 2026-01-01T00:00:06Z >/dev/null ||
    fail "the stop over an exhausted partial round with no findings was refused"
[ "$(jq -c '.directives[0].carried_findings' "$state/runs/run-h/run.json")" = '[]' ] || fail "a finding was invented for an empty pass"
# The exit engine reports the ended stage's incomplete round, never a dispatch;
# the stop is the authority for leaving, and the record validates throughout.
rc=0
out="$(node "$engine" --run "$state/runs/run-g" --stage review --policy "$partial/policy.toml" --current-head "$(printf '01%.0s' {1..20})" --json 2>/dev/null)" || rc=$?
[ "$(jq -c '[.outcome, .reason, .action]' <<<"$out")" = '["capped","finder_unavailable","escalate"]' ] ||
    fail "the ended partial stage was not reported as its exhausted round (exit $rc): $out"
advance run-g review --stage security --exit "ended by directive #0" --at 2026-01-01T00:00:07Z >/dev/null
# Settling the carry is allowed, though nothing ever adjudicated it.
jq '.settlements = [{finding_id: "review-r1-codex-cli-1", disposition: "file", settled_at: "2026-01-01T00:00:08Z", reference: {type: "issue_number", value: "901"}}]' \
    "$g_run" >"$tmp/g-settled.json"
node "$validator" run "$tmp/g-settled.json" --receipts "$tmp/g-settled.json" --no-adjudications >/dev/null ||
    fail "a settlement of a partial carry was rejected"
# Fabricating its adjudication afterwards is rejected: the carry says it was never adjudicated.
jq -n '{schema: 2, run_id: "run-g", stage: "review", round: 1, reviewed_head: "0101010101010101010101010101010101010101",
  adjudications: [{finding_id: "review-r1-codex-cli-1", reviewer_priority: "P1", adjudicated_priority: "P1", disposition: "fix", reason: "r", evidence: "e", override: null}]}' \
    >"$tmp/g-forged-adjudication.json"
forged="$(node "$validator" run "$g_run" --receipts "$g_run" --adjudication "$tmp/g-forged-adjudication.json" 2>&1)" &&
    fail "the validator accepted an adjudication of a finding carried as unadjudicated"
grep -qF "carried as an unadjudicated partial-round finding" <<<"$forged" || fail "wrong rejection for the forged adjudication: $forged"
# The handoff renders it unchecked, as unadjudicated partial-round evidence.
grecord="$tmp/g-record"
mkdir -p "$grecord"
cp "$g_run" "$grecord/run.json"
cp -R "$state/runs/run-g/passes" "$grecord/passes"
deferred="$(node "$renderer" deferred-findings --record "$grecord" 2>&1)" || fail "deferred-findings failed on a partial carry: $deferred"
grep -qF -- '- [ ] `review-r1-codex-cli-1`' <<<"$deferred" || fail "the partial carry is not an unchecked deferred finding: $deferred"
grep -qF -- '(P1, unadjudicated partial round) — carried: directive #0 (stop-stage by maintainer)' <<<"$deferred" ||
    fail "the partial carry does not say it is unadjudicated: $deferred"
readiness="$(node "$renderer" readiness-input --record "$grecord" --head "$(head_of run-g)" 2>&1)" || fail "readiness-input failed: $readiness"
jq -e '.deferred_findings.unsettled == [{finding_id: "review-r1-codex-cli-1", reported_priority: "P1", stage: "review", round: 1, carried_by: 0}]' <<<"$readiness" >/dev/null ||
    fail "readiness-input does not hold the partial carry open: $readiness"
jq '.directives[0].carried_findings[0].reported_priority = "P2"' "$g_run" >"$grecord/run.json"
out="$(node "$renderer" deferred-findings --record "$grecord" 2>&1)" && fail "the renderer accepted a rescaled partial carry: $out"
grep -qF "never rescales" <<<"$out" || fail "wrong rejection for a rescaled partial carry: $out"
pass "a stop over a finder-exhausted round carries its received findings unadjudicated (with or without findings), refuses ordinary unadjudicated rounds, and replays, validates, renders and advances"

# -- a redirect never strands a round still being collected ------------------
# challenge r1 is receipted but neither adjudicated nor exhausted. Moving away
# from challenge, or reopening it, would open a new epoch above that round:
# the engine would exclude it while the writer still admitted it. Both are
# refused before anything is persisted; the default progress path stays open
# so the round can still be resolved.
i_run="$state/runs/run-i/run.json"
for step in "claim:kicked:00:01" "implement:claimed:00:02" "verify:implemented:00:03" "challenge:verified:00:04"; do
    IFS=: read -r stage exit mm ss <<<"$step"
    rr transition --run-id run-i --stage "$stage" --exit "$exit" --at "2026-01-01T00:${mm}:${ss}Z" >/dev/null
done
jq '.receipts += [{kind: "pass", file: "challenge-r1-codex-adversarial"}]' "$i_run" >"$tmp/i.json" && mv "$tmp/i.json" "$i_run"
stranding="challenge round 1 is receipted but neither adjudicated nor exhausted"
for finders in '["codex-adversarial"]' '["codex-adversarial","copilot-adversarial"]'; do
    printf '{"stages":{"challenge":{"finders":%s}}}\n' "$finders" >"$state/runs/run-i/policy.json"
    cp "$i_run" "$tmp/i-before.json"
    expect_refused "redirect away from a pending round ($finders)" "$stranding" \
        rr directive --run-id run-i --kind move-to-stage --to-stage implement --actor maintainer --source s \
        --instruction 'Go fix first.' --head "$(head_of run-i)" --at 2026-01-01T00:00:05Z
    cmp -s "$i_run" "$tmp/i-before.json" || fail "a refused redirect changed run.json"
done
# Leaving by the default flow is still open; reopening the pending stage by directive is not.
rr transition --run-id run-i --stage implement --exit "fixing" --at 2026-01-01T00:00:06Z >/dev/null
cp "$i_run" "$tmp/i-before.json"
expect_refused "reopen above a pending round" "$stranding" \
    rr directive --run-id run-i --kind move-to-stage --to-stage challenge --actor maintainer --source s \
    --instruction 'Back to challenge.' --head "$(head_of run-i)" --at 2026-01-01T00:00:07Z
cmp -s "$i_run" "$tmp/i-before.json" || fail "a refused reopen changed run.json"
# The progress path resolves the round; afterwards the same redirect is recorded.
rr transition --run-id run-i --stage verify --exit green --at 2026-01-01T00:00:08Z >/dev/null
rr transition --run-id run-i --stage challenge --exit green --at 2026-01-01T00:00:09Z >/dev/null
[ "$(jq -c '.stage_transitions[-1].epoch.number' "$i_run")" = 1 ] || fail "the default re-entry did not continue epoch 1"
mkdir -p "$state/runs/run-i/adjudications"
jq -n '{schema: 2, run_id: "run-i", stage: "challenge", round: 1, reviewed_head: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", adjudications: []}' \
    >"$state/runs/run-i/adjudications/challenge-r1.json"
rr directive --run-id run-i --kind move-to-stage --to-stage implement --actor maintainer --source s \
    --instruction 'Go fix first.' --head "$(head_of run-i)" --at 2026-01-01T00:00:10Z >/dev/null ||
    fail "the redirect was refused after its round was adjudicated"
pass "a redirect away from, or a reopen of, a stage with a round still being collected is refused before persistence; the progress path stays open and resolves it"

# -- a retry is recognized against the record it was written to -------------
# run-k: a two-slot review round whose received pass found nothing, the other
# slot exhausted. Leaving without --end orphans nothing, so it is recorded;
# then the run moves on, and the identical command (with or without its --at)
# is still recognized as already recorded — never re-derived from the new stage.
partial_run run-k false
k_run="$state/runs/run-k/run.json"
jq --slurpfile fixture "$partial/run/run.json" '.slot_failures = $fixture[0].slot_failures' "$k_run" >"$tmp/k.json" && mv "$tmp/k.json" "$k_run"
leave_k=(directive --run-id run-k --kind move-to-stage --to-stage implement --actor maintainer --source 'operator session dec21'
    --instruction 'The finder is down and nothing was found; go fix the flaky test.' --head "$(head_of run-k)" --at 2026-01-01T00:00:06Z)
rr "${leave_k[@]}" >/dev/null || fail "leaving an exhausted round with no findings was refused"
rr transition --run-id run-k --stage implement --exit "directive #0 destination" --at 2026-01-01T00:00:07Z >/dev/null
rr transition --run-id run-k --stage verify --exit green --at 2026-01-01T00:00:08Z >/dev/null
cp "$k_run" "$tmp/k-moved.json"
[ "$(rr "${leave_k[@]}")" = "no change (already recorded)" ] || fail "the exact replay after the run moved on was not recognized"
[ "$(rr "${leave_k[@]:0:${#leave_k[@]}-2}")" = "no change (already recorded)" ] || fail "the retry without --at after the run moved on was not recognized"
changed="$(rr "${leave_k[@]:0:${#leave_k[@]}-2}" --carry review-r1-codex-cli-1 2>&1)" && fail "a retry with a changed carry was accepted: $changed"
changed="$(rr directive --run-id run-k --kind move-to-stage --to-stage implement --actor maintainer --source 'operator session dec21' \
    --instruction 'A different instruction.' --head "$(head_of run-k)" 2>&1)" && fail "a changed instruction was accepted as a retry: $changed"
cmp -s "$k_run" "$tmp/k-moved.json" || fail "a retry or a changed payload changed run.json"
pass "an identical directive, with or without its --at, is recognized after the run moved on; a changed instruction or carry is not"

# -- a redirect never orphans received findings -------------------------------
# run-j: the same two-slot round, but the received pass holds a P1. Leaving
# without --end would orphan it (never adjudicatable, never carried): refused
# before persistence. Ending review explicitly carries it; a later reopen is
# then legitimate, and the handoff still renders it.
partial_run run-j true
j_run="$state/runs/run-j/run.json"
jq --slurpfile fixture "$partial/run/run.json" '.slot_failures = $fixture[0].slot_failures' "$j_run" >"$tmp/j.json" && mv "$tmp/j.json" "$j_run"
cp "$j_run" "$tmp/j-before.json"
expect_refused "redirect orphaning findings" "would orphan it — end review explicitly (--end review) to carry its findings" \
    rr directive --run-id run-j --kind move-to-stage --to-stage implement --actor maintainer --source s \
    --instruction 'Go fix first.' --head "$(head_of run-j)" --at 2026-01-01T00:00:06Z
cmp -s "$j_run" "$tmp/j-before.json" || fail "a refused redirect changed run.json"
rr directive --run-id run-j --kind move-to-stage --to-stage implement --end review --actor maintainer --source 'operator session dec21' \
    --instruction 'End review, carry its finding, go fix first.' --head "$(head_of run-j)" --at 2026-01-01T00:00:06Z >/dev/null ||
    fail "ending review explicitly to carry the finding was refused"
jq -e '.directives[0].carried_findings == [{finding_id: "review-r1-codex-cli-1", reported_priority: "P1"}]' "$j_run" >/dev/null ||
    fail "the explicit end did not carry the received finding"
rr transition --run-id run-j --stage implement --exit "directive #0 destination" --at 2026-01-01T00:00:07Z >/dev/null
rr directive --run-id run-j --kind move-to-stage --to-stage review --actor maintainer --source 'operator session dec21' \
    --instruction 'The finder is back; review again.' --head "$(head_of run-j)" --at 2026-01-01T00:00:08Z >/dev/null ||
    fail "reopening review after its finding was carried was refused"
rr transition --run-id run-j --stage verify --exit green --at 2026-01-01T00:00:09Z >/dev/null
rr transition --run-id run-j --stage review --exit green --at 2026-01-01T00:00:10Z >/dev/null
[ "$(jq -c '.stage_transitions[-1].epoch' "$j_run")" = '{"number":2,"round":1,"invocations":1}' ] || fail "the reopen did not open review epoch 2"
[ "$(dstate run-j | jq -c '[.carried_findings[0].finding_id, .pending_destination]')" = '["review-r1-codex-cli-1",null]' ] ||
    fail "a fresh reader lost the carry after the reopen"
jrecord="$tmp/j-record"
mkdir -p "$jrecord"
cp "$j_run" "$jrecord/run.json"
cp -R "$state/runs/run-j/passes" "$jrecord/passes"
deferred="$(node "$renderer" deferred-findings --record "$jrecord" 2>&1)" || fail "the handoff refused the carried finding after the reopen: $deferred"
grep -qF -- '- [ ] `review-r1-codex-cli-1`' <<<"$deferred" || fail "the carried finding is not open in the handoff: $deferred"
pass "a redirect that would orphan received findings is refused before persistence; an explicit end carries them, and a later reopen and the handoff keep them"

# The reopened review now receives new, unadjudicated evidence. The exact
# replay of the original end-and-carry command is recognized from what was
# recorded, never recomputed from this later state; without its --at it is a
# renewal judged against today's record, which would strand round 2.
jq --arg id run-j '.run.run_id = $id | .payload.round = 2 | .payload.findings[0].id = "review-r2-codex-cli-1"' \
    "$partial/run/passes/review-r1-codex-cli.json" >"$state/runs/run-j/passes/review-r2-codex-cli.json"
jq '.receipts += [{kind: "pass", file: "review-r2-codex-cli"}]' "$j_run" >"$tmp/j.json" && mv "$tmp/j.json" "$j_run"
cp "$j_run" "$tmp/j-reopened.json"
end_j=(directive --run-id run-j --kind move-to-stage --to-stage implement --end review --actor maintainer --source 'operator session dec21'
    --instruction 'End review, carry its finding, go fix first.' --head "$(head_of run-j)")
[ "$(rr "${end_j[@]}" --at 2026-01-01T00:00:06Z)" = "no change (already recorded)" ] ||
    fail "the exact replay of the original stop was not recognized after a reopen with new evidence"
expect_refused "renewal over new pending evidence" "review round 2 is receipted but not adjudicated" rr "${end_j[@]}"
cmp -s "$j_run" "$tmp/j-reopened.json" || fail "a replay or a refused renewal changed run.json"
pass "an exact replay is recognized from the recorded instruction after a reopen with new evidence; a renewal is judged against the current record"

# -- an exhausted round counts toward authorized over-cap continuity ---------
# Review cap 1: round 1 exhausted (codex-cli's pass, gemini-cli's recorded
# failure, never adjudicatable, its P1 carried by directive #0); the reopened
# review's round 2 is authorized above the cap and adjudicated clean. The
# handoff must see rounds 1-2 as contiguous — round 1 on the record's proof of
# exhaustion — and must not when that proof is missing or a cap authorization
# is all there is.
jcap="$tmp/j-cap-record"
mkdir -p "$jcap/passes" "$jcap/adjudications"
jq '.cap_authorizations = [{stage: "review", round: 2, actor: "maintainer", instruction: "Authorize review round 2 above the cap.", at: "2026-01-01T00:00:08Z"}]' \
    "$tmp/j-reopened.json" >"$jcap/run.json"
jq '.receipts += [{kind: "pass", file: "review-r2-gemini-cli"}]' "$jcap/run.json" >"$tmp/jcap.json" && mv "$tmp/jcap.json" "$jcap/run.json"
cp "$state/runs/run-j/passes/review-r1-codex-cli.json" "$jcap/passes/"
# The clean round 2 has a pass from each configured slot.
jq '.payload.findings = [] | .payload.counts = {P0: 0, P1: 0, P2: 0, P3: 0}' "$state/runs/run-j/passes/review-r2-codex-cli.json" >"$jcap/passes/review-r2-codex-cli.json"
jq '.payload.finder = "gemini-cli" | .payload.slot = "gemini-cli"' "$jcap/passes/review-r2-codex-cli.json" >"$jcap/passes/review-r2-gemini-cli.json"
jq -n --arg head "$(jq -r .payload.reviewed_head "$jcap/passes/review-r2-codex-cli.json")" \
    '{schema: 2, run_id: "run-j", stage: "review", round: 2, reviewed_head: $head, adjudications: []}' >"$jcap/adjudications/review-r2.json"
cap_policy='{"rigor":{"level":"standard","source":"default_rigor"},"rounds":{"challenge":3,"review":1,"integration":1,"remediation":1,"min_rounds":1},"stages":{"review":{"finders":["codex-cli","gemini-cli"]}}}'
printf '%s\n' "$cap_policy" >"$jcap/policy.json"
cap_readiness() { node "$renderer" readiness-input --record "$jcap" --head "$(head_of run-j)" 2>&1; }
out="$(cap_readiness)" || fail "an authorized round after an exhausted round broke continuity: $out"
jq -e '.deferred_findings.unsettled == [{finding_id: "review-r1-codex-cli-1", reported_priority: "P1", stage: "review", round: 1, carried_by: 0}]' <<<"$out" >/dev/null ||
    fail "the readiness input lost the exhausted round's carried P1: $out"
cp "$jcap/run.json" "$tmp/j-cap-run.json"
expect_gap() {
    local label="$1" pattern="$2" output
    output="$(cap_readiness)" && fail "$label: the handoff accepted it: $output"
    grep -qF -- "$pattern" <<<"$output" || fail "$label: wrong rejection: $output"
    cp "$tmp/j-cap-run.json" "$jcap/run.json"
    printf '%s\n' "$cap_policy" >"$jcap/policy.json"
}
jq 'del(.slot_failures)' "$tmp/j-cap-run.json" >"$jcap/run.json"
expect_gap "no exhaustion evidence" "review rounds are not contiguous from 1 (present: 2)"
jq '.slot_failures = [{stage: "review", round: 3, slot: "gemini-cli", reason: "finder_unavailable", head: .slot_failures[0].head}]' "$tmp/j-cap-run.json" >"$jcap/run.json"
expect_gap "a stray failure for another round" "review rounds are not contiguous from 1 (present: 2)"
# codex-cli both passed and failed in round 1: a contradiction, not an exhaustion.
jq '.slot_failures += [{stage: "review", round: 1, slot: "codex-cli", reason: "finder_unavailable", head: .slot_failures[0].head}]' "$tmp/j-cap-run.json" >"$jcap/run.json"
expect_gap "a configured slot that both passed and failed" "review rounds are not contiguous from 1 (present: 2)"
# Every configured slot passed round 1; only an unconfigured slot failed.
jq '.receipts += [{kind: "pass", file: "review-r1-gemini-cli"}] | .slot_failures = [{stage: "review", round: 1, slot: "copilot-cli", reason: "finder_unavailable", head: .slot_failures[0].head}]' \
    "$tmp/j-cap-run.json" >"$jcap/run.json"
expect_gap "a failure for an unconfigured slot" "review rounds are not contiguous from 1 (present: 2)"
# A fully exhausted round 3 lies beyond the supplied rounds: no credit for round 1's gap.
jq '.slot_failures = [{stage: "review", round: 3, slot: "codex-cli", reason: "finder_unavailable", head: .slot_failures[0].head},
    {stage: "review", round: 3, slot: "gemini-cli", reason: "finder_unavailable", head: .slot_failures[0].head}]' "$tmp/j-cap-run.json" >"$jcap/run.json"
expect_gap "an exhausted future round" "review rounds are not contiguous from 1 (present: 2)"
jq 'del(.stages)' <<<"$cap_policy" >"$jcap/policy.json"
expect_gap "no slot projection (adjudication-only)" "review rounds are not contiguous from 1 (present: 2)"
jq 'del(.cap_authorizations)' "$tmp/j-cap-run.json" >"$jcap/run.json"
expect_gap "no cap authorization" "rounds.review cap is 1, but round 2 was supplied"
pass "an authorized over-cap round after an exhausted round is contiguous on the record's exhaustion proof; a gap, a stray or unconfigured failure, a passed-and-failed slot, a future round, no slot projection or no authorization is not"

# -- promotion never leaves a destination unvisited ---------------------------
# run-l reaches integration; the operator redirects it back to review. Until
# review is reached, promotion — and promote --check, the rehearsal promote.sh
# runs before notifying anyone — is refused; once the run has gone through
# review and back to integration, it promotes normally.
l_run="$state/runs/run-l/run.json"
for step in "claim:kicked:00:01" "implement:claimed:00:02" "verify:implemented:00:03" "challenge:verified:00:04"; do
    IFS=: read -r stage exit mm ss <<<"$step"
    rr transition --run-id run-l --stage "$stage" --exit "$exit" --at "2026-01-01T00:${mm}:${ss}Z" >/dev/null
done
advance run-l challenge --stage review --exit converged --at 2026-01-01T00:00:05Z >/dev/null
advance run-l review --stage security --exit converged --at 2026-01-01T00:00:06Z >/dev/null
rr transition --run-id run-l --stage integration --exit secure --at 2026-01-01T00:00:07Z >/dev/null
rr bind-pr --run-id run-l --number 29 --url https://example.test/org/repo/pull/29 --at 2026-01-01T00:00:07Z >/dev/null
head_l="$(head_of run-l)"
printf '{"status":"pass","condition":"ready","head":"%s","fingerprint":"fp"}\n' "$head_l" >"$tmp/l-gate.json"
promote_l=(promote --run-id run-l --head "$head_l" --fingerprint fp --gate "$tmp/l-gate.json")
rr directive --run-id run-l --kind move-to-stage --to-stage review --actor maintainer --source 'operator session dec21' \
    --instruction 'Review once more before this is handed off.' --head "$head_l" --at 2026-01-01T00:00:08Z >/dev/null
cp "$l_run" "$tmp/l-pending.json"
for mode in --check ''; do
    expect_refused "promotion over a pending destination ${mode:-(write)}" "promotion leaves directive #0 (move-to-stage by maintainer) destination review unvisited" \
        rr "${promote_l[@]}" ${mode:+"$mode"} --at 2026-01-01T00:00:09Z
done
cmp -s "$l_run" "$tmp/l-pending.json" || fail "a refused promotion changed run.json"
[ "$(dstate run-l | jq -r '.pending_destination.stage')" = review ] || fail "a resumed reader does not see the pending destination"
# The terminal shape the writer refused, written by hand, is invalid too.
WRITER="$writer" node --input-type=module - "$tmp/l-pending.json" "$tmp/l-forged.json" "$head_l" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const { chainDigest } = await import(process.env.WRITER)
const [source, target, head] = process.argv.slice(2)
const run = JSON.parse(readFileSync(source, 'utf8'))
run.stage_transitions.at(-1).exit = `ready-for-review: promoted at ${head}`
run.outcome_transitions = [{ seq: 0, outcome: 'ready-for-review', at: '2026-01-01T00:00:09Z', prev_digest: 'genesis',
  digest: chainDigest({ outcome: 'ready-for-review', at: '2026-01-01T00:00:09Z' }, 'genesis') }]
run.outcome = 'ready-for-review'
run.promotion = { head, promoted_at: '2026-01-01T00:00:09Z', gate_fingerprint: 'fp' }
writeFileSync(target, JSON.stringify(run))
NODE
forged="$(node "$validator" run "$tmp/l-forged.json" 2>&1)" && fail "the validator accepted a promotion over a pending destination"
grep -qF "promotion leaves directive #0 (move-to-stage by maintainer) destination review unvisited" <<<"$forged" ||
    fail "wrong rejection for a promoted record with a pending destination: $forged"
# Leaving integration is a remediation return, which reads the live branch;
# make the fixture branch current in this test's own temporary repository.
git -C "$repo" checkout -q fixture-run-l
rr transition --run-id run-l --stage implement --exit "redirected by directive #0" --at 2026-01-01T00:00:10Z >/dev/null
rr transition --run-id run-l --stage verify --exit green --at 2026-01-01T00:00:11Z >/dev/null
rr transition --run-id run-l --stage review --exit green --at 2026-01-01T00:00:12Z >/dev/null
advance run-l review --stage security --exit converged --at 2026-01-01T00:00:13Z >/dev/null
rr transition --run-id run-l --stage integration --exit secure --at 2026-01-01T00:00:14Z >/dev/null
rr "${promote_l[@]}" --check --at 2026-01-01T00:00:15Z >/dev/null || fail "the promotion rehearsal was refused after the destination was reached"
rr "${promote_l[@]}" --at 2026-01-01T00:00:15Z >/dev/null || fail "the promotion was refused after the destination was reached"
[ "$(jq -r .outcome "$l_run")" = ready-for-review ] || fail "the run did not promote"
pass "promotion (and its --check rehearsal) is refused while a directive's destination is unvisited, a hand-written one is invalid, and it promotes once the destination is reached"

# -- carried partial findings need settling even with no adjudications ------
# run-g carries an unadjudicated partial-round P1 and has no adjudication at
# all. It enters integration and binds its PR through the writer; promotion
# is then refused until the carry is settled, with --no-adjudications.
rr transition --run-id run-g --stage integration --exit secure --at 2026-01-01T00:00:08Z >/dev/null
rr bind-pr --run-id run-g --number 24 --url https://example.test/org/repo/pull/24 --at 2026-01-01T00:00:08Z >/dev/null
printf '{"status":"pass","condition":"ready","head":"%s","fingerprint":"fp"}\n' "$(head_of run-g)" >"$tmp/g-gate.json"
expect_refused "promotion over an unsettled partial carry" "finding review-r1-codex-cli-1 carried by directives[0] (stop-stage) has no settlement" \
    rr promote --check --run-id run-g --head "$(head_of run-g)" --fingerprint fp --gate "$tmp/g-gate.json" --at 2026-01-01T00:00:09Z
# The same promoted shape, settled, validates cleanly; unsettled, it does not.
WRITER="$writer" node --input-type=module - "$g_run" "$tmp/g-promoted.json" "$(head_of run-g)" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const { chainDigest } = await import(process.env.WRITER)
const [source, target, head] = process.argv.slice(2)
const run = JSON.parse(readFileSync(source, 'utf8'))
const at = '2026-01-01T00:00:10Z'
run.stage_transitions.at(-1).exit = `ready-for-review: promoted at ${head}`
run.outcome_transitions = [{ seq: 0, outcome: 'ready-for-review', at, prev_digest: 'genesis', digest: chainDigest({ outcome: 'ready-for-review', at }, 'genesis') }]
run.outcome = 'ready-for-review'
run.promotion = { head, promoted_at: at, gate_fingerprint: 'fp' }
writeFileSync(target, JSON.stringify(run))
NODE
unsettled="$(node "$validator" run "$tmp/g-promoted.json" --receipts "$tmp/g-promoted.json" --no-adjudications 2>&1)" &&
    fail "a promoted record with an unsettled carry was accepted"
grep -qF "finding review-r1-codex-cli-1 carried by directives[0] (stop-stage) has no settlement" <<<"$unsettled" ||
    fail "the unsettled partial carry was not reported with --no-adjudications: $unsettled"
jq '.settlements = [{finding_id: "review-r1-codex-cli-1", disposition: "file", settled_at: "2026-01-01T00:00:09Z", reference: {type: "issue_number", value: "901"}}]' \
    "$tmp/g-promoted.json" >"$tmp/g-promoted-settled.json"
settled="$(node "$validator" run "$tmp/g-promoted-settled.json" --receipts "$tmp/g-promoted-settled.json" --no-adjudications 2>&1)" ||
    fail "the settled promoted record does not validate: $settled"
pass "with --no-adjudications promotion is refused until every carried partial-round finding is settled, and the settled record validates"

# -- the reported priority is rendered, never "undefined" ---------------------
# A fresh record from run-g (the earlier tamper case left grecord rescaled).
cp "$g_run" "$grecord/run.json"
section="$(node "$renderer" directives --record "$grecord" 2>&1)" || fail "directives failed on a partial carry: $section"
ledger="$(node "$renderer" stage-ledger --record "$grecord" 2>&1)" || fail "stage-ledger failed on a partial carry: $ledger"
! grep -qF "undefined" <<<"$section$ledger" || fail "a carried priority rendered as undefined: $section"
grep -qF -- 'carries `review-r1-codex-cli-1` (P1, unadjudicated partial round)' <<<"$section" ||
    fail "the directive line does not show the reported priority as unadjudicated: $section"
grep -qF -- 'carries `review-r1-codex-cli-1` (P1, unadjudicated partial round)' <<<"$ledger" || fail "the ledger's directive row differs: $ledger"
deferred="$(node "$renderer" deferred-findings --record "$grecord" 2>&1)" || fail "deferred-findings failed: $deferred"
grep -qF -- '(P1, unadjudicated partial round) — carried: directive #0' <<<"$deferred" || fail "the deferred finding's priority text differs: $deferred"
pass "a reported carry renders its priority as unadjudicated in the directive line, the ledger and the deferred findings alike"

# -- a round started only by a slot failure is still being collected ---------
# run-m: review round 1 has gemini-cli's recorded failure and no receipt yet;
# codex-cli is still outstanding. No directive may place an epoch boundary
# above it — not a redirect away, not an explicit end, not a reopen — while
# the round can still be completed; once it is exhausted, redirecting is legal.
m_run="$state/runs/run-m/run.json"
for step in "claim:kicked:00:01" "implement:claimed:00:02" "verify:implemented:00:03" "challenge:verified:00:04"; do
    IFS=: read -r stage exit mm ss <<<"$step"
    rr transition --run-id run-m --stage "$stage" --exit "$exit" --at "2026-01-01T00:${mm}:${ss}Z" >/dev/null
done
advance run-m challenge --stage review --exit converged --at 2026-01-01T00:00:05Z >/dev/null
printf '%s\n' '{"stages":{"review":{"finders":["codex-cli","gemini-cli"]}}}' >"$state/runs/run-m/policy.json"
jq --slurpfile fixture "$partial/run/run.json" '.slot_failures = $fixture[0].slot_failures' "$m_run" >"$tmp/m.json" && mv "$tmp/m.json" "$m_run"
started="review round 1 has a recorded slot failure but other slots are still outstanding, so it is neither adjudicated nor exhausted"
cp "$m_run" "$tmp/m-before.json"
expect_refused "redirect away from a failure-only round" "$started" \
    rr directive --run-id run-m --kind move-to-stage --to-stage implement --actor maintainer --source s \
    --instruction 'Go fix first.' --head "$(head_of run-m)" --at 2026-01-01T00:00:06Z
expect_refused "explicit end over a failure-only round" "$started" \
    rr directive --run-id run-m --kind stop-stage --to-stage security --actor maintainer --source s \
    --instruction 'Stop review.' --head "$(head_of run-m)" --at 2026-01-01T00:00:06Z
cmp -s "$m_run" "$tmp/m-before.json" || fail "a refused directive over a failure-only round changed run.json"
# Leaving by the default flow stays open; reopening by directive does not, after a restart too.
rr transition --run-id run-m --stage implement --exit fixing --at 2026-01-01T00:00:07Z >/dev/null
[ "$(dstate run-m | jq -c '[.open_stage, .pending_destination]')" = '["implement",null]' ] || fail "a fresh reader misread run-m"
expect_refused "reopen above a failure-only round" "$started" \
    rr directive --run-id run-m --kind move-to-stage --to-stage review --actor maintainer --source s \
    --instruction 'Back to review.' --head "$(head_of run-m)" --at 2026-01-01T00:00:08Z
rr transition --run-id run-m --stage verify --exit green --at 2026-01-01T00:00:08Z >/dev/null
rr transition --run-id run-m --stage review --exit green --at 2026-01-01T00:00:09Z >/dev/null
[ "$(jq -c '.stage_transitions[-1].epoch.number' "$m_run")" = 1 ] || fail "the default re-entry left epoch 1"
# The remaining slot exhausts too: the round is closed, nothing was received, and leaving is legal.
jq '.slot_failures += [{stage: "review", round: 1, slot: "codex-cli", reason: "finder_unavailable", head: .slot_failures[0].head}]' \
    "$m_run" >"$tmp/m.json" && mv "$tmp/m.json" "$m_run"
rr directive --run-id run-m --kind move-to-stage --to-stage implement --actor maintainer --source s \
    --instruction 'Both finders are down; go fix first.' --head "$(head_of run-m)" --at 2026-01-01T00:00:10Z >/dev/null ||
    fail "leaving a fully exhausted round with no findings was refused"
pass "a round started only by a slot failure blocks a redirect away, an explicit end and a reopen, before and after a restart, until it is exhausted"

# -- directing past a stage never orphans its open gating findings -----------
# challenge round 1 adjudicated a P1 with a fix still unverified. A directive
# whose destination lies past challenge — from challenge itself, or later from
# implement after a fix detour — would leave that P1 unconfirmed and uncarried:
# refused unless it ends challenge (which carries the P1). The fix path back
# through challenge stays open, and once a re-check is clean, passing is legal.
gating_run() {
    local run_id="$1" dir="$state/runs/$1" step stage exit mm ss
    for step in "claim:kicked:00:01" "implement:claimed:00:02" "verify:implemented:00:03" "challenge:verified:00:04"; do
        IFS=: read -r stage exit mm ss <<<"$step"
        rr transition --run-id "$run_id" --stage "$stage" --exit "$exit" --at "2026-01-01T00:${mm}:${ss}Z" >/dev/null
    done
    mkdir -p "$dir/adjudications"
    jq '.receipts += [{kind: "pass", file: "challenge-r1-codex-adversarial"}]' "$dir/run.json" >"$tmp/gate.json" && mv "$tmp/gate.json" "$dir/run.json"
    jq -n --arg id "$run_id" '{schema: 2, run_id: $id, stage: "challenge", round: 1, reviewed_head: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      adjudications: [{finding_id: "challenge-r1-codex-adversarial-1", reviewer_priority: "P1", adjudicated_priority: "P1", disposition: "fix", reason: "r", evidence: "e", override: null}]}' \
        >"$dir/adjudications/challenge-r1.json"
}
gating_run run-n
n_run="$state/runs/run-n/run.json"
passing="passes challenge with open gating finding(s) challenge-r1-codex-adversarial-1 that no round has re-checked and no directive carries"
cp "$n_run" "$tmp/n-before.json"
expect_refused "direct past challenge from challenge" "$passing" \
    rr directive --run-id run-n --kind move-to-stage --to-stage review --actor maintainer --source s \
    --instruction 'Go to review.' --head "$(head_of run-n)" --at 2026-01-01T00:00:05Z
cmp -s "$n_run" "$tmp/n-before.json" || fail "a refused directive changed run.json"
# The fix detour is legal; directing past challenge from there is not.
rr directive --run-id run-n --kind move-to-stage --to-stage implement --actor maintainer --source 'operator session dec21' \
    --instruction 'Fix the P1.' --head "$(head_of run-n)" --at 2026-01-01T00:00:05Z >/dev/null || fail "the fix detour was refused"
rr transition --run-id run-n --stage implement --exit "directive #0" --at 2026-01-01T00:00:06Z >/dev/null
cp "$n_run" "$tmp/n-before.json"
expect_refused "direct past challenge from implement" "$passing" \
    rr directive --run-id run-n --kind move-to-stage --to-stage review --actor maintainer --source s \
    --instruction 'Skip ahead to review.' --head "$(head_of run-n)" --at 2026-01-01T00:00:07Z
cmp -s "$n_run" "$tmp/n-before.json" || fail "a refused indirect directive changed run.json"
# Ending challenge explicitly carries the P1, and survives a restart.
skip_n=(directive --run-id run-n --kind move-to-stage --to-stage review --end challenge --actor maintainer --source 'operator session dec21'
    --instruction 'End challenge and carry its P1; go to review.' --head "$(head_of run-n)" --at 2026-01-01T00:00:07Z)
rr "${skip_n[@]}" >/dev/null || fail "ending challenge to carry its open P1 was refused"
[ "$(rr "${skip_n[@]}")" = "no change (already recorded)" ] || fail "the end-and-carry replay was not a no-op"
[ "$(dstate run-n | jq -c '[.carried_findings, .ended_stages.challenge.seq, .pending_destination.stage]')" = \
    '[[{"finding_id":"challenge-r1-codex-adversarial-1","adjudicated_priority":"P1","directive":1}],1,"review"]' ] ||
    fail "a fresh reader did not see the carried P1: $(dstate run-n)"
rr transition --run-id run-n --stage verify --exit green --at 2026-01-01T00:00:08Z >/dev/null
rr transition --run-id run-n --stage review --exit green --at 2026-01-01T00:00:09Z >/dev/null
node "$validator" run "$n_run" --receipts "$n_run" --adjudication "$state/runs/run-n/adjudications/challenge-r1.json" >/dev/null ||
    fail "the carried record does not validate"
# run-o: the ordinary fix-and-recheck — after a clean round 2, passing challenge is legal.
gating_run run-o
o_run="$state/runs/run-o/run.json"
rr transition --run-id run-o --stage implement --exit fixing --at 2026-01-01T00:00:05Z >/dev/null
rr transition --run-id run-o --stage verify --exit green --at 2026-01-01T00:00:06Z >/dev/null
rr transition --run-id run-o --stage challenge --exit green --at 2026-01-01T00:00:07Z >/dev/null
jq '.receipts += [{kind: "pass", file: "challenge-r2-codex-adversarial"}]' "$o_run" >"$tmp/o.json" && mv "$tmp/o.json" "$o_run"
jq -n '{schema: 2, run_id: "run-o", stage: "challenge", round: 2, reviewed_head: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", adjudications: []}' \
    >"$state/runs/run-o/adjudications/challenge-r2.json"
rr directive --run-id run-o --kind move-to-stage --to-stage security --actor maintainer --source 'operator session dec21' \
    --instruction 'Re-check is clean; go to security.' --head "$(head_of run-o)" --at 2026-01-01T00:00:08Z >/dev/null ||
    fail "directing past a re-checked clean challenge was refused"
# run-p: --carry without --end is no route — a finding is carried only out of
# a stage the directive ends — so it is refused and nothing is persisted.
gating_run run-p
cp "$state/runs/run-p/run.json" "$tmp/p-before.json"
expect_refused "--carry without --end" "belongs to challenge, which this directive does not end" \
    rr directive --run-id run-p --kind move-to-stage --to-stage review --carry challenge-r1-codex-adversarial-1 --actor maintainer \
    --source 'operator session dec21' --instruction 'Carry the P1 and go to review.' --head "$(head_of run-p)" --at 2026-01-01T00:00:05Z
cmp -s "$state/runs/run-p/run.json" "$tmp/p-before.json" || fail "a refused --carry changed run.json"
# A pending destination that routes the run away from challenge stops new
# challenge work at admission (and an extra pass); one on the way permits it.
o_pass="$tmp/o-r3.json"
printf '%s\n' '{"role":"challenger","payload":{"stage":"challenge","round":3,"finder":"codex-adversarial"}}' >"$o_pass"
on_route="$(rr receipt --run-id run-o --pass "$o_pass" 2>&1)" && fail "a malformed pass was admitted: $on_route"
! grep -qF "directs the run to" <<<"$on_route" || fail "challenge work on the way to security was refused as off-route: $on_route"
rr directive --run-id run-o --kind move-to-stage --to-stage implement --actor maintainer --source 'operator session dec21' \
    --instruction 'Go fix the docs first.' --head "$(head_of run-o)" --at 2026-01-01T00:00:09Z >/dev/null || fail "the move to implement was refused"
expect_refused "admission off the route" "directive #1 (move-to-stage by maintainer) directs the run to implement; no further challenge work is dispatched on the way there" \
    rr receipt --run-id run-o --pass "$o_pass"
expect_refused "upward override off the route" "no further challenge work is dispatched on the way there; an upward override needs a newer directive that routes the run back" \
    rr upward-override --run-id run-o --stage challenge --round 3 --actor maintainer --instruction 'one more' \
    --policy "$tool_root/.devflow.toml" --merge-base-policy-absent
pass "directing past a stage with open gating findings is refused (directly, after a fix detour, and with --carry alone) unless it ends the stage to carry them; fix-and-recheck, replay and restart keep working"

# -- a pending destination away from the open stage dispatches no new work ---
# The reopened-epoch fixture (review open, round 2 a fresh clean round below
# the threshold) gets one more directive. Routed to implement, review is off
# the route: neither verdict nor the stage-outcome mapper dispatches round 3.
# Routed to security, review is on the way and round 3 is dispatched as before.
offroute_fixture="$source_root/ai/schemas/fixtures/exit/reopened-epoch-old-clean-round-cannot-confirm"
offroute() {
    local to="$1" dir="$tmp/offroute-$1"
    rm -rf "$dir"
    cp -R "$offroute_fixture/run" "$dir"
    WRITER="$writer" node --input-type=module - "$dir/run.json" "$to" <<'NODE'
import { readFileSync, writeFileSync } from 'node:fs'
const { chainDigest } = await import(process.env.WRITER)
const { DIRECTIVE_CONTENT_FIELDS } = await import(new URL('lib/directives.mjs', `file://${process.env.WRITER}`).href)
const [file, to] = process.argv.slice(2)
const run = JSON.parse(readFileSync(file, 'utf8'))
const prev = run.directives.at(-1).digest
const content = { kind: 'move-to-stage', actor: 'evanharmon1', instruction: `Go to ${to}.`, source: 'operator session',
  at: '2026-09-19T12:30:00Z', head: '02'.repeat(20), transition_index: run.stage_transitions.length - 1,
  from_stage: 'review', to_stage: to, ended_stages: [], cap: null, carried_findings: [] }
run.directives.push({ seq: run.directives.length, ...content, prev_digest: prev,
  digest: chainDigest(Object.fromEntries(DIRECTIVE_CONTENT_FIELDS.map((field) => [field, content[field]])), prev) })
writeFileSync(file, JSON.stringify(run, null, 2))
NODE
    echo "$dir"
}
offroute_verdict() {
    rc=0
    out="$(node "$engine" --run "$1" --stage review --policy "$offroute_fixture/policy.toml" --heads "$offroute_fixture/heads.json" \
        --current-head "$(printf '02%.0s' {1..20})" --json "${@:2}" 2>/dev/null)" || rc=$?
}
away="$(offroute implement)"
for mode in normal verification-only; do
    flag=()
    [ "$mode" = normal ] || flag=(--verification-only)
    offroute_verdict "$away" "${flag[@]}"
    [ "$rc" = 2 ] && [ "$(jq -r .code <<<"$out")" = stage-off-route ] ||
        fail "$mode: review work was dispatched while a directive routes the run to implement (exit $rc): $out"
done
onway="$(offroute security)"
for mode in normal verification-only; do
    flag=()
    [ "$mode" = normal ] || flag=(--verification-only)
    offroute_verdict "$onway" "${flag[@]}"
    [ "$rc" = 0 ] && [ "$(jq -c '[.outcome, .action, .next_round]' <<<"$out")" = '["continue","dispatch",3]' ] ||
        fail "$mode: review on the way to security was not dispatched (exit $rc): $out"
done
STAGE_OUTCOME="$assets/lib/stage-outcome.mjs" node --input-type=module - "$away/run.json" "$onway/run.json" <<'NODE'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
const { mapStageExit } = await import(process.env.STAGE_OUTCOME)
const [away, onway] = process.argv.slice(2).map((file) => JSON.parse(readFileSync(file, 'utf8')))
const context = (record) => ({ run: { run_id: record.run_id, generation: 1 }, head: '02'.repeat(20), record, nextStage: 'review' })
const blocked = mapStageExit('push-fix-round.sh', 0, context(away))
assert.equal(blocked.outcome, 'terminal-blocker')
assert.match(blocked.next_action.reason, /directs the run to implement; no further review work is dispatched/)
const allowed = mapStageExit('push-fix-round.sh', 0, context(onway))
assert.equal(allowed.outcome, 'progress')
assert.equal(allowed.next_action.stage, 'review')
NODE
pass "a pending destination away from the open stage stops new work in it (both verdicts, the stage-outcome mapper, admission, an extra pass); one on the way does not"

echo "test-directives: all checks passed"
