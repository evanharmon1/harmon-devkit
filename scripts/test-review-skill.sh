#!/usr/bin/env bash
# Regression coverage for the /review stage's durable-record hand-off.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

repo="$(git rev-parse --show-toplevel)"
cd "$repo"

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "FAIL: $*" >&2
    exit 1
}
sha256_stream() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    else
        shasum -a 256 | awk '{print $1}'
    fi
}
skill="ai/skills/universal/review/SKILL.md"
fixture="ai/schemas/fixtures/exit/single-round-clean-converge"
render_record="ai/schemas/fixtures/render/record"
monitor="ai/skills/universal/orchestrate/assets/dev-flow-monitor.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

source_root="$repo"
# Execute tools from a current, isolated Git root, independent of the outer branch.
tool_root="${tmp}/tool-root"
mkdir -p "$tool_root"
cp -R "$source_root/ai" "$tool_root/ai"
cp "$source_root/.devflow.toml" "$source_root/agent-registry.json" "$source_root/.gitleaks.toml" "$tool_root/"
git init -q -b main "$tool_root"
git -C "$tool_root" add ai .devflow.toml agent-registry.json .gitleaks.toml
git -C "$tool_root" -c user.name=test -c user.email=test@example.test commit -qm 'controlled executing tools'
git -C "$tool_root" update-ref refs/remotes/origin/main HEAD
git -C "$tool_root" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
# Policy cross-validation still sees the repository's real task definitions.
cp "$source_root/Taskfile.yml" "$tool_root/"
cp -R "$source_root/taskfiles" "$tool_root/taskfiles"
git -C "$tool_root" add Taskfile.yml taskfiles
git -C "$tool_root" -c user.name=test -c user.email=test@example.test commit -qm 'controlled task definitions'
git -C "$tool_root" update-ref refs/remotes/origin/main HEAD
repo="$tool_root"
cd "$repo"

echo "==> review skill names both role dispatches and record authority"
for text in '[stage.challenge].finders' '[stage.review].finders' challenger reviewer \
    'dev-flow-support/assets/dev-flow-exit.sh' 'dev-flow-support/assets/render-dev-flow.sh' 'assets/round-push.sh' \
    'run.json.evidence_comments' 'fenced JSON' 'git remote get-url origin' \
    'gh repo view "$origin_url"' 'inline confidence-stage procedure' \
    'validated finding records' 'override it upward' 'run.json.interventions'; do
    grep -Fq "$text" "$skill" || fail "review skill is missing $text"
done
# The split strategy (#747) — the third convergence move, beside deleting the
# scaffolding and restructuring it to invariants. Asserted as text because
# that is what it is: policy the stage skills carry, since AGENTS.md here is
# copier-owned by harmon-init and cannot hold it.
for text in 'split the mechanism out' 'verdict.split_candidate' \
    'on the current milestone' 'never left to memory' \
    'disposition: split' 'run.json.splits' \
    'deletion, restructuring, or splitting out of' \
    'validate the pair here, before the stage'; do
    grep -Fq "$text" "$skill" || fail "review skill is missing the split strategy: $text"
done
integrate_skill="ai/skills/universal/integrate/SKILL.md"
# What integration owns of the split: the filing obligation, and the rule that
# splitting is not an integration move. What a blocked stop OFFERS a
# maintainer, and how it renders, is #813's — deliberately not asserted here.
for text in 'filed on the current milestone by the agent that' \
    'never left to memory'; do
    grep -Fq "$text" "$integrate_skill" ||
        fail "integrate skill is missing the split filing obligation: $text"
done
# The rendering is split out to #813; the skill must still warn an integration
# stop off blocker-comment, which borrows a confidence-stage verdict.
grep -Fq 'Do not use `render-dev-flow.sh blocker-comment` for an integration stop' "$integrate_skill" ||
    fail "integrate skill does not warn off the untrustworthy integration blocker rendering"
grep -Fq 'Splitting is not an integration move' "$integrate_skill" ||
    fail "integrate skill does not state that splitting is not an integration move"
# A split is recorded in two documents that are cross-checked only when the run
# record is validated WITH its adjudications, and nothing else in the stage
# does that (the readiness gate calls the renderer, which does not read
# splits). The procedure must say so, and must say a split is confidence-stage
# only.
grep -Fq 'dev-flow-support/assets/validate-result-schemas.mjs run <run.json> --adjudication' "$integrate_skill" ||
    fail "integrate skill does not validate the split's cross-document state"

grep -Fq 'display login is non-authoritative metadata' "$skill" ||
    fail "review skill treats mutable display login as evidence identity"
grep -Fq 'Immediately before that remediation dispatch' "$skill" ||
    fail "review skill does not enforce breadth before remediation"
grep -Fq 'Immediately before every implementer invocation' ai/skills/universal/orchestrate/SKILL.md ||
    fail "orchestrate skill does not account for total agent-run breadth"
grep -Fq 'never consume `[breadth].max_agent_runs`' "$skill" ||
    fail "review skill charges confidence finders to the implementer budget"
for text in 'mandatory round-two scaffolding checkpoint' \
    'A rewrite of `continue`, remediation, or exit handling must preserve' \
    'publish only the verified or corrected provenance and fingerprint values' \
    'publish a terminal blocker instead' \
    'must finish before reserving any comment' \
    'Never reserve an oversized unsplit body' \
    "candidates' run, head, role, finder"; do
    grep -Fq "$text" "$skill" || fail "review invariant is missing: $text"
done
grep -Fq 'resolved cap is `0`' "$skill" ||
    fail "review skill does not skip finder dispatch for a disabled stage"

echo "==> review names the local recorder and sanctioned checkout lifecycle"
for text in 'Use `assets/record-pass.sh` to record a local role envelope and `assets/prepare-review-checkout.sh` to run a trusted finder against a clean detached candidate checkout.' \
    'Only `action: adjudicate`' 'A failed validator stops every later step' \
    '**Sanctioned worktree exception:**' 'hooks are disabled' 'scripts/lib/' \
    '--owner-token <token>' 'Integrator passes are outside' \
    'Awaiting an orchestrator adjudication exits **23**' \
    'Every valid verification-only projection is atomically' \
    'skip-worktree or assume-unchanged' 'An interrupted run may leave its checkout' \
    'Candidate finder and library bytes remain' \
    'The first-adoption path is an attributable operator pin to an immutable' \
    'both pinned inputs, fail closed.'; do
    grep -Fq -- "$text" "$skill" || fail "review local-pass contract is missing: $text"
done

echo "==> review names the one tool that may judge a change to the governing files (#793)"
for text in "**Only the merge base's own tools judge a change to" 'worktree add --detach <dir> <merge base>' \
    'only the trusted start protects' 'run `node <governing-engine> --run <record> --stage' \
    'run the exit command again with the same engine copy' 'start it from the same copy' \
    "the operator's pinned copy from outside every" \
    "from the default branch's checkout; run the second in the lane's worktree" \
    "a refusal by the merge base's own tool"; do
    grep -Fq -- "$text" "$skill" || fail "review governing-engine contract is missing: $text"
done
if grep -Fq 'dev-flow-exit.sh --run' "$skill"; then
    fail "review skill still runs the checkout's own exit wrapper by hand"
fi

echo "==> review stage advance writes and validates schema-shaped transitions"
for text in 'Before replacing `run.json`, write the complete candidate beside it' \
    'dev-flow-support/assets/validate-result-schemas.mjs run <candidate> --receipts <candidate>' \
    'Rename the candidate over `run.json` only' \
    'after that validation passes' \
    'dev-flow-support/assets/validate-result-schemas.mjs run <run.json> --receipts <run.json>' \
    'Operational `run.json` records validate under the schema with their trusted' \
    '`receipts` sequence intact' \
    'enforcing the binding here at write time rather than only later' \
    'First recognize and' \
    'validate an exact already-applied current-to-next transition; adopt it' \
    'appending a second transition' \
    'Otherwise require the last transition to name' \
    'Close the current transition by setting its `exit` to' \
    '`"<rule>: <detail>"`' \
    'therefore starts' \
    'with one of `continue`, `converged`, `diverging`, or `capped`' \
    'Capture one UTC timestamp. In' \
    'the same complete candidate, append exactly' \
    '`{"stage":"<next>","entered_at":"<timestamp>"}` to `stage_transitions` and its' \
    'matching `{"kind":"transition","stage":"<next>","entered_at":"<same timestamp>"}`' \
    'receipt to `receipts`' \
    'append `{from,to,at,reason}`' \
    'resolved cap is at least `1`'; do
    grep -Fq "$text" "$skill" || fail "review stage-advance recipe is missing: $text"
done
advance_fixture="ai/schemas/fixtures/run.schema/valid/empty-round-challenge-to-review.json"
node ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs run "$advance_fixture" --receipt --no-adjudications ||
    fail "empty-round challenge-to-review transition fixture is invalid"
jq -e '
    .stage_transitions[-2] == {
      stage: "challenge",
      entered_at: "2026-09-13T12:04:00Z",
      exit: "converged: empty_round after round 1"
    } and
    .stage_transitions[-1] == {
      stage: "review",
      entered_at: "2026-09-13T12:05:00Z"
    } and
    ([.stage_transitions[] | has("from") or has("to") or has("at") or has("reason")] | any | not)
' "$advance_fixture" >/dev/null || fail "empty-round advance fixture does not pin the writer shape"

reentry_fixture="ai/schemas/fixtures/run.schema/valid/reentered-challenge-to-review.json"
echo "==> post-rename crash re-entry adopts the applied transition before fresh-write checks"
node ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs run "$reentry_fixture" --receipt --no-adjudications ||
    fail "re-entered challenge-to-review transition fixture is invalid"
jq -e '
    ([.stage_transitions[] | select(.stage == "challenge")] | length) == 1 and
    ([.stage_transitions[] | select(.stage == "review")] | length) == 1 and
    .stage_transitions[-2] == {
      stage: "challenge",
      entered_at: "2026-09-13T12:04:00Z",
      exit: "converged: two_consecutive rounds 3 and 4"
    } and
    .stage_transitions[-1] == {
      stage: "review",
      entered_at: "2026-09-13T12:05:00Z"
    }
' "$reentry_fixture" >/dev/null || fail "re-entry fixture does not adopt exactly one applied transition"

adopt_line=$(grep -nF 'validate an exact already-applied current-to-next transition; adopt it' "$skill" | cut -d: -f1)
fresh_line=$(grep -nF 'Otherwise require the last transition to name' "$skill" | cut -d: -f1)
[ -n "$adopt_line" ] && [ -n "$fresh_line" ] && [ "$adopt_line" -lt "$fresh_line" ] ||
    fail "post-rename adoption is not ordered before the fresh-write precondition"

grep -Fq 'wall_clock_min' ai/skills/universal/orchestrate/SKILL.md ||
    fail "orchestrate skill does not enforce the whole-run wall-clock ceiling"
grep -Fq 'validate-result-schemas.mjs brief "$brief_path"' \
    ai/skills/universal/orchestrate/SKILL.md ||
    fail "orchestrator does not validate a rendered brief before dispatch"
grep -Fq 'validated `brief.envelope.schema.json` envelope; never scrape' \
    ai/skills/universal/implement/SKILL.md ||
    fail "implement routing still reads run identity from prose"
for text in 'Retry an unavailable primary' 'already active dev-flow-v2 run' \
    'outside-sandbox Bash pass' 'distinct_families' \
    'assembly.canonical_head' 'adopt the existing entry without appending' \
    'sole external action still authorized'; do
    grep -Fq "$text" "$skill" ai/skills/universal/implement/SKILL.md \
        ai/skills/universal/orchestrate/SKILL.md ||
        fail "review workflow documentation is missing $text"
done

echo "==> stage-exit, sequencing, and CI-concluded rules are stated at the point of use (#918)"
for target_skill in "$skill" ai/skills/universal/implement/SKILL.md; do
    grep -qiE 'two consecutive' "$target_skill" ||
        fail "$target_skill does not state the two-consecutive exit rule"
    grep -qiE 'concluded successfully' "$target_skill" ||
        fail "$target_skill does not state the CI-concluded successfully readiness rule"
    grep -qiE 'concurrent rounds are invalid for exit' "$target_skill" ||
        fail "$target_skill does not state the sequencing rule forbidding concurrent exit rounds"
    grep -Fq 'resolved cap is 0 and the stage never opened' "$target_skill" ||
        fail "$target_skill does not state the cap-0 challenge sequencing exception"
    grep -Fq 'Loop cap and exit' "$target_skill" ||
        fail "$target_skill does not cite AGENTS.md § Loop cap and exit"
    grep -Fq 'Who decides, and what is delegated' "$target_skill" ||
        fail "$target_skill does not cite AGENTS.md § Who decides, and what is delegated"
    grep -Fq 'Readiness gate' "$target_skill" ||
        fail "$target_skill does not cite AGENTS.md § Readiness gate"
    grep -Fq '0 never opens' "$target_skill" ||
        fail "$target_skill does not state the zero-cap confidence-stage rule"
    grep -Fq 'resolved integration cap is 0' "$target_skill" ||
        fail "$target_skill does not state the cap-0 integration exception"
    grep -qiE 'empty round' "$target_skill" ||
        fail "$target_skill does not state the empty-round exit rule"
    grep -Fq 'min_rounds' "$target_skill" ||
        fail "$target_skill does not state the min_rounds requirement for empty rounds"
    grep -Fq 'min(min_rounds, cap)' "$target_skill" ||
        fail "$target_skill does not state the effective floor min(min_rounds, cap) for empty rounds"
    grep -qiE 'capped final round' "$target_skill" ||
        fail "$target_skill does not state the capped-final-round exit rule"
    grep -Fq 'terminal and clean' "$target_skill" ||
        fail "$target_skill does not state the terminal and clean Codex requirement"
    grep -Fq 'pending or an empty check list is indeterminate, never a pass' "$target_skill" ||
        fail "$target_skill does not state the fail-closed pending/empty check list rule"
    # harmon-devkit#2432: the fix-before-merge rule (#2303) and its
    # last-round deferral bind the inline procedure as they bind /review.
    target_flat="$(tr '\n' ' ' <"$target_skill" | tr -s '[:space:]' ' ')"
    for text in 'A confirmed P2 is fixed before the change lands' \
        'in the round that finds it — but only in a round that leaves the stage open' \
        'P2 found in a round that ends the stage (it converges, or it is the capped final round)' \
        'never fixed in place, because a fix there would land with no round left to review it'; do
        case "$target_flat" in
        *"$text"*) ;;
        *) fail "$target_skill does not state the confirmed-P2 rule: $text" ;;
        esac
    done
done
grep -Fq 'for an active dev-flow-v2 run, in the run record' ai/skills/universal/implement/SKILL.md ||
    fail "implement skill does not condition the run-record requirement on an active v2 run"
entry_gate_line="$(grep -n '^## Entry gate$' "$skill" | cut -d: -f1)"
dispatch_line="$(grep -n '^## Dispatch and receipt$' "$skill" | cut -d: -f1)"
[ -n "$entry_gate_line" ] && [ -n "$dispatch_line" ] && [ "$entry_gate_line" -lt "$dispatch_line" ] ||
    fail "review skill does not fail topology before dispatch"
for role in challenger reviewer; do
    agent="ai/agents/$role.md"
    grep -Fq "ai/schemas/result.$role.schema.json" "$agent" ||
        fail "$role does not name its result schema"
    # harmon-devkit#787: a finder without a shell can fulfil this contract. It
    # returns the envelope; the owner of the run record validates it.
    for text in 'Resolving the assets' 'DEV_FLOW_SUPPORT' 'validate-result-schemas'; do
        ! grep -Fq "$text" "$agent" ||
            fail "$role is told to run the validator, which needs a shell: $text"
    done
    agent_flat="$(tr '\n' ' ' <"$agent" | tr -s '[:space:]' ' ')"
    for text in "Return one complete \`result.$role\` envelope with nothing around it" \
        'a bare payload is not a result' \
        'otherwise the timestamp your dispatch supplies' \
        'the observed effort of each Codex run (as `invocation_observations`)' \
        'The owner of the run record validates it when it is receipted.'; do
        case "$agent_flat" in
        *"$text"*) ;;
        *) fail "$role is missing the result contract: $text" ;;
        esac
    done
    grep -Fq 'validated finding records' "$agent" ||
        fail "$role cannot compare finding provenance across rounds"
    # harmon-devkit#941 challenge round 5 (maintainer decision): the role
    # agents keep ASSEMBLING the pass — envelope mode fails closed for Codex
    # (#1365), so delegating to it left the default stages with no producer.
    grep -Fq -- '--envelope' "$agent" &&
        fail "$role delegates to envelope mode; the role agents assemble passes (#1365)"
done
# Envelope mode is an additional producer where it publishes, never a
# replacement for the role agents, and the caller still owns the receipt.
skill_flat="$(tr '\n' ' ' <"$skill" | tr -s '[:space:]' ' ')"
for text in 'The role agents assemble the pass for every `labelled-text` finder' \
    'Envelope mode is an additional producer, where it publishes.' \
    'Codex envelope mode currently fails closed' 'harmon-devkit#1365' \
    '**An `agent` finder always runs through its runner.**' 'It writes its envelope to `<record>/candidates/`, not to `passes/`' \
    'never run the finder on another harness' 'It runs only with the envelope flags.' \
    'Before starting any task or runner for an `agent` finder' 'git diff --no-renames --name-only <base>...<head>' \
    '`.devflow.toml`, `agent-registry.json`, `Taskfile.yml`, `taskfiles/`' \
    '`scripts/stage-review.sh`, `scripts/finder-review.sh`, `scripts/lib/`' \
    'ai/skills/universal/dev-flow-support/' '.claude/skills/dev-flow-support/' '.agents/skills/dev-flow-support/' \
    'the finder counts as unavailable, and the fallback rules above decide. There is no retry for such a change' \
    "Nothing else takes the finder's slot under its name" \
    'A finder of another kind than `agent` is unavailable only where the harness can neither dispatch that role nor run a runner' \
    'The runner itself refuses a checkout off the captured head or with uncommitted or untracked files' \
    'Append the pass receipt, then verify.' 'never writes `run.json`' \
    'One command decides whether a pass is accepted: `dev-flow-support/assets/run-record.mjs receipt`, run by the owner of the run record' \
    'Never repair, complete, or unwrap that text.' \
    'it compares every fact the finder had to copy, the producer included' \
    '**A receipted pass stands** for its stage, round, and slot.' \
    '**Otherwise act on the cause a refusal names.** Only when the envelope itself is refused' \
    'the slot counts as unavailable, and the retry and fallback rules above apply' \
    'the fallback list, which only `record-pass.sh` checks' \
    'a finder without a clock copies that time into `produced_at`' \
    '{"kind": "pass", "file": "<stage>-r<round>-<slot>"}' 'is an **orphan**' \
    'never delete or overwrite that file' 'a pre-existing destination is a refusal, never an overwrite'; do
    case "$skill_flat" in
    *"$text"*) ;;
    *) fail "review skill is missing the dispatch contract: $text" ;;
    esac
done
case "$skill_flat" in
*'The finder invocation in envelope mode is the dispatched role'*)
    fail "review skill still makes envelope mode the only producer"
    ;;
*'re-validate it with the same'* | *'Persist each immutable accepted result'*)
    fail "review skill names a second owner beside the receipt (harmon-devkit#787)"
    ;;
esac
implement_flat="$(tr '\n' ' ' <ai/skills/universal/implement/SKILL.md | tr -s '[:space:]' ' ')"
for text in 'role agents assemble the pass for every `labelled-text` finder' \
    'follow the **Runner exception** in `review/SKILL.md`' \
    '`task challenge -- --finder <finder> --policy <record>/policy.json` or `task review -- --finder <finder> --policy <record>/policy.json`' \
    'It runs only with the envelope flags.' 'apply the changed-path rule in `review/SKILL.md` to `base` and `head` before dispatch' \
    'pass `--model <model>` before `--envelope` when `policy.json` names no model for it or to override one' \
    'The agent runner prints the path under `<record>/candidates/` for the receipt.' \
    "name the finder and the run's policy: \`task challenge -- --finder <finder> --policy <record>/policy.json\` or \`task review -- --finder <finder> --policy <record>/policy.json\`. The bare task" \
    'a lane never receipts or adjudicates its own'; do
    case "$implement_flat" in
    *"$text"*) ;;
    *) fail "implement skill is missing the producer/receipt contract: $text" ;;
    esac
done
for doc in "$skill" ai/skills/universal/implement/SKILL.md; do
    for phrase in 'dev-flow-support/assets/finder-review.sh' 'dev-flow-support/assets/stage-review.sh' \
        'pwd -P' '"$support_dir/stage-review.sh" "$stage" --finder'; do
        grep -qF "$phrase" "$doc" || fail "$doc lacks $phrase"
    done
done
# The only references to the old paths describe the twin or list legacy
# governing inputs. Neither tells a reader to run a repository-root script.
check_runner_docs() {
    local hits line rc=0
    hits="$(git -C "$1" grep -E 'scripts/(stage|finder)-review\.sh' -- \
        ':(glob)ai/skills/**/*.md' ':(glob)ai/agents/**/*.md')" || rc=$?
    [ "$rc" -eq 1 ] && return 0
    [ "$rc" -eq 0 ] || return 1
    while IFS= read -r line; do
        case "$line" in
        'ai/skills/universal/dev-flow-support/assets/lib/review-instructions/README.md:`scripts/codex-review.sh` and `scripts/finder-review.sh` — and the severity') ;;
        'ai/skills/universal/review/SKILL.md:the legacy paths `scripts/stage-review.sh`, `scripts/finder-review.sh`, `scripts/lib/`,') ;;
        *) return 1 ;;
        esac
    done <<<"$hits"
}
check_runner_docs "$source_root" || fail 'could not rule out obsolete runner paths in skills or agents'
git init -q -b main "$tmp/subject"
mkdir -p "$tmp/subject/ai/skills/example/assets"
printf 'Run `scripts/stage-review.sh`.\n' >"$tmp/subject/ai/skills/example/assets/brief.md"
git -C "$tmp/subject" add -f ai/skills/example/assets/brief.md
if check_runner_docs "$tmp/subject"; then fail 'obsolete path in brief escaped detection'; fi
dev_flow_support_skill="ai/skills/universal/dev-flow-support/SKILL.md"
grep -Fq 'Resolving the assets from an agent file' "$dev_flow_support_skill" ||
    fail "dev-flow-support skill is missing the agent-file asset resolution section"
grep -Fq 'DEV_FLOW_SUPPORT=' "$dev_flow_support_skill" ||
    fail "dev-flow-support skill is missing the DEV_FLOW_SUPPORT resolution snippet"
grep -Fq 'synthesis_of' ai/skills/universal/orchestrate/SKILL.md ||
    fail "orchestrate skill does not preserve council synthesis provenance"
for model_skill in "$skill" ai/skills/universal/orchestrate/SKILL.md \
    ai/skills/universal/breakdown/SKILL.md; do
    ! grep -Fq 'disable-model-invocation: true' "$model_skill" ||
        fail "$model_skill is not model-invocable"
    grep -Fq 'Use when' "$model_skill" || fail "$model_skill has no model discovery trigger"
done
! grep -Eq '(^|[[:space:]])flock([[:space:]]|$)' "$monitor" ||
    fail "monitor depends on non-portable flock"
grep -Fq 'shasum -a 256' "$monitor" || fail "monitor has no stock-macOS SHA-256 fallback"

echo "==> fixture-driven review-stage dry run converges"
set +e
out="$(node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "$fixture/run" --stage review \
    --policy "$fixture/policy.toml" --current-head \
    "$(jq -r '.head' "$fixture/run/passes/review-r1-codex-cli.json")" --json)"
status=$?
set -e
[ "$status" -eq 20 ] || fail "expected converged exit 20, got $status"
jq -e '.outcome == "converged" and .reason == "empty_round" and .rounds_counted == 1' \
    <<<"$out" >/dev/null || fail "fixture exit verdict differs: $out"

echo "==> the round plan uses selected primaries and requires the reader's shortfall disclosure"
for text in 'assets/record-pass.sh --plan' 'challenge_selected' 'review_selected' 'slot-failure' 'adjudication_groups' 'sources'; do
    grep -Fq "$text" "$skill" || fail "review skill is missing $text"
done
node --input-type=module - "$tmp" <<'NODE'
import assert from 'node:assert/strict'
import { writeFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import { readBranchPolicy, resolvePolicy } from './ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs'
const doc = readBranchPolicy('ai/schemas/fixtures/devflow-conformance/v3/base.toml')
const file = process.argv[2] + '/resolved.json'
for (const stage of ['challenge', 'review']) {
  const [own, first, second] = doc.stage[stage].finders
  const plan = (projection) => {
    writeFileSync(file, JSON.stringify(projection))
    return spawnSync('bash', ['ai/skills/universal/review/assets/record-pass.sh', '--plan', stage, '--policy', file], { encoding: 'utf8' })
  }
  const available = { 'codex-verification': 'gpt', 'codex-adversarial': 'gpt' }
  const resolve = () => resolvePolicy(doc, { acceptSchemaV3: true, rigor: 'deep',
    finderEvidence: { implementer_family: 'gpt', available } })
  const narrow = resolve()
  const short = JSON.parse(plan(narrow).stdout)
  assert.deepEqual([short.requested, short.finders, short.on_shortfall], [2, [own], 'disclose'])
  assert.notEqual(plan({ ...narrow, exceptions: [] }).status, 0)
  Object.assign(available, { [first]: 'gemini', [second]: 'claude' })
  assert.deepEqual(JSON.parse(plan(resolve()).stdout).finders, [first, second])
}
NODE

echo "==> a multi-finder logical round spends one unit of the cap, with one receipt per pass"
# #796 acceptance: /review runs every finder in the stage's `finders` array for
# a round, writes one receipt per finder pass, and advances the cap by ONE.
# The two fixtures below are the dry runs for that — a two-finder round and a
# single-finder round of a different family. The pair is Codex+Copilot rather
# than Codex+CodeRabbit because CodeRabbit is registered PR-side only: its CLI
# takes no target from us, so a local pass could not be bound to the round's
# reviewed_head (see docs/guides/codex-review.md). The Codex+CodeRabbit
# multi-finder round is covered where it is actually supported — the
# integration stage, in scripts/test-integrate-readiness.sh.
multi_fixture="ai/schemas/fixtures/exit/multi-finder-round-codex-and-copilot"
solo_fixture="ai/schemas/fixtures/exit/copilot-only-round"
multi_head="$(jq -r '."current-head"' "$multi_fixture/invoke.json")"

policy_resolve() {
    # --registry and --task-targets are not optional here: without them the
    # reader exits 3 (indeterminate — nothing to cross-validate finder slugs
    # against), and a per-run finder request that is never cross-validated is
    # exactly the hole these cases exist to close.
    node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy "$1/policy.toml" \
        --registry "$1/registry.json" --task-targets "$1/task-targets.json" \
        --json "${@:2}"
}
[ "$(jq -r '.stages.review.finders | length' <<<"$(policy_resolve "$multi_fixture")")" -eq 2 ] ||
    fail "the multi-finder fixture does not configure two review-stage primaries"
[ "$(find "$multi_fixture/run/passes" -name 'review-r1-*.json' | wc -l)" -eq 2 ] ||
    fail "a two-finder round did not write one pass receipt per finder"
[ "$(jq -r '[.receipts[] | select(.kind == "pass")] | length' "$multi_fixture/run/run.json")" -eq 2 ] ||
    fail "a two-finder round did not record one pass receipt per finder in run.json"

set +e
multi_out="$(node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "$multi_fixture/run" --stage review \
    --policy "$multi_fixture/policy.toml" --current-head "$multi_head" --json)"
status=$?
set -e
[ "$status" -eq 20 ] || fail "multi-finder round did not converge (exit $status): $multi_out"
jq -e '.rounds_counted == 1' <<<"$multi_out" >/dev/null ||
    fail "a round with two finders spent more than one unit of the review cap: $multi_out"

echo "==> a single-finder round of a different family converges the same way"
solo_head="$(jq -r '."current-head"' "$solo_fixture/invoke.json")"
[ "$(jq -r '.stages.review.finders[0]' <<<"$(policy_resolve "$solo_fixture")")" = copilot-verification ] ||
    fail "the Copilot-only fixture does not configure copilot-verification"
set +e
solo_out="$(node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "$solo_fixture/run" --stage review \
    --policy "$solo_fixture/policy.toml" --current-head "$solo_head" --json)"
status=$?
set -e
[ "$status" -eq 20 ] || fail "Copilot-only round did not converge (exit $status): $solo_out"
jq -e '.rounds_counted == 1' <<<"$solo_out" >/dev/null ||
    fail "a one-finder round did not spend exactly one unit of the review cap: $solo_out"

echo "==> a per-run finder request adds to the config and can never remove from it"
selection="$(policy_resolve "$solo_fixture" --add-finder review:codex-verification)"
jq -e '.stages.review.finders == ["copilot-verification", "codex-verification"]' \
    <<<"$selection" >/dev/null ||
    fail "an added finder did not join the configured set: $selection"
narrowed="$(policy_resolve "$multi_fixture" --select-finder review:codex-verification)"
jq -e '.stages.review.finders == ["codex-verification", "copilot-verification"] and
    (.finder_selection[0].retained_despite_selection == ["copilot-verification"])' \
    <<<"$narrowed" >/dev/null ||
    fail "a narrower per-run selection removed a config-required finder: $narrowed"
echo "==> a per-run addition is registry-checked"
tight_policy="$tmp/tight-breadth.toml"
sed 's/^max_agent_runs = 8$/max_agent_runs = 2/; s/^max_parallel_agents = 3$/max_parallel_agents = 2/' \
    "$solo_fixture/policy.toml" >"$tight_policy"
node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy "$tight_policy" \
    --registry "$solo_fixture/registry.json" --task-targets "$solo_fixture/task-targets.json" \
    --json >/dev/null ||
    fail "the tight-breadth policy is not valid on its own, so the case proves nothing"
node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy "$tight_policy" \
    --registry "$solo_fixture/registry.json" --task-targets "$solo_fixture/task-targets.json" \
    --add-finder review:codex-verification --json >/dev/null ||
    fail "adding a finder was charged against [breadth].max_agent_runs"
set +e
unknown_add="$(node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy "$tight_policy" \
    --registry "$solo_fixture/registry.json" --task-targets "$solo_fixture/task-targets.json" \
    --add-finder review:not-a-registered-finder 2>&1)"
status=$?
set -e
[ "$status" -eq 1 ] || fail "an unregistered per-run addition resolved cleanly (exit $status)"
grep -Fq 'per-run selection adds unknown finder' <<<"$unknown_add" ||
    fail "an added finder is no longer registry-checked: $unknown_add"

echo "==> the resolver and the exit computation agree about a per-run addition"
node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy "$tight_policy" \
    --registry "$solo_fixture/registry.json" --task-targets "$solo_fixture/task-targets.json" \
    --add-finder review:codex-verification --json >/dev/null ||
    fail "the resolver rejected the tight policy, so the comparison proves nothing"
set +e
tight_exit_out="$(node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "$solo_fixture/run" --stage review \
    --policy "$tight_policy" --registry "$solo_fixture/registry.json" --current-head "$solo_head" \
    --add-finder review:codex-verification --json)"
status=$?
set -e
grep -Fq 'cannot cover' <<<"$tight_exit_out" &&
    fail "the exit computation charged a per-run finder against breadth: $tight_exit_out"
jq -e '.reason | contains("codex-verification")' <<<"$tight_exit_out" >/dev/null ||
    fail "the exit computation did not treat the added finder as a round slot: $tight_exit_out"

echo "==> a per-run finder selection reaches the exit computation, not just the resolver"
# devflow-policy.mjs applies --add-finder to its own in-memory result;
# dev-flow-exit.mjs re-resolves the same policy file independently. Without the
# identical union there, an added finder is not a slot: its pass and findings
# are dropped and the round can report converged on the configured slots alone.
set +e
added_slot_out="$(node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "$solo_fixture/run" --stage review \
    --policy "$solo_fixture/policy.toml" --registry "$solo_fixture/registry.json" --current-head "$solo_head" \
    --add-finder review:codex-verification --json)"
status=$?
set -e
[ "$status" -eq 2 ] ||
    fail "an added finder was not treated as a round slot by the exit computation (exit $status): $added_slot_out"
jq -e '.outcome == "indeterminate" and (.reason | contains("codex-verification"))' \
    <<<"$added_slot_out" >/dev/null ||
    fail "the exit computation did not demand the added finder's own slot: $added_slot_out"

echo "==> confidence finders never consume [breadth].max_agent_runs (#807)"
# specs/dev-flow-v2.md and SKILL.md both say confidence finders spend the
# rounds envelope, not breadth. A configured multi-finder stage must resolve
# cleanly even when max_agent_runs is too small to cover a worst-case
# primary+retry+fallback chain — and the result must be identical whether the
# finders were configured or added per-run.
tight_multi_policy="$tmp/tight-multi-breadth.toml"
sed 's/^max_agent_runs = 8$/max_agent_runs = 2/; s/^max_parallel_agents = 3$/max_parallel_agents = 2/' \
    "$multi_fixture/policy.toml" >"$tight_multi_policy"
configured_out="$(node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy "$tight_multi_policy" \
    --registry "$multi_fixture/registry.json" --task-targets "$multi_fixture/task-targets.json" \
    --json)" ||
    fail "a tight policy with two configured review finders was rejected on breadth (#807)"
jq -e '.cross_validation.errors == []' <<<"$configured_out" >/dev/null ||
    fail "crossValidate raised errors for configured confidence finders: $(jq -r '.cross_validation.errors[]' <<<"$configured_out")"
# The same effective set reached via --add-finder must resolve identically.
added_out="$(node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy "$tight_policy" \
    --registry "$solo_fixture/registry.json" --task-targets "$solo_fixture/task-targets.json" \
    --add-finder review:codex-verification --json)" ||
    fail "a tight policy with a per-run-added review finder was rejected on breadth"
jq -e '.cross_validation.errors == []' <<<"$added_out" >/dev/null ||
    fail "crossValidate raised errors for a per-run confidence finder: $(jq -r '.cross_validation.errors[]' <<<"$added_out")"

echo "==> the effective finder set renders as a disclosure under the rigor line"
disclosure_record="$tmp/finder-disclosure"
mkdir -p "$disclosure_record"
jq -n '{rigor:{level:"standard",source:"default_rigor"},
        rounds:{challenge:3,review:3,integration:2,remediation:2,min_rounds:1},
        disclosures:[{kind:"finders",
          detail:"review: codex-verification, copilot-verification (config: codex-verification; added this run: copilot-verification)"}]}' \
    >"$disclosure_record/policy.json"
disclosure_out="$(ai/skills/universal/dev-flow-support/assets/render-dev-flow.sh policy-disclosure --record "$disclosure_record")"
grep -Fq 'rigor: `standard`' <<<"$disclosure_out" ||
    fail "the rigor line did not render: $disclosure_out"
grep -Fq -- '- finders: review: codex-verification, copilot-verification' <<<"$disclosure_out" ||
    fail "the effective finder set was not disclosed beside the caps: $disclosure_out"

for text in 'spends **one** unit of the stage' 'Per-run finder selection' \
    'never remove one the configuration requires' \
    'never repository content' 'disclosures[]` entry of kind `finders`' \
    'Pass the same flags to'; do
    grep -Fq "$text" "$skill" || fail "review skill is missing the multi-finder rule: $text"
done

echo "==> pre-adjudication verification remains distinct from an exit"
pre_record="$tmp/pre-adjudication"
mkdir -p "$pre_record/passes"
cp "$fixture/run/run.json" "$pre_record/run.json"
cp "$fixture/run/passes/review-r1-codex-cli.json" "$pre_record/passes/"
set +e
pre_out="$(node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "$pre_record" --stage review \
    --policy "$fixture/policy.toml" --current-head \
    "$(jq -r '.head' "$fixture/run/passes/review-r1-codex-cli.json")" --verification-only --json)"
status=$?
set -e
[ "$status" -eq 0 ] || fail "pre-adjudication verification failed: $pre_out"
jq -e '.outcome == "verification" and .action == "adjudicate"' <<<"$pre_out" >/dev/null ||
    fail "pre-adjudication projection was not distinct from an exit"

echo "==> pre-adjudication verification rejects a round beyond the cap"
over_cap_record="$tmp/over-cap"
mkdir -p "$over_cap_record/passes"
cp "$fixture/run/run.json" "$over_cap_record/run.json"
jq '.payload.round = 99' "$fixture/run/passes/review-r1-codex-cli.json" \
    >"$over_cap_record/passes/review-r1-codex-cli.json"
set +e
over_cap_out="$(node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "$over_cap_record" --stage review \
    --policy "$fixture/policy.toml" --current-head \
    "$(jq -r '.head' "$fixture/run/passes/review-r1-codex-cli.json")" --verification-only --json)"
status=$?
set -e
[ "$status" -eq 2 ] || fail "over-cap pre-adjudication evidence returned $status"
jq -e '.outcome == "indeterminate" and (.reason | contains("exceed"))' \
    <<<"$over_cap_out" >/dev/null || fail "over-cap pre-adjudication evidence was accepted: $over_cap_out"

echo "==> pre-adjudication verification terminalizes an incomplete finder round"
incomplete_fixture="ai/schemas/fixtures/exit/finder-unavailable-one-of-two-slots"
set +e
incomplete_out="$(node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "$incomplete_fixture/run" --stage review \
    --policy "$incomplete_fixture/policy.toml" \
    --current-head 0101010101010101010101010101010101010101 \
    --verification-only --json)"
status=$?
set -e
[ "$status" -eq 22 ] || fail "incomplete pre-adjudication round returned $status: $incomplete_out"
jq -e '.outcome == "capped" and .reason == "finder_unavailable" and
    .action == "escalate" and .incomplete_round == 1 and
    .partial_findings == ["review-r1-codex-cli-1"] and
    (.verified_findings | length) == 0' <<<"$incomplete_out" >/dev/null ||
    fail "incomplete round incorrectly authorized adjudication: $incomplete_out"

echo "==> pre-adjudication verification refuses a stale non-current-head round"
invalidated_fixture="ai/schemas/fixtures/exit/continue-invalidated"
set +e
invalidated_out="$(node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "$invalidated_fixture/run" --stage review \
    --policy "$invalidated_fixture/policy.toml" \
    --current-head 0202020202020202020202020202020202020202 \
    --heads "$invalidated_fixture/heads.json" --verification-only --json)"
status=$?
set -e
[ "$status" -eq 0 ] || fail "invalidated pre-adjudication projection returned $status: $invalidated_out"
jq -e '.outcome == "continue" and .reason == "invalidated" and
    .action == "dispatch" and .next_round == 2' <<<"$invalidated_out" >/dev/null ||
    fail "stale round incorrectly authorized adjudication: $invalidated_out"

echo "==> pre-adjudication verification targets the newest unadjudicated round, not an older exact-head round"
newest_stale_record="$tmp/newest-stale-round"
cp -R ai/schemas/fixtures/exit/two-round-converge/run "$newest_stale_record"
rm "$newest_stale_record/adjudications/review-r2.json"
jq '.head = "0202020202020202020202020202020202020202" |
    .payload.reviewed_head = "0202020202020202020202020202020202020202"' \
    "$newest_stale_record/passes/review-r1-codex-cli.json" \
    >"$tmp/review-r1-pass.json"
mv "$tmp/review-r1-pass.json" "$newest_stale_record/passes/review-r1-codex-cli.json"
jq '.reviewed_head = "0202020202020202020202020202020202020202"' \
    "$newest_stale_record/adjudications/review-r1.json" >"$tmp/review-r1-adjudication.json"
mv "$tmp/review-r1-adjudication.json" "$newest_stale_record/adjudications/review-r1.json"
jq '.head = "0101010101010101010101010101010101010101" |
    .payload.reviewed_head = "0101010101010101010101010101010101010101"' \
    "$newest_stale_record/passes/review-r2-codex-cli.json" \
    >"$tmp/review-r2-pass.json"
mv "$tmp/review-r2-pass.json" "$newest_stale_record/passes/review-r2-codex-cli.json"
set +e
newest_stale_out="$(node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --run "$newest_stale_record" \
    --stage review --policy ai/schemas/fixtures/exit/two-round-converge/policy.toml \
    --current-head 0202020202020202020202020202020202020202 \
    --heads ai/schemas/fixtures/exit/two-round-converge/heads.json \
    --verification-only --json)"
status=$?
set -e
[ "$status" -eq 0 ] || fail "newest stale round projection returned $status: $newest_stale_out"
jq -e '.outcome == "continue" and .reason == "invalidated" and
    .action == "dispatch" and .next_round == 3' <<<"$newest_stale_out" >/dev/null ||
    fail "older exact-head round authorized adjudication of newer stale evidence: $newest_stale_out"

echo "==> renderer projects the review record"
rendered="$(ai/skills/universal/dev-flow-support/assets/render-dev-flow.sh adjudication-record --record "$render_record")"
grep -Fq 'review-r1-codex-cli-1' <<<"$rendered" || fail "review finding was not rendered"

echo "==> renderer publishes verified provenance rather than superseded pass provenance"
verified_record="$tmp/verified-render"
cp -R "$render_record" "$verified_record"
verified_findings="$(jq -s '[.[].payload.findings[] | {
    id, provenance_status: "verified", verified_provenance: .provenance,
    fingerprint_status: "verified", verified_fingerprint: .fingerprint
  }]' "$verified_record"/passes/review-*.json)"
jq --argjson findings "$verified_findings" '.stage = "review" |
    .corrections = [{finding_id: "review-r1-codex-cli-1", field: "provenance",
      asserted: "original", corrected: "round:2", evidence: "trusted history"}] |
    .verified_findings = $findings |
    (.verified_findings[] | select(.id == "review-r1-codex-cli-1") |
      .provenance_status) = "corrected" |
    (.verified_findings[] | select(.id == "review-r1-codex-cli-1") |
      .verified_provenance) = "round:2"' \
    "$render_record/verdict.json" >"$verified_record/verdict.json"
verified_rendered="$(ai/skills/universal/dev-flow-support/assets/render-dev-flow.sh round-table --record "$verified_record" --stage review --round 1)"
grep -Fq 'round:2 (corrected)' <<<"$verified_rendered" ||
    fail "renderer published the pass's superseded provenance"
grep -Fq 'original → round:2' <<<"$verified_rendered" ||
    fail "renderer did not accept the exit projection's structured correction"

echo "==> durable publisher owns crash adoption and postcondition refusal"
head="$(jq -r '.head' "$fixture/run/passes/review-r1-codex-cli.json")"
common_dir="$(git rev-parse --path-format=absolute --git-common-dir)"
resolved_state="$("$monitor" state-path --run-id fixture-run)"
[ "$resolved_state" = "$common_dir/dev-flow-v2/runs/fixture-run/monitor.json" ] ||
    fail "monitor state did not resolve through the git common directory"
for unsafe_run_id in . ..; do
    set +e
    "$monitor" state-path --run-id "$unsafe_run_id" >"$tmp/unsafe-run-id.out" 2>&1
    status=$?
    set -e
    [ "$status" -eq 2 ] || fail "unsafe run id $unsafe_run_id was accepted"
    grep -Fq 'run id is missing or unsafe' "$tmp/unsafe-run-id.out" ||
        fail "unsafe run id rejection was not reported"
done
trusted_actor_id="199175422"
trust_source="$tmp/trust-source"
trust_repo="$tmp/trust-repo"
git init -q -b main "$trust_source"
jq -n '{}' >"$trust_source/agent-registry.json"
git -C "$trust_source" add agent-registry.json
git -C "$trust_source" -c user.name='Fixture Author' -c user.email='fixture@example.invalid' \
    commit -qm 'test: registry without orchestrator trust'
jq -n --argjson actor "$trusted_actor_id" '{trusted_orchestrator_actor_ids: [$actor]}' \
    >"$trust_source/agent-registry.json"
git -C "$trust_source" add agent-registry.json
git -C "$trust_source" -c user.name='Fixture Author' -c user.email='fixture@example.invalid' \
    commit -qm 'test: registry with orchestrator trust'
registry_revision="$(git -C "$trust_source" rev-parse HEAD)"
git clone -q "$trust_source" "$trust_repo"
git -C "$trust_repo" remote set-head origin main
# Admission is supplied by lane-init in production; these fixtures isolate monitor behavior.
admit_monitor_fixture() {
    local run_id="$1" record
    record="$(dirname "$("$monitor" state-path --run-id "$run_id" --repo-root "$trust_repo")")/run.json"
    mkdir -p "$(dirname "$record")"
    printf 'fixture\n' >"$(dirname "$record")/owner-slate"
    jq -n --arg run "$run_id" '{schema: 2, run_id: $run, outcome: null,
        dispatch_admission: {slate: "fixture", working: 1, in_flight: 1, at: "2026-01-01T00:00:00Z"}}' >"$record"
}
echo "==> monitor reclaims a lock whose recorded owner is dead"
stale_branch="feat/stale-lock-run"
stale_active_state="$("$monitor" active-path --branch "$stale_branch" --repo-root "$trust_repo")"
mkdir -p "$(dirname "$stale_active_state")"
printf '999999|%s|%s|fixture-dead-owner|Mon Jan  1 00:00:00 2001\n' \
    "$(hostname)" "$(id -u)" >"${stale_active_state}.lock"
admit_monitor_fixture stale-lock-run
stale_generation="$("$monitor" activate --active-state "$stale_active_state" \
    --run-id stale-lock-run --branch "$stale_branch" --expected-predecessor absent --expected-generation 0 \
    --registry-revision "$registry_revision" --writer feature-owner --repo-root "$trust_repo")"
[ "$stale_generation" -eq 1 ] || fail "stale owner recovery did not activate the run"
[ ! -e "${stale_active_state}.lock" ] || fail "recovered monitor lock remained after activation"
branch="feat/fixture-run"
active_state="$("$monitor" active-path --branch "$branch" --repo-root "$trust_repo")"
admit_monitor_fixture fixture-run
generation="$("$monitor" activate --active-state "$active_state" --run-id fixture-run \
    --branch "$branch" --expected-predecessor absent --expected-generation 0 --registry-revision "$registry_revision" \
    --writer feature-owner --repo-root "$trust_repo")"
jq -e --arg registry "$registry_revision" '.registry_revision == $registry' "$active_state" >/dev/null ||
    fail "active run did not pin its registry revision"
state="$("$monitor" state-path --run-id fixture-run --repo-root "$trust_repo")"
active_args=(--active-state "$active_state" --run-id fixture-run --branch "$branch"
    --generation "$generation" --repo-root "$trust_repo")
monitor_reserve() {
    "$monitor" reserve "${active_args[@]}" "$@"
}
monitor_reconcile() {
    "$monitor" reconcile "${active_args[@]}" "$@"
}
comment_marker="dev-flow:fixture-run:challenge:1"
comment_body="<!-- $comment_marker --> fixture evidence"
comment_digest="$(printf '%s' "$comment_body" | sha256_stream)"
comment_binding_args=(--evidence-role challenger --evidence-finder codex-cli)
jq -n '{integrated_lanes: ["lane-a"], discarded_lanes: []}' >"$tmp/assembly-plan.json"
set +e
monitor_reserve --state "$state" --event forged-trust --action comment \
    --expected-head "$head" --writer feature-owner --trusted-actor-id 1 \
    "${comment_binding_args[@]}" \
    --marker "$comment_marker" --payload-digest "$comment_digest" >"$tmp/forged-trust.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "caller-declared actor bypassed the governing registry trust root"
grep -Fq 'not trusted by the governing registry revision' "$tmp/forged-trust.out" ||
    fail "registry-rooted actor rejection was not reported"
set +e
monitor_reserve --state "$tmp/noncanonical-monitor.json" --event split-ledger --action assembly \
    --expected-head "$head" --writer feature-owner >"$tmp/noncanonical.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "non-canonical monitor state path was accepted"
grep -Fq 'monitor state path is not canonical for this run' "$tmp/noncanonical.out" ||
    fail "non-canonical monitor state rejection was not reported"
monitor_reserve --state "$state" --event crash-write --action comment \
    --expected-head "$head" --writer feature-owner --trusted-actor-id "$trusted_actor_id" \
    --registry-revision "$registry_revision" "${comment_binding_args[@]}" \
    --marker "$comment_marker" --payload-digest "$comment_digest" >/dev/null
jq -n --arg run fixture-run --arg head "$head" --arg role challenger --arg finder codex-cli \
    --arg marker "$comment_marker" --arg body "$comment_body" --arg digest "$comment_digest" \
    '{status: "landed", event: "crash-write", action: "comment", head: $head,
      comments: [{comment_id: 42, actor_id: 1, run_id: $run, head: $head,
        role: $role, finder: $finder, marker: $marker, body: $body,
        payload_digest: $digest}]}' \
    >"$tmp/untrusted.json"
set +e
monitor_reconcile --state "$state" --event crash-write --observed "$tmp/untrusted.json" \
    >"$tmp/untrusted.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "untrusted comment postcondition was adopted"
jq -n --arg run fixture-run --arg head "$head" --arg role challenger --arg finder codex-cli \
    --arg actor "$trusted_actor_id" --arg marker "$comment_marker" \
    --arg body "$comment_body" --arg digest "$comment_digest" \
    '{status: "landed", event: "crash-write", action: "comment", head: $head,
      comments: [
        {comment_id: 43, actor_id: $actor, run_id: $run, head: $head,
          role: $role, finder: $finder, marker: $marker, body: $body, payload_digest: $digest},
        {comment_id: 42, actor_id: $actor, run_id: $run, head: $head,
          role: $role, finder: $finder, marker: $marker, body: $body, payload_digest: $digest}
      ]}' \
    >"$tmp/landed.json"
monitor_out="$(monitor_reconcile --state "$state" --event crash-write --observed "$tmp/landed.json")" &&
    grep -Fq 'adopt crash-write' <<<"$monitor_out" || fail "crash-after-write action was not adopted"
jq -e '.cursor == "crash-write" and .actions[0].state == "adopted"' "$state" >/dev/null ||
    fail "adoption did not durably advance the cursor"
jq -e '.actions[0].postcondition.comment_id == "42"' "$state" >/dev/null ||
    fail "monitor did not canonically adopt the lowest matching comment id"

set +e
monitor_reserve --state "$state" --event duplicate-comment-auth --action comment \
    --expected-head "$head" --writer feature-owner --trusted-actor-id "$trusted_actor_id" \
    --registry-revision "$registry_revision" "${comment_binding_args[@]}" --marker "$comment_marker" \
    --payload-digest "$comment_digest" >"$tmp/duplicate-comment-auth.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "duplicate comment reservation identity was accepted"
grep -Fq 'duplicate comment reservation identity' "$tmp/duplicate-comment-auth.out" ||
    fail "duplicate comment reservation refusal was not reported"

conflicting_digest="$(printf '%s' 'changed evidence body' | sha256_stream)"
set +e
monitor_reserve --state "$state" --event conflicting-comment-auth --action comment \
    --expected-head "$head" --writer feature-owner --trusted-actor-id "$trusted_actor_id" \
    --registry-revision "$registry_revision" "${comment_binding_args[@]}" --marker "$comment_marker" \
    --payload-digest "$conflicting_digest" >"$tmp/conflicting-comment-auth.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "comment marker reuse with a changed digest was accepted"
grep -Fq 'duplicate comment reservation identity' "$tmp/conflicting-comment-auth.out" ||
    fail "conflicting comment marker refusal was not reported"

echo "==> comment retry requires a fully bound complete candidate set"
retry_marker="dev-flow:fixture-run:challenge:2"
retry_body="<!-- $retry_marker --> retry evidence"
retry_digest="$(printf '%s' "$retry_body" | sha256_stream)"
monitor_reserve --state "$state" --event comment-retry --action comment \
    --expected-head "$head" --writer feature-owner --trusted-actor-id "$trusted_actor_id" \
    --registry-revision "$registry_revision" "${comment_binding_args[@]}" \
    --marker "$retry_marker" --payload-digest "$retry_digest" >/dev/null
jq -n --arg run fixture-run --arg head "$head" --arg role challenger --arg finder codex-cli \
    --arg event comment-retry --arg action comment \
    --arg actor "$trusted_actor_id" --arg marker "$retry_marker" --arg body "$retry_body" \
    --arg digest "$retry_digest" \
    '{status: "absent", event: $event, action: $action, head: $head, comments: [{comment_id: 84, actor_id: $actor,
      run_id: $run, head: $head, role: $role, finder: $finder, marker: $marker,
      body: $body, payload_digest: $digest}]}' >"$tmp/comment-candidate.json"
for binding in run_id head role finder payload_digest; do
    replacement=wrong
    case "$binding" in
    head) replacement=0000000000000000000000000000000000000000 ;;
    payload_digest) replacement=0000000000000000000000000000000000000000000000000000000000000000 ;;
    esac
    jq --arg binding "$binding" --arg replacement "$replacement" \
        '.comments[0][$binding] = $replacement' "$tmp/comment-candidate.json" \
        >"$tmp/comment-candidate-$binding.json"
    set +e
    monitor_reconcile --state "$state" --event comment-retry \
        --observed "$tmp/comment-candidate-$binding.json" >"$tmp/comment-candidate-$binding.out" 2>&1
    status=$?
    set -e
    [ "$status" -eq 2 ] || fail "comment retry accepted a mismatched $binding binding"
    grep -Fq 'comment candidate conflicts with reservation bindings' \
        "$tmp/comment-candidate-$binding.out" ||
        fail "comment retry did not report its mismatched $binding binding"
done
set +e
monitor_reconcile --state "$state" --event comment-retry \
    --observed "$tmp/comment-candidate.json" >"$tmp/comment-candidate-match.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "comment retry was authorized despite an authenticated match"
grep -Fq 'absent comment observation contains an authenticated match' \
    "$tmp/comment-candidate-match.out" ||
    fail "authenticated comment match did not block retry"
jq -n --arg event comment-retry --arg head "$head" \
    '{status: "absent", event: $event, action: "comment", head: $head, comments: []}' \
    >"$tmp/comment-candidate-empty.json"
monitor_out="$(monitor_reconcile --state "$state" --event comment-retry --observed "$tmp/comment-candidate-empty.json")" &&
    grep -Fq 'retry comment-retry' <<<"$monitor_out" || fail "empty authenticated candidate set did not authorize retry"
jq '.status = "landed" | .event = "comment-retry" | .action = "comment" |
    .head = .comments[0].head' "$tmp/comment-candidate.json" >"$tmp/comment-candidate-landed.json"
monitor_out="$(monitor_reconcile --state "$state" --event comment-retry --observed "$tmp/comment-candidate-landed.json")" &&
    grep -Fq 'adopt comment-retry' <<<"$monitor_out" || fail "retried comment was not adopted"

echo "==> monitor durably enforces the total agent-run budget"
monitor_agent_run() {
    "$monitor" reserve-agent-run "${active_args[@]}" --state "$state" "$@"
}
monitor_out="$(monitor_agent_run --event initial-implementer --max-agent-runs 2 --writer feature-owner)" &&
    grep -Fq 'reserved agent-run initial-implementer 1/2' <<<"$monitor_out" ||
    fail "first agent run was not reserved"
monitor_out="$(monitor_agent_run --event initial-implementer --max-agent-runs 2 --writer feature-owner)" &&
    grep -Fq 'adopt agent-run initial-implementer 1/2' <<<"$monitor_out" ||
    fail "agent-run re-arm spent a duplicate slot"
monitor_out="$(monitor_agent_run --event remediation-r1 --max-agent-runs 2 --writer feature-owner)" &&
    grep -Fq 'reserved agent-run remediation-r1 2/2' <<<"$monitor_out" ||
    fail "remediation agent run was not reserved"
jq -e '.agent_run_budget.max_agent_runs == 2 and
    (.agent_run_budget.reservations | length) == 2' "$state" >/dev/null ||
    fail "agent-run accounting was not persisted"
set +e
monitor_agent_run --event remediation-r2 --max-agent-runs 2 --writer feature-owner \
    >"$tmp/exhausted-agent-run.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "agent run beyond max_agent_runs was accepted"
grep -Fq 'agent-run budget exhausted (2/2)' "$tmp/exhausted-agent-run.out" ||
    fail "agent-run budget exhaustion was not reported"
set +e
monitor_agent_run --event changed-budget --max-agent-runs 3 --writer feature-owner \
    >"$tmp/changed-agent-budget.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "run-pinned agent budget was changed"
grep -Fq 'max agent runs changed (recorded 2, supplied 3)' "$tmp/changed-agent-budget.out" ||
    fail "agent-run budget mutation was not reported"
set +e
monitor_agent_run --event lane-dispatch --max-agent-runs 2 --writer lane \
    >"$tmp/lane-agent-run.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "lane could reserve an agent run as feature owner"
grep -Fq 'only the feature-branch owner may reserve an agent run' "$tmp/lane-agent-run.out" ||
    fail "agent-run single-writer rejection was not reported"

monitor_reserve --state "$state" --event absent-write --action push \
    --expected-head "$head" --writer feature-owner >/dev/null
jq -n --arg event absent-write --arg head "$head" \
    '{status: "absent", event: $event, action: "push", head: $head}' >"$tmp/absent.json"
monitor_out="$(monitor_reconcile --state "$state" --event absent-write --observed "$tmp/absent.json")" &&
    grep -Fq 'retry absent-write' <<<"$monitor_out" || fail "absent action was not marked retryable"
jq -e '.cursor == "comment-retry" and
    ([.actions[] | select(.event == "absent-write" and .state == "reserved")] | length) == 1' \
    "$state" >/dev/null ||
    fail "absent action advanced the cursor"

jq -n --arg event absent-write --arg head "$head" \
    '{status: "indeterminate", event: $event, action: "push", head: $head}' >"$tmp/indeterminate.json"
set +e
monitor_reconcile --state "$state" --event absent-write --observed "$tmp/indeterminate.json" \
    >"$tmp/indeterminate.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "indeterminate postcondition was accepted"
grep -Fq 'postcondition is indeterminate' "$tmp/indeterminate.out" ||
    fail "indeterminate refusal was not reported"

set +e
monitor_reserve --state "$state" --event lane-push --action push \
    --expected-head "$head" --writer lane >"$tmp/lane-push.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "parallel lane could reserve a feature-branch push"
grep -Fq 'only the feature-branch owner' "$tmp/lane-push.out" ||
    fail "single-writer rejection was not reported"

echo "==> monitor rejects out-of-order and stale reconciliation"
ordered_run_id="ordered-run"
ordered_branch="feat/ordered-run"
ordered_active_state="$("$monitor" active-path --branch "$ordered_branch" --repo-root "$trust_repo")"
admit_monitor_fixture "$ordered_run_id"
ordered_generation="$("$monitor" activate --active-state "$ordered_active_state" \
    --run-id "$ordered_run_id" --branch "$ordered_branch" --expected-predecessor absent --expected-generation 0 \
    --registry-revision "$registry_revision" --writer feature-owner --repo-root "$trust_repo")"
ordered_state="$("$monitor" state-path --run-id "$ordered_run_id" --repo-root "$trust_repo")"
ordered_args=(--active-state "$ordered_active_state" --run-id "$ordered_run_id"
    --branch "$ordered_branch" --generation "$ordered_generation" --repo-root "$trust_repo")
"$monitor" reserve "${ordered_args[@]}" --state "$ordered_state" --event e1 --action assembly \
    --expected-head "$head" --writer feature-owner --assembly-plan "$tmp/assembly-plan.json" >/dev/null
"$monitor" reserve "${ordered_args[@]}" --state "$ordered_state" --event e2 --action assembly \
    --expected-head "$head" --writer feature-owner --assembly-plan "$tmp/assembly-plan.json" >/dev/null
jq -n --arg head "$head" \
    '{status: "absent", event: "e2", action: "assembly", head: $head}' >"$tmp/e2-absent.json"
set +e
"$monitor" reconcile "${ordered_args[@]}" --state "$ordered_state" --event e2 \
    --observed "$tmp/e2-absent.json" >"$tmp/e2-absent.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "out-of-order absent action was authorized for retry"
grep -Fq 'out of reservation order' "$tmp/e2-absent.out" ||
    fail "out-of-order retry refusal was not reported"
jq -n --arg head "$head" '{status: "landed", event: "e2", action: "assembly", head: $head,
    integrated_lanes: ["lane-a"], discarded_lanes: []}' >"$tmp/e2.json"
set +e
"$monitor" reconcile "${ordered_args[@]}" --state "$ordered_state" --event e2 \
    --observed "$tmp/e2.json" >"$tmp/e2.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "out-of-order action advanced the monitor cursor"
grep -Fq 'out of reservation order' "$tmp/e2.out" || fail "out-of-order refusal was not reported"
jq -n --arg head "$head" '{status: "landed", event: "e1", action: "assembly", head: $head,
    integrated_lanes: ["lane-a"], discarded_lanes: []}' >"$tmp/e1.json"
"$monitor" reconcile "${ordered_args[@]}" --state "$ordered_state" --event e1 \
    --observed "$tmp/e1.json" >/dev/null
jq -n --arg head "$head" '{status: "landed", event: "e2", action: "assembly", head: $head,
    integrated_lanes: ["lane-b"], discarded_lanes: []}' >"$tmp/e2-wrong-plan.json"
set +e
"$monitor" reconcile "${ordered_args[@]}" --state "$ordered_state" --event e2 \
    --observed "$tmp/e2-wrong-plan.json" >"$tmp/e2-wrong-plan.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "assembly reconciliation accepted a different lane selection"
grep -Fq 'assembled lane selection does not match reservation' "$tmp/e2-wrong-plan.out" ||
    fail "assembly-plan mismatch was not reported"
"$monitor" reconcile "${ordered_args[@]}" --state "$ordered_state" --event e2 \
    --observed "$tmp/e2.json" >/dev/null
jq -n --arg head "$head" \
    '{status: "absent", event: "e2", action: "assembly", head: $head}' >"$tmp/stale.json"
monitor_out="$("$monitor" reconcile "${ordered_args[@]}" --state "$ordered_state" --event e2 --observed "$tmp/stale.json")" &&
    grep -Fq 'adopt e2' <<<"$monitor_out" || fail "adopted action was retryable"

echo "==> monitor serializes concurrent reservations"
concurrent_run_id="concurrent-run"
concurrent_branch="feat/concurrent-run"
concurrent_active_state="$("$monitor" active-path --branch "$concurrent_branch" --repo-root "$trust_repo")"
admit_monitor_fixture "$concurrent_run_id"
concurrent_generation="$("$monitor" activate --active-state "$concurrent_active_state" \
    --run-id "$concurrent_run_id" --branch "$concurrent_branch" --expected-predecessor absent --expected-generation 0 \
    --registry-revision "$registry_revision" --writer feature-owner --repo-root "$trust_repo")"
concurrent_state="$("$monitor" state-path --run-id "$concurrent_run_id" --repo-root "$trust_repo")"
concurrent_args=(--active-state "$concurrent_active_state" --run-id "$concurrent_run_id"
    --branch "$concurrent_branch" --generation "$concurrent_generation" --repo-root "$trust_repo")
for number in $(seq 1 20); do
    "$monitor" reserve "${concurrent_args[@]}" --state "$concurrent_state" \
        --event "concurrent-$number" --action assembly \
        --expected-head "$head" --writer feature-owner \
        --assembly-plan "$tmp/assembly-plan.json" >"$tmp/concurrent-$number.out" &
done
wait
jq -e '[.actions[] | select(.state == "reserved")] | length == 20' "$concurrent_state" >/dev/null ||
    fail "concurrent reservations lost monitor state"
[ ! -e "${concurrent_active_state}.lock" ] || fail "monitor left its portable lock behind"

echo "==> one run id cannot bind two branch-specific active pointers"
other_branch="feat/other-fixture-run"
other_active_state="$("$monitor" active-path --branch "$other_branch" --repo-root "$trust_repo")"
set +e
"$monitor" activate --active-state "$other_active_state" --run-id fixture-run \
    --branch "$other_branch" --expected-predecessor absent --expected-generation 0 --registry-revision "$registry_revision" \
    --writer feature-owner --repo-root "$trust_repo" >"$tmp/other-branch.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "one run id was activated for two branches"
grep -Fq 'already bound to a different branch' "$tmp/other-branch.out" ||
    fail "cross-branch run binding refusal was not reported"

echo "==> monitor rejects a superseded run at the same head"
admit_monitor_fixture replacement-run
replacement_generation="$("$monitor" activate --active-state "$active_state" --run-id replacement-run \
    --branch "$branch" --expected-predecessor fixture-run --expected-generation "$generation" \
    --registry-revision "$registry_revision" \
    --writer feature-owner --repo-root "$trust_repo")"
[ "$replacement_generation" -eq $((generation + 1)) ] || fail "replacement run did not advance generation"
set +e
monitor_reserve --state "$state" --event stale-run --action push \
    --expected-head "$head" --writer feature-owner >"$tmp/stale-run.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || fail "superseded run reserved a write at the same head"
grep -Fq 'no longer active for this branch generation' "$tmp/stale-run.out" ||
    fail "stale-generation rejection was not reported"

echo "==> a --closure reader predating per-run selection is refused, not silently obeyed"
# The merge-base reader is deliberately the one that decides a self-modifying
# change. One written before --add-finder/--select-finder existed IGNORES
# them: the run would resolve to the configured finders alone, exit 0 and
# disclose nothing — an explicitly requested review slot silently gone, which
# is the one outcome per-run selection may never produce.
closure_dir="$tmp/stale-closure"
mkdir -p "$closure_dir/ai/skills/universal/dev-flow-support/assets"
cat >"$closure_dir/ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs" <<'STALE'
// A reader from before #796: it knows --policy and --registry and nothing
// about per-run finder selection.
console.log(JSON.stringify({ resolved: "by the stale merge-base reader" }))
process.exitCode = 0
STALE
set +e
node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --closure "$closure_dir" \
    --policy .devflow.toml --registry agent-registry.json \
    --add-finder review:copilot-verification --json >"$tmp/closure.out" 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || fail "a closure reader that cannot honour --add-finder resolved anyway: $(cat "$tmp/closure.out")"
grep -Fq 'predates --add-finder/--select-finder' "$tmp/closure.out" ||
    fail "the stale-closure refusal did not name its reason: $(cat "$tmp/closure.out")"
grep -Fq 'by the stale merge-base reader' "$tmp/closure.out" &&
    fail "the stale closure reader was executed despite lacking the flags"

echo "==> a --closure reader that does support selection is still delegated to"
current_closure="$tmp/current-closure"
mkdir -p "$current_closure/ai/skills/universal/dev-flow-support/assets"
cp ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs "$current_closure/ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs"
set +e
node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --closure "$current_closure" \
    --policy .devflow.toml --registry agent-registry.json \
    --add-finder review:copilot-verification --json >"$tmp/closure-ok.out" 2>&1
set -e
grep -Fq 'predates --add-finder/--select-finder' "$tmp/closure-ok.out" &&
    fail "a current closure reader was wrongly refused: $(cat "$tmp/closure-ok.out")"

# harmon-devkit#974: a merge base predating the relocation carries the reader at
# `scripts/devflow-policy.mjs`, and the --closure probe must still find it —
# otherwise every in-flight branch's self-modification check turns into a hard
# refusal the moment this change lands. Proved by delegating to a legacy-layout
# closure and observing its OWN output, which the branch copy cannot produce.
legacy_closure="$tmp/legacy-closure"
mkdir -p "$legacy_closure/scripts"
cat >"$legacy_closure/scripts/devflow-policy.mjs" <<'LEGACY'
// A pre-#974 merge-base reader, at the layout that release still shipped.
// It knows --add-finder/--select-finder, so the staleness guard passes and
// delegation is allowed to proceed to this file.
console.log(JSON.stringify({ resolved: "by the legacy-layout merge-base reader" }))
process.exitCode = 0
LEGACY
set +e
node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --closure "$legacy_closure" \
    --policy .devflow.toml --registry agent-registry.json \
    --add-finder review:copilot-verification --json >"$tmp/legacy-closure.out" 2>&1
set -e
grep -Fq 'by the legacy-layout merge-base reader' "$tmp/legacy-closure.out" ||
    fail "a pre-#974 scripts/ closure layout was not found by the --closure probe: $(cat "$tmp/legacy-closure.out")"

# ...and a closure carrying no reader at any probed layout is still refused
# outright, never resolved from the branch's own copy.
empty_closure="$tmp/empty-closure"
mkdir -p "$empty_closure"
set +e
node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --closure "$empty_closure" \
    --policy .devflow.toml --registry agent-registry.json --json >"$tmp/empty-closure.out" 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || fail "a closure with no reader at any layout resolved anyway: $(cat "$tmp/empty-closure.out")"
grep -Fq 'probed' "$tmp/empty-closure.out" ||
    fail "the empty-closure refusal did not name the layouts it probed: $(cat "$tmp/empty-closure.out")"

echo "==> the EXIT reader also refuses a closure reader predating finder selection"
# The sibling of the devflow-policy.mjs guard above. Fixing only the policy
# reader left this path unguarded, and it sits on the same trust boundary: a
# merge-base exit reader that ignores the flags computes an exit over a
# narrower set of slots and says nothing about it.
stale_exit="$tmp/stale-exit-closure"
mkdir -p "$stale_exit/ai/skills/universal/dev-flow-support/assets"
cat >"$stale_exit/ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs" <<'STALE'
// An exit reader from before #796.
process.exitCode = 0
STALE
set +e
node ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs --closure "$stale_exit" --run "$tmp" --stage review \
    --policy .devflow.toml --add-finder review:copilot-verification >"$tmp/exit-closure.out" 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || fail "the exit reader delegated to a closure that cannot honour --add-finder: $(cat "$tmp/exit-closure.out")"
grep -Fq 'predates --add-finder/--select-finder' "$tmp/exit-closure.out" ||
    fail "the exit reader's stale-closure refusal did not name its reason: $(cat "$tmp/exit-closure.out")"

echo "==> the equals form of a finder flag is parsed, not silently dropped"
# `--add-finder=x` is the conventional spelling and must mean what
# `--add-finder x` means. It used to fall through to generic parsing, leaving
# the run with the configured finders alone and no disclosure — while the
# closure guard already treated the same spelling as a selection request.
set +e
node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --closure "$closure_dir" \
    --policy .devflow.toml --registry agent-registry.json \
    --add-finder=review:copilot-verification >"$tmp/eq-form.out" 2>&1
set -e
grep -Fq 'predates --add-finder/--select-finder' "$tmp/eq-form.out" ||
    fail "the equals-form flag was not recognized as a selection request: $(cat "$tmp/eq-form.out")"

echo "review skill fixtures OK"
