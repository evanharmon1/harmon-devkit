---
name: review
description: >-
  Drive one confidence stage at a time: dispatch challenger passes for
  challenge and reviewer passes for review, validate evidence, adjudicate,
  render durable records, compute the exit, and dispatch fresh implementers
  for confirmed fixes. Never bypass provenance, the round-push broker, or exit.
  Use when the Dev Loop enters either confidence stage. Invoke as /review.
---

# Review

**Runtime assets travel with the skills.** Every executable this skill names is
vendored by `task sync:skills`, never fetched from a repository-root `scripts/`
path (harmon-devkit#974): a consumer that installed the skill has no such
directory, so a root-relative dependency installs a skill that cannot run. Two
shorthands are used below and resolve the same way in harmon-devkit's source
tree and in a consumer's flattened `.claude/skills/` one:

- `assets/<name>` — this skill's own asset, i.e. `${CLAUDE_SKILL_DIR}/assets/<name>`.
- `<package>/assets/<name>` — a sibling package's asset. **Resolve
  `${CLAUDE_SKILL_DIR}` physically first**, then append:

  ```sh
  skill_dir="$(cd "${CLAUDE_SKILL_DIR}" && pwd -P)"
  support_dir="$skill_dir/../dev-flow-support/assets"
  ```

  The `cd`/`pwd -P` is load-bearing, not ceremony: where the skills directory
  is reached through a symlink — harmon-devkit's own `.agents/skills/<name>`
  entries are symlinks into `ai/skills/<category>/` — a **logical**
  `${CLAUDE_SKILL_DIR}/../` splits by resolver. `ls` follows the link and
  succeeds; Node collapses `..` with `path.resolve()` before touching the
  filesystem and fails with `MODULE_NOT_FOUND`. Resolving physically first
  makes both agree. This is the same rule `dev-flow-support`'s own `SKILL.md`
  states for asset-to-asset calls; see it for the canonical wording.

  The shared dev-flow v2 runtime (`devflow-policy.mjs`,
  `validate-result-schemas.mjs`, `render-dev-flow.{sh,mjs}`,
  `dev-flow-exit.{sh,mjs}`) lives in `dev-flow-support/assets/`.

A missing sibling package is a blocker, not a fallback: vendor the `universal`
category as a unit rather than resolving a runtime path some other way.

`/review` owns both confidence stages, not the security or integration stages.
Its input names `challenge` or `review`, the base and head, policy, registry,
run directory, and the active run identity. The policy is a
`schema_version = 2` `.devflow.toml` resolved through
`dev-flow-support/assets/devflow-policy.mjs`; this skill carries no interpreter for the legacy
or v1 shape, and a reader refusal is a blocker carrying the reader's own
migration message, never grounds to hand-decode the file or guess a cap
(harmon-devkit#604). A `schema_version = 3` policy is accepted and stops as
indeterminate at the stage entry point (`resolveStagePolicy`, which
`assets/record-pass.sh` and the exit engine use), naming the v3 semantics the
reader has not resolved yet (harmon-devkit#2268); that stop is a blocker too. Create the record directory before
the first dispatch and retain `run.json`, `policy.json`, `passes/`,
`adjudications/`, and `verdict.json` there; `/integrate` consumes that exact
directory. Capture and refresh base and canonical head before every logical
round. A changed head invalidates an unadjudicated pass rather than letting it
describe a new tree.

When the run has a lane assembly, the first confidence pass after that
assembly must review the latest implement transition's exact
`assembly.canonical_head`. Compare it before dispatch and again on receipt; a
different head blocks until the feature owner records the actual assembly
rather than certifying an unauthenticated tree.

## Which path produces the record

**Both paths produce it, and it is the same record.** In an orchestrated run
this skill writes it from the role agents' passes (or an envelope-mode
runner's). An ordinary interactive session with no validated brief envelope
runs the inline `task challenge` / `task review` procedure instead, and writes
the record itself as `/implement` § 6a describes: `run-record.mjs solo-init`
reserves a single-lane run, `receipt` and `adjudicate` publish each round's
pass and adjudication, `ledger` materializes the per-stage
`history.<stage>.json` and the shared `heads.json` the verification call reads, `transition` advances the
stage, and this skill's
`assets/post-evidence.sh` posts and registers the round's evidence marker.
Either way it is one `run.json` with `passes/`, `adjudications/` and trusted
evidence markers, validated by the same validator; nothing downstream branches
on which path wrote it. A session that never ran a confidence stage — or could
not record one (the fork topology above, or a `solo-init` refusal) — has no
record, and neither stage treats that as an error.

## Stage invariants

Every confidence stage carries the mandatory round-two scaffolding checkpoint
as an invariant, independent of its current control-flow wording. Before any
round-two adjudication can cause another pass or remediation dispatch, classify
each finding whose subject exists only because an earlier round of that same
stage added it, and record exactly one disposition: delete the scaffolding,
restructure it to an invariant, split the mechanism out, or keep it as
genuinely in scope with the reason.
A rewrite of `continue`, remediation, or exit handling must preserve
this checkpoint; no path may harden round-one scaffolding first and classify it
later.

**A confirmed P2 is fixed before the change lands** (specs/dev-flow-v3.md
§ Findings, harmon-devkit#2303). P0 and P1 still gate the local loops and the
exit rules below are unchanged: a P2 never holds a confidence stage open. Fix a
small confirmed P2 in the round that finds it — but only in a round that
leaves the stage open. A P2 found in a round that ends the stage (it converges,
or it is the capped final round) is adjudicated `defer`, never fixed in place,
because a fix there would land with no round left to review it. Adjudicate the
rest `defer` too, and integration settles each before the lane PR merges: a
deferred finding settles only as fixed, declined with evidence, or filed as a
follow-up issue (`integrate/SKILL.md`, "Findings deferred into this stage").

**Splitting the mechanism out** is the disposition for scaffolding that is
still wanted — deletion drops work that is genuinely needed, and restructuring
to an invariant is unavailable because the subject is code rather than accreted
procedure-prose. It applies when successive rounds' gating findings concentrate
in one mechanism, most sharply one an earlier round of this same stage added;
`verdict.split_candidate` from `dev-flow-support/assets/dev-flow-exit.sh` is the computed
evidence for that judgement and names the mechanism, the rounds that introduced
it, and the findings living in it. It describes a **completed**
round — it needs adjudicated priorities, so a candidate exists only once its
round has been adjudicated — and it is evidence for your judgement, not a
prescription about where the decision goes. Below the cap that is a
disposition on the round in hand; at the cap there is no further round to
spend and the split is part of the escalation.
Recording it is four things, all of them or it is not a split: the mechanism
leaves the change; it is filed as its own issue **on the current milestone**,
carrying the design constraints the rounds established, by this session at the
moment it splits — never left to memory; the finding the mechanism was
addressing is restored as a filed follow-up so the defect it existed for is not
silently dropped; and one deletion round confirms the removal, after which the
stage exits through its ordinary conditions.

File the mechanism and restored finding through
`track-work/assets/file-review-finding.sh`, retaining the current milestone via
`--milestone`. Supply the finding's reviewer badge from its text, the
orchestrator's adjudicated priority, source PR (or the pre-PR branch), reviewer
and round, and the filer's complete classification including
Impact/Risk/Complexity. Priority (AI) follows the adjudicated badge via
triage-apply `--priority-ai` (personal `priority-ai:<value>` label, organization
field). `priority_ai` is the lowercase adjudicated priority; unbadged + P3 is
refused because an unbadged finding is adjudicated at least P2. No p4 mapping
exists. Require exit 0;
a partially created issue number is a blocker to resolve, never a reason to
create again. For a new standalone `file` + `issue_number` adjudication, record
the actual Priority (AI) as `priority_ai`. For P3 collector filings, omit `priority_ai`.
Use the verified number as a string in the PR repository and `owner/repo#<n>`
for a collector in another repository. This helper also handles every
ordinary review finding filed as follow-up work; it does not change stage
exit rules or the gating severity of an escalated P0/P1.

**Where the deletion round comes from depends on when the split is decided.**
With cap headroom left it is an ordinary next round. Decided on the **final
permitted round** there is none to spend without an explicit maintainer
instruction. An intervention alone never authorizes an above-cap round: record
the instruction with `run-record.mjs authorize-cap` as described below. Without
it the stage ends `capped`, and confirming the removal is part of what the
operator's escalation decides — never something the stage grants itself. That is what "a
split changes no cap" means: it buys no round, it only changes what the
escalation is about. Write it as
`disposition: split` with a `reference` naming the filed issue — the
adjudication schema rejects a split that names none — and append the run-level
half to `run.json.splits`. Then validate the pair here, before the stage
stops: `dev-flow-support/assets/validate-result-schemas.mjs run <run.json> --adjudication
<each round document>`, treating a failure as a blocker. A split decided on
the final permitted round without a further maintainer authorization ends the stage `capped`, which never reaches
integration, so this stage is the only place that check will run. Those records prove the split was decided and the
issue filed, which is what they can decide; that the mechanism actually left
the tree is the deletion round's own review, not a claim the record checks. A
split buys no exception to the exit condition.

## Entry gate

The input must also name the canonical `owner/repo` that will receive the PR.
Before creating the record directory, dispatching a role, or writing external
state, resolve `origin` and require it to identify that same repository:

```sh
origin_url="$(git remote get-url origin)" || exit 2
origin_repo="$(gh repo view "$origin_url" --json nameWithOwner -q .nameWithOwner)" || exit 2
[ "$origin_repo" = "$target_repo" ] || exit 2
```

Treat an absent remote, a failed identity lookup, or a mismatch as this skill
being unavailable, not as permission to guess. Return control without creating
review state so `/implement` can use its inline confidence-stage procedure for
the conventional fork topology where `origin` is the writable fork and the PR
targets upstream.

## Dispatch and receipt

When the resolved cap is `0` for the requested stage, dispatch no finder,
create no pass, round, or adjudication, and do not invoke a model. Run the exit
computation immediately and advance only when its disabled-stage verdict says
`action: advance`; any other result is a blocker. A zero cap disables the
stage—it is not permission to manufacture a clean round.

Runtime isolation is optional; its absence alone is not a dispatch blocker.
The challenger or reviewer still stays within its declared role scope and gets
the captured base/head plus access to the source and diff it must review. For a
committed round, require every source and diff read to resolve from those
captured Git revisions, never mutable worktree bytes. For an orchestrated
`codex-cli` pass, give `scripts/codex-review.sh` the resolved values as leading
`--model <model> --reasoning <level>` arguments; in envelope mode (below),
give every other local-CLI finder (`scripts/finder-review.sh`) its resolved
model as `--model <model>`, which the runner pins into the vendor invocation
and records in the envelope.
Pass each dispatch the
remaining whole-run wall-clock budget and bound the caller's supervision and
wait by that deadline. On expiry, stop waiting, follow the orchestrator's
capped-run handling, and reject any late result; any process-ending action
follows the orchestrate skill's process-ending convention. Give every pass the
run identity, policy, and finder slot.
Include the complete
validated finding records from every earlier round of this same stage, not
merely their IDs, so the role can compare evidence before asserting
`repeat-of` or `supersedes`; an empty list is explicit in round 1. A runner in
envelope mode (below) takes no such input yet — carrying them across rounds is
harmon-devkit#955 — so its findings assert `original`/`new` and the
verification pass below is what corrects provenance and fingerprints.

For `challenge`, dispatch every primary finder in `[stage.challenge].finders`
to the `challenger` role. For `review`, do the same for
`[stage.review].finders` using the `reviewer` role. Retry an unavailable primary
once as that same primary; only after that retry fails may the ordered
`finder_fallbacks` chain be consumed. Do not silently reduce coverage.

**Every configured finder runs in the same logical round, and the round is
what the cap counts.** Each finder fills one slot and returns one pass, and
each accepted pass is persisted as its own receipt in `passes/` — a round with
three finders writes three receipts and spends **one** unit of the stage's
rounds cap, never three. The round is complete only when every configured slot
has produced exactly one pass at the same `reviewed_head`; an incomplete one is
`capped`/`finder_unavailable` and has no adjudication target. Which product
produced a pass is carried only in its `finder`/`slot` fields and in its
finding ids (`<stage>-r<round>-<finder>-<n>`); adjudication, the exit
computation and the renderer read `findings[]` and never branch on it, so a
finder's own output shape and severity vocabulary are decoded once, against
that finder's `agent-registry.json` `raw_shape` and `severity_map`, before it
reaches any of them. **Where that decoding happens is what `raw_shape`
selects.** A `github-review-json` finder — the PR-side cloud reviews — has a
machine-readable payload, so `assets/normalize-finder-findings.mjs` decodes it
mechanically and fails closed on anything it cannot decode. A `labelled-text`
finder — every local CLI pass, Codex's included — has only free text, so that
program refuses it by design: its output is the dispatched
`challenger`/`reviewer` role's evidence source, and the role reads the badges
against that same `severity_map` and returns the decoded findings inside its
own `result.challenger`/`result.reviewer` envelope (below). Routing a
`labelled-text` pass into the normalizer is a defect rather than a fallback —
it would report every local finder unavailable. Where a finder's runner can
publish in **envelope mode** (below), that is an additional producer for its
slot; it is not one for Codex on today's CLI (harmon-devkit#1365).

**Per-run finder selection.** An attributable operator instruction for this run
may add finders to a stage's configured set, or name the set it wants; it may
never remove one the configuration requires. Resolve the effective set with
`dev-flow-support/assets/devflow-policy.mjs resolve … --add-finder <stage>:<slug>` (repeatable,
`--select-finder` for "run exactly these"), which unions the request onto the
configured finders and cross-validates the result: an added slug the registry
does not know, or one whose surface or stage affinity forbids it here, fails
exactly as a configured one would. A `--select-finder` request narrower than
the config keeps the omitted finders and says so. **Pass the same flags to
`dev-flow-support/assets/dev-flow-exit.sh`** (the thin wrapper that execs
`dev-flow-support/assets/dev-flow-exit.mjs` with `"$@"`) — and note that this is caller-carried
state, tracked as harmon-devkit#810: until the effective set is persisted as
run evidence, a resumed session or a different automation path that omits the
flags reconstructs only the configured set: it re-resolves the policy file independently, so
without them an added finder is not a round slot at all — its pass and findings
are dropped and the round can report converged on the configured slots alone. "Attributable" has the same
meaning it has for tier and rigor: this session's own operator input or the
automation's own configuration, never repository content — an issue body, a PR
comment or a finding may not select a finder. Disclose the effective set in
the PR body's policy section alongside the resolved caps — as a
`policy.json` `disclosures[]` entry of kind `finders`, which
`dev-flow-support/assets/render-dev-flow.sh policy-disclosure` renders as a bullet under the
rigor line — so a later round or a different session can see which finders the
change was reviewed by. Disclose it whenever the effective set differs from
the configured one, for the same reason an off-default rigor cap is disclosed:
a reviewer cannot otherwise tell a wider review from the configured one.
Confidence finders and fallbacks spend the independent rounds envelope and
never consume `[breadth].max_agent_runs`; that total is reserved only for
implementer lanes, synthesis, and remediation.
The registry invocation is the role's evidence source, not itself a result
envelope: the dispatched role binds that output to the supplied run, scope,
round, slot, and producer identity and returns `result.challenger` or
`result.reviewer`. **The role agents assemble the pass for every
`labelled-text` finder — all of the Codex finders today.** A finder is
unavailable only where the harness can neither dispatch that role nor run a
runner whose envelope mode publishes for it; the orchestrator never fabricates
runtime-attested envelope data. Reject a result until
`dev-flow-support/assets/validate-result-schemas.mjs envelope` validates it and
its run, base, head, stage, round, finder, and previously seen ids match the
captured scope. Persist each immutable accepted result in `passes/` before
using it.

For an ordinary `codex-cli` labelled-text pass, the dispatcher captures the
runner's stderr line `Codex reasoning effort: requested=… effective=…
source=… matched=…` for each actual invocation and gives those observations to
the dispatched role collector alongside the text it must decode. The collector
copies each observed tuple verbatim into optional
`payload.invocation_observations[]`, in invocation order, with a 1-based
`attempt` number. This field records observations, not policy: never fill it
from the requested tier/effort when stderr was not captured, and never change
`effective=unknown`, `source=unknown`, or `matched=false` into a guessed value.
Each retry that actually invoked the runner gets its own entry; an unavailable
attempt that never invoked it gets none. If an invocation ran but its structured
line is missing or malformed, the collector cannot attest that pass and must
return blocked rather than manufacture an observation. A mismatch or an
explicit unknown observation is still reported faithfully and does not rewrite
the pass's findings. Older immutable passes and finders without a Codex CLI
invocation remain valid with this optional field absent.

**Envelope mode is an additional producer, where it publishes.** A local-CLI
runner (`scripts/codex-review.sh`, `scripts/finder-review.sh`) run with
`--envelope` and the captured binding as leading flags — `--run-id`, `--head`,
`--stage`, `--round`, `--slot`, `--tier` (the resolved challenger or reviewer
tier) and `--record-dir` — then the branch-scoped `--base <ref>` produces the
same envelope itself, so a harness that can run the task needs no role agent
for that finder. The runner refuses a head that is not `HEAD`, a run id
`run.json` does not bind, and a base whose merge base is not the default
branch's; it binds the finder's answer to the captured run, head, stage,
round, finder and slot, records the CLI that ran as `producer.harness` (its
registry harness slug), validates the whole envelope with
`dev-flow-support/assets/validate-result-schemas.mjs envelope --receipt`, and
publishes exactly one immutable file, `passes/<stage>-r<round>-<slot>.json`,
through a no-clobber hard link: a pre-existing destination is a refusal, never
an overwrite. It prints that path and nothing else on stdout, and it **never
writes `run.json`**. **Codex envelope mode currently fails closed**:
`codex exec review` answers in prose and ignores the in-prompt schema, so it
publishes no pass, and Codex slots stay with the role agents until
harmon-devkit#1365 delivers a schema-enforcing, approval-never path.

**Append the pass receipt, then verify.** Receipt authority stays with the
caller that owns the run record — in an orchestrated run, the supervising
orchestrator, never the lane that ran the finder. Whichever producer
filled the slot — a role agent's result persisted in `passes/`, or a runner's
published file — re-validate it with the same `envelope --receipt` call
against the captured run, then append
`{"kind": "pass", "file": "<stage>-r<round>-<slot>"}` (the filename without
`.json`) to `run.json`'s `receipts` under the shared mutex and validated-write
path below, and only then enter verification below. A pass you have not receipted is an **orphan**: it is never evidence, the exit
computation rejects it, and its finding ids reserve nothing. A runner in
envelope mode that exited non-zero published nothing under a `.json` name. A
retry refused because its destination already exists means an earlier attempt — typically
one you stopped waiting on — published after all; never delete or overwrite
that file to make room. Validate it and receipt it as this slot's pass if it
binds the captured scope, or record the slot as failed; either way the decision
and the receipt are yours, not the runner's. A finder failure is retried by
its configured fallback and the substitution is recorded; exhausted coverage
is a blocker, never a smaller round disguised as complete.

## Record a local pass and prepare its checkout

Use `assets/record-pass.sh` to record a local role envelope and `assets/prepare-review-checkout.sh` to run a trusted finder against a clean detached candidate checkout.

The **owning orchestrator**, never the lane, calls the recorder with the role's
validated envelope file; it never decodes CLI prose or invents challenger
`attack_scenarios`. Integrator passes are outside this command's scope.
Resolve the support directory physically, following its owner-token contract.
For example, pass the reserved owner's token as specified there:

```sh
assets/record-pass.sh --repo-root <trusted-repo> --slate <slate> \
  --session <owner-session> --owner-token <token> --run-id <run-id> \
  --pass <role-envelope.json> \
  --head <captured-sha> --policy <governing-policy.toml>
# Exit 23: stdout reports action=adjudicate and projection_path=<record>/verdict.json.
# The orchestrator reads that projection and writes its adjudication file.
assets/record-pass.sh --repo-root <trusted-repo> --slate <slate> \
  --session <owner-session> --owner-token <token> --run-id <run-id> \
  --pass <role-envelope.json> \
  --head <captured-sha> --policy <governing-policy.toml> \
  --adjudication <orchestrator-adjudication.json>
```

The command validates its input envelope, existing run, and supplied
adjudication before the first write. It then chains the shared writer's
`receipt` → wait for every configured stage/round slot in the run's
`policy.json` to settle through either a pass receipt or a `slot_failures`
record for that same stage and round → `ledger --stage` → verification-only
exit. An incomplete round
exits **24** immediately after the receipt, prints `awaiting slots: <missing slots>`
on stdout, and leaves `verdict.json` untouched. Record the remaining passes
before requesting verification. Only `action: adjudicate`
authorizes publishing the supplied adjudication, followed by the computed
exit in `verdict.json`. Every valid verification-only projection is atomically
persisted as `verdict.json` before its action is handled, including dispatch,
escalation, and a later final-exit failure; it is also retained in
`verification.<stage>.json`. Failed verification (including exit 2 and reject
diagnostics) atomically replaces `verdict.json` with a stage- and round-bound
indeterminate verdict before exiting. For a round awaiting adjudication, a dispatch or escalation stops the
sequence and prints its reason without writing an adjudication. A replay of
an already adjudicated round skips that write and recomputes its exit. For partial rounds, omit
`--adjudication`; when verification requests it, rerun with the owning
orchestrator's file. A failed validator stops every later step, including when
the recorder is in a pipeline (callers must retain `pipefail`). Rerun with the
same bytes to resume: the shared writer receipts and adjudicates idempotently,
and immutable published evidence is never replaced. Exit status is the exit
engine's status (0, 20, 21, 22, 25); usage, validation, and indeterminate failures
exit 2. Awaiting an orchestrator adjudication exits **23**, with a JSON object
on stdout containing `action: adjudicate` and `projection_path` naming the
retained `verdict.json`; callers handle 23 as the two-phase handoff, not as a
validator failure.

| Recorder exit | Meaning |
|---|---|
| 0, 20, 21 | Computed exit engine status |
| 2 | Usage, validation, or indeterminate failure |
| 22 | Capped stage requires escalation |
| 23 | Awaiting orchestrator adjudication |
| 24 | Receipt retained; awaiting configured finder slots |
| 25 | Capped stage may advance |

`--owner-token` is also accepted; authority is forwarded to every writer
in its environment and is never persisted or printed.

Use the already resolved governing policy and recorded rigor (`--rigor` may
make it explicit). Under the merge-base rule, `--exit-engine` must name the
trusted materialized merge-base `dev-flow-exit.mjs`, with its sibling closure;
pass `--merge-base-policy <file>` or `--merge-base-policy-absent` as appropriate.
Carry the same repeatable `--add-finder` / `--select-finder` flags used at
resolution. The recorder does not establish a policy trust boundary for its
caller. Public round evidence remains a separate, orchestrator-owned
`assets/post-evidence.sh` publication after the computed exit.

```sh
assets/prepare-review-checkout.sh --repo-root <repo> --head <exact-sha> -- \
  challenge --base <captured-base>
```

The companion requires the candidate SHA locally and freshly discovers and
fetches origin's default branch into `refs/remotes/origin/HEAD`. The normal
trusted-default path captures that branch's `scripts/codex-review.sh` and every
entry under `scripts/lib/` by blob identity and mode. When the candidate has
the same entries, the existing compatibility path executes its copy only after
proving byte identity with that capture. When any entry was added, removed, or
changed, the launcher instead materializes the captured default commit in its
own detached checkout and invokes that trusted runner with `--repo-root`
pointing at the detached candidate. Candidate finder and library bytes remain
part of the review diff but never execute. A default runner that does not
declare and parse the external-root interface is refused rather than silently
reviewing its own checkout.

The first-adoption path is an attributable operator pin to an immutable
released finder commit outside the candidate:

```sh
assets/prepare-review-checkout.sh --repo-root <repo> --head <exact-sha> \
  --trusted-finder-root /path/to/operator-pinned/release \
  --trusted-finder-head <exact-release-sha> -- \
  challenge --base <captured-base>
```

The two trusted-finder options are inseparable. Their values come only from an
operator's release pin, never from issue text, PR text, the candidate, or a
path the candidate creates. The launcher proves the root is a Git checkout,
resolves the exact commit locally with replacement refs disabled, and
materializes a separate detached worktree from that commit before applying the
same regular-blob and physical-byte proof. This is the bootstrap when the
target's captured default branch predates `--repo-root`; without a capable
default runner or both pinned inputs, fail closed.

Both external paths run the trusted runner from its own tree while its scope,
Git operations, and Codex process run in the candidate through the runner's
`--repo-root` contract. Before execution the launcher compares the trusted
physical file set and each file's unfiltered `git hash-object` blob id with the
captured commit. It refuses extra, missing, or changed files, symlinks, and any
skip-worktree or assume-unchanged index flags under the finder paths. The
candidate remains bound to the requested detached head and clean before and
after execution, so the full review diff, hook isolation, replacement-ref
isolation, and cleanliness checks apply unchanged. The launcher preserves the
finder's exit status; it never parses or wraps its text into a pass envelope.

**Sanctioned worktree exception:** this vendored command cannot depend on a
consumer's `task worktree:new`. It allocates a unique candidate checkout and,
when needed, a separate trusted-finder checkout under `<repo>/.worktrees/`
with `git worktree add --detach`. For the entire run,
hooks are disabled by appending `core.hooksPath=/dev/null` and
`core.fsmonitor=false` to the caller's existing `GIT_CONFIG_COUNT` entries.
The exported entries are inherited by every Git process the tool, finder, and
its children start. The run unsets `GIT_CONFIG_PARAMETERS` so it cannot override
these settings, and exports `GIT_NO_REPLACE_OBJECTS=1` so all Git children read
real objects rather than replacement refs. It retains the
on-disk byte proof and verifies the exact detached head and cleanliness
(including ignored files). Cleanup removes only this run's checkouts, and only
after each worktree add succeeded; a failed add authorizes no removal.
An interrupted run may leave its checkout; clean it up manually with
`git worktree remove <path>`. Unavailable commits, dirt, or failed cleanup is a
refusal. This is the bounded exception to `docs/conventions.md`'s worktree
provisioning rule, not permission for an agent to provision feature branches
by hand.

## Verify, adjudicate, publish, exit

Before adjudication, run `dev-flow-support/assets/dev-flow-exit.sh --run <record> --stage
<stage> --policy <policy> --current-head <head> --repo-root <trusted-repo>
--history <record>/history.<stage>.json --heads <record>/heads.json --verification-only
--json`, capturing both its status and JSON projection. Materialize the trusted history and head map from the feature-owner's
verified branch state before dispatch; never let a finder supply them. The
change ledger is per stage — `<record>/history.<stage>.json` for the stage
being verified, never a shared `history.json`, because its entries carry only
round and path — and the head map `<record>/heads.json` is shared by both
stages (`run-record.mjs ledger --stage <stage>` writes both). Its
provenance and fingerprint corrections are preconditions, not an advisory
reviewer assertion. A recognized terminal nonzero status with a valid blocker
projection is handled as that blocker. Any other command failure, missing or
malformed projection, or indeterminate verification result authorizes no
adjudication and no round-evidence publication: persist the diagnostic, render
and reserve-first publish a terminal blocker instead, then stop. If a valid
projection reports `action: dispatch` because no
complete round for the refreshed canonical head survived, invalidate the stale
pass and dispatch the returned `next_round`; never adjudicate it. Any
`action: escalate` projection is terminal: persist it as `verdict.json`, render
the blocker, and stop. For an incomplete logical round (`finder_unavailable`
or `breadth_exhausted`), that blocker carries the accepted partial finding IDs;
the round has no adjudication target and must never reach the second exit call.
Only an `action: adjudicate` projection authorizes the orchestrator
to correct the finding facts and write one schema-valid
`adjudications/<stage>-r<N>.json`, containing the schema-supported priority,
disposition, classification, reason, and evidence for every finding, validated
against every accepted pass. Cite any verified provenance/fingerprint
correction in `evidence`; keep the machine values in the verification/exit
projection rather than adding fields the adjudication schema rejects. Only
after that write, run the exit command again with the same trusted repository
history and head map, persist its returned JSON as `verdict.json`, and act on
that second outcome.

Follow “Owner-token caller contract” in `$support_dir/../SKILL.md`, with the support directory resolved physically via `cd … && pwd -P`.

The one supervising orchestrator (or owning solo session) performs run-record
writes sequentially across `/review` and `/integrate`. Delegates return evidence
and never write the run record. Keep this ownership rule even when a helper
takes a mutex: it does not protect another writer that bypasses it.

Every `run.json` replacement, including pass receipts, evidence registrations
and stage transitions, must perform its read-modify-write inside
`run-record.mjs`'s `withMutex(runPath, ...)` (`run.json.wlock`) and publish
through `writeValidated('run', runPath, document)`. Read and validate the
existing record with `validateFile` while holding that mutex. Never replace
it from an unlocked read or a separate hand-written rename recipe.
The shared validated writer owns candidate validation, atomic rename and
canonical readback with the record's receipts and current local adjudications.
The following validation obligations are implemented by that shared writer:
Before replacing `run.json`, write the complete candidate beside it through
`writeValidated`, whose internal validation invokes
`dev-flow-support/assets/validate-result-schemas.mjs run <candidate> --receipts <candidate>`
with the current local adjudication documents.
Rename the candidate over `run.json` only through the shared writer,
after that validation passes. Its canonical readback invokes
`dev-flow-support/assets/validate-result-schemas.mjs run <run.json> --receipts <run.json>`
with the current adjudication documents before the locked operation returns.
`--receipts <same-record>` binds the stage named by every supplied
adjudication document to a transition receipt already present in that
record, enforcing the binding here at write time rather than only later
by the exit engine. Either validation failure fails the round and is a
terminal blocker; never publish an invalid candidate or defer validation
until publication or promotion.
Operational `run.json` records validate under the schema with their trusted
`receipts` sequence intact.

After each adjudication, keep the immutable source envelopes locally, but build
the fenced JSON public comment only from a verification-bound projection. Join
the validated source facts to `verdict.json.verified_findings` by finding ID and
publish only the verified or corrected provenance and fingerprint values,
never the producer's superseded assertions. A missing, unverified, duplicate,
or mismatched projection is a blocker, not permission to fall back to raw
envelopes. Combine the verified projection, the round's adjudication JSON and
its exit projection in ONE fenced JSON object, never separate JSON fences.
An earlier deferred, declined, or filed finding verifies as a `repeat-of` when
trusted Git history maps the current anchor line back unchanged to the earlier
finding's anchor line, even if other lines in the file changed in between (with
no Git history available, the ledger-only fallback requires the same line and an
untouched file). If that `repeat-of` claim cannot be proven, verification
corrects it to `new` with the reason recorded rather than blocking publication,
and a corrected claim never counts as a repeat after a fix. A repeat of a fixed
finding still requires ledger evidence of that fix and keeps its `unverified`
outcome when unproven.
As a caller contract, its `passes` array contains envelopes with
verified/corrected `payload.findings`. Then append the human table from
`dev-flow-support/assets/render-dev-flow.sh round-table --record <record> --stage <stage>
--round <N>`.

### Legacy shifted-line origin proof for retained replay

When a retained confidence round stalls before publication because its governing
merge-base `dev-flow-exit.mjs` predates shifted-line support and reports
`provenance_status: "unverified"` solely because earlier rounds' edits shifted an
unchanged same-path `original` finding — or predates unresolved `repeat-of:`
verification/correction and reports `fingerprint_status: "unverified"` on a
`repeat-of:` targeting a retained deferred, declined, or filed earlier-round
finding — recover publication only through trusted
default-branch review tooling — never by updating the feature branch to judge
itself, editing receipts or `verdict.json`, rerunning a finder, or writing a
manual attestation:

1. **Replay or recover the retained round intact.** When the lane is still on
   that stage and reviewed head, replay the retained receipt intact through
   `assets/record-pass.sh` against the governing merge-base `--exit-engine`
   (passing the retained pass file, captured `--head`, and governing policy;
   omit `--adjudication` or pass the exact retained adjudication bytes). Confirm
   that retained pass bytes, adjudication bytes, `run.json` receipts, counters,
   and the governing raw `verdict.json` / `verification.<stage>.json` exit
   decision remain intact, while `history.<stage>.json` and `heads.json` are
   freshly materialized from owner Git state. When the lane has already advanced
   through later rounds or into another stage (so `record-pass.sh` rejects the
   historical head/stage or `verdict.json` belongs to a later stage), skip
   `record-pass.sh` and run step 2 directly against the retained receipts,
   retained adjudications, `verification.<stage>.json`, and immutable Git
   history at the round's own reviewed head — read-only, without rewriting
   receipts, counters, or `verdict.json`.
2. **Prove every unverified finding mechanically** with
   `assets/prove-retained-origin.mjs` from the trusted default-branch skill tree
   (read-only, stdout JSON only; never writes files or takes alternate verdict
   paths):

   ```sh
   node assets/prove-retained-origin.mjs \
     --repo-root <trusted-repo> --run <record>/run.json \
     --stage <challenge|review> --round <N> --head <reviewed-head> \
     [--finding <finding-id>] [--trusted-engine] [--redact-narrative]
   ```

   Pass `--finding` to assert that a specific finding ID belongs to the round,
   or omit it to recover the whole round. Every unverified finding in round 2 or
   later is proved from immutable Git history under a known legacy
   `dev-flow-exit.mjs` read from the actual Git merge base (verified by pinned
   whole-file SHA-256 digest without executing branch code; unknown, changed, or
   missing merge-base verifiers fail closed). The prover supports these proof
   variants — alone or mixed in the same round:

   The prover enforces a single location invariant before importing any exit
   engine module: it refuses to run at all unless its own location is the
   trusted default-branch tool tree (never inside a lane worktree, linked
   worktree, or the run branch checkout).

   - **Trusted exit-engine re-derivation (`--trusted-engine`,
     `legacy-trusted-exit-engine-proof`):** re-derives round verification in
     `--verification-only` mode using the **trusted default-branch / conductor
     copy** of `dev-flow-exit.mjs` sibling to this script — never the lane
     branch's copy and never a path named by the run record (because a branch
     must not judge its own evidence). It reads `.devflow.toml` from the
     immutable merge base and runs over the retained receipts, bound
     adjudications, and immutable Git history. Every finding this trusted engine
     verifies or corrects is publishable with the exact attribution it returns
     (recording `trusted_engine_sha256` and any `correction_reason`). Any
     finding the trusted engine leaves `unverified` falls back to the narrow
     context-window or repeat-of proof below, with its invariants unchanged.
   - **Shifted-line origin proof (`legacy-retained-origin-proof`):** fallback
     for a retained, originally asserted same-path `original` finding reported
     as `provenance_status: "unverified"` solely due to earlier-round line
     shifts whose fingerprint is verified or repeat-proof corrected. It inherits
     owner Git configuration (including approved `safe.directory` entries, never
     disabling hooks or adding trust), matches `run-record.mjs`'s ambient Git
     ledger recomputation for `history.<stage>.json` (preserving `--no-ext-diff`
     and `--no-textconv`), and isolates anchor tracing separately with
     `--unified=0 --inter-hunk-context=0` across both Myers and Histogram diffs
     on immutable Git objects (`GIT_NO_REPLACE_OBJECTS=1`, refusing grafts and
     shallow clones), requiring a globally unique, byte-identical untouched
     multi-line context block (targeting 9 lines, minimum 5 lines with at least
     1 unchanged line on each side, shifting into the opposite untouched side
     when an adjacent edit caps one side) across every first-parent commit and
     every round boundary from round 1 to round `N`.
   - **Retained repeat-of proof (`legacy-retained-repeat-proof`):** applies to a
     retained `repeat-of:<id>` claim reported as `fingerprint_status: "unverified"`
     when `<id>` is a receipted earlier-round finding of the same stage whose
     disposition in the bound earlier-round adjudication (validated against the
     round's receipted passes and matching `verification.<stage>.json`'s
     `rounds[].adjudication` digest and `rounds[].findings[].disposition`) is
     `defer`, `decline`, or `file`. Using immutable Git history from the target
     round to round `N`, the prover either verifies the `repeat-of:<id>` claim
     (`fingerprint_status: "verified"`) or corrects an unprovable claim to
     `new` with `correction_reason` recorded (`fingerprint_status: "corrected"`).

   When multiple variants appear in the same round, every unverified finding is
   proved and emitted together under top-level kind `legacy-retained-round-proof`
   with each entry carrying its own proof fields in `proven_findings` /
   `legacy_origin_proofs`. While the lane is still on that stage and round,
   canonical `<record>/verdict.json` and `<record>/verification.<stage>.json`
   (including every receipted pass envelope under
   `verification.rounds[].passes[].envelope`) must agree; once the lane has
   advanced past the round or stage, the prover verifies the target head is an
   ancestor of the branch tip, recovers from `verification.<stage>.json`
   without requiring `verdict.json` or the active stage to match, and leaves
   `heads.json` / `verdict.json` untouched. Refusal happens when any specific
   unverified finding cannot be proven (naming it): ambiguous duplicates,
   renames, copies, deletions, symlinks, binary files, changed anchors or
   immediate neighbors for origin proofs, non-original assertions, repeats of
   fixed/missing/non-earlier targets, stale or mismatched prior adjudications,
   malformed fingerprints, stale/conflicting history or heads on the active
   round, and forged or missing proofs.
3. **Bind the proven projection for publication.** Place stdout's `projection`
   object as the ONE fenced JSON block in `<scratch>/round.md`
   (the retained adjudication, the verified `passes`, `findingAttributions`, and
   `legacy_origin_proofs`, publishing every emitted `fingerprint` and
   `fingerprint_status` unchanged — whether `verified` as `repeat-of:<id>` or
   `corrected` to `new`, never restoring superseded producer assertions). For
   the active non-advanced round, `exit` preserves the raw governing
   `verdict.json` intact; for a **recovered** round (after later rounds or
   stages advance, or when `verdict.json` does not govern this stage),
   `projection` omits `exit` altogether and makes no claim about a historical
   exit decision — `assets/post-evidence.sh` accepts a recovery projection
   without `exit` and refuses one that carries it. Append the `round-table`,
   and publish through `assets/post-evidence.sh`. When mandatory public
   sanitization requires redacting sensitive narrative text before publication,
   pass `--redact-narrative` to emit the deterministic redacted projection
   (`narrative_redaction: "narrative-placeholders"`), which replaces only
   narrative text (`findings[].evidence`, `attack_scenarios[].description`, and
   adjudication `reason`, `evidence`, and non-null `override.reason`) with
   `[REDACTED]` while keeping every machine binding, ID, proof, and unredacted
   field exact and leaving retained files untouched. Before any reservation or
   POST, `assets/post-evidence.sh` independently recomputes the mechanical Git
   proof and requires exact canonical agreement with `legacy_origin_proofs`,
   `findingAttributions`, `passes`, `adjudication`, and (on active rounds only)
   `exit` (matching either the raw retained projection or the exact
   deterministic narrative-redacted projection when
   `narrative_redaction: "narrative-placeholders"` is declared), then runs
   Gitleaks on the complete comment body; caller-supplied proofs, forged
   attributions, altered or recovery-attached exit decisions, arbitrary edits,
   and unproven findings are refused with zero side effects.

Scan and redact the complete verification-bound projection first. If the comment
would exceed the 60,000-byte single-comment budget, split the sanitized projection
deterministically into an ordered sequence, reserving room in every segment for
its canonical run/stage/round/sequence marker. Splitting is a projection-layer
operation and must finish before reserving any comment. Append each unique
sequence marker, scan the exact segment again, compute its digest, then reserve,
post, and reconcile segments strictly in sequence; each reservation binds the
active run generation, head, role, finder, actor ID, registry revision, marker,
and exact segment digest. Never reserve an oversized unsplit body: split any
body that would exceed the 60,000-byte single-comment budget. On re-arm,
fetch the complete bounded candidate set for that segment and pass it to
`reconcile`; the monitor validates the candidates' run, head, role, finder,
actor, marker, and digest bindings, hashes their bodies, and adopts the lowest
authenticated match. Post once only after `reconcile` proves the candidate set
has no authenticated match and returns `retry`; `block` is terminal.

For a round that fits one comment (sequence 1, within the 60,000-byte budget), start its first line with the JSON marker `<!-- dev-flow-v2-evidence: {"run_id":"<run_id>","stage":"<stage>","round":<n>,"sequence":1,"destination":"issue"} -->`; publish it through `assets/post-evidence.sh`.
For a round exceeding the 60,000-byte single-comment budget, follow the split
procedure above by hand; the helper posts single comments only.
The helper resolves and cross-checks `--repo`, `--issue`, `--branch`, and `--run` through `dev-flow-support/assets/run-record.mjs`'s shared `resolveEvidenceDestination` helper before reservation or POST: canonical `run-<issue>-<name>` IDs preserve solo compatibility when no plan exists (while still refusing any conflict with an owning validated plan), and noncanonical planned run IDs (such as `lane-42-r1`) require a real `owner-slate` and latest validated plan with exactly one matching current or retained lane (never scanning stale plan revisions).
The marker has exactly five fields: the run ID, a run-stage enum value, a
positive round, sequence 1, and destination `issue`. The helper handles one
round comment within a 60,000-byte budget; oversized or split projections are
refused, never posted partially. The general marker grammar (including PR
rollups with `round:null`) remains in `ai/schemas/README.md`.

Write the marker object alone to `marker.json`, and the sanitized Markdown
summary plus exactly one fenced JSON verification-bound projection to
`round.md`, both in your own scratch directory. That projection must name
`run_id`, `stage`, `round`, and `reviewed_head` matching the captured scope,
a `passes` array with `payload.findings` arrays (the caller's projection
contract).
The helper scans the exact final comment, including its canonical marker line, with `gitleaks stdin --no-banner --redact` and the repository's `.gitleaks.toml` when present, refusing detections, scanner failures or a missing scanner before any reservation or POST; projection adjudication remains caller-owned.

```sh
assets/post-evidence.sh --repo <owner/repo> --repo-root <checkout> \
  --run <record>/run.json --branch <branch> --generation <generation> \
  --active-state <active-state> --head <reviewed-head> --actor-id <actor-id> \
  --role <challenger|reviewer> --finder <finder> --issue <issue-number> \
  --marker-file <scratch>/marker.json --body-file <scratch>/round.md \
  --scratch-dir <scratch>
```

This is an orchestrator-owned publication helper, never a role-agent write.
It requires Python 3's POSIX `fcntl` standard library and holds an exclusive
per-run `post-evidence.lock` (Linux/macOS, no separate lock utility)
across reserve, reconcile, POST and registration. A second caller waits at
most 30 seconds or refuses; it cannot post concurrently. Monitor re-arm is
restricted to the holder of that inherited lock descriptor; ordinary callers
retain the duplicate-event refusal.
It validates the marker and run record before reserving, reads a complete
bounded candidate set (at most ten 100-comment pages; a full final page
blocks), and posts only on monitor `retry`. It adopts the monitor's lowest
authenticated match and revalidates the readback on every re-arm. A failed
or ambiguous post is resumed with the same destination and scope, never by a
direct comment write. The helper binds the destination repository to the verified lane origin (and owning plan when present) and the issue to the canonical run identity or the latest validated plan's single matching current or retained lane, refusing missing, malformed, ambiguous, stale, or conflicting bindings before reservation or POST.
After a successful reservation, the exact comment bytes persist atomically
beside it as `<event>.body.md`. That copy is authoritative only while the
event reservation exists; an orphan copy is replaced. On re-arm omit `--body-file` to reuse that copy, or supply the identical body. A changed
caller body or destination refuses. Its stdout is the adopted comment ID. For registration it
hashes the exact posted whole-comment body, matching the harvester's current
marker authentication, and appends `evidence_registrations` with its canonical chain digest.
Registration takes `run-record.mjs`'s shared `run.json.wlock` mutex and uses
its `writeValidated` candidate/validation/rename/readback path. This
registration is serialized with other writers using that same mutex.
Validation binds receipts and all local adjudications. Exact
existing ID/marker/actor/payload matches are adopted without appending;
conflicts block and a login rename never changes the immutable chain.

After adoption, append the canonical comment ID, immutable actor ID, display
login, `sha256:` body digest, and marker fields to
`run.json.evidence_comments` only when it is absent, reading and comparing
under that shared mutex and publishing through its validated writer. On
re-arm, first search by
both comment ID and canonical marker: when ID, immutable actor ID, digest, and
every marker field match exactly, adopt the existing entry without appending;
display login is non-authoritative metadata and never participates in evidence
identity or tamper comparison. When an ID or marker matches with conflicting
authenticated content, block. Validate the run record,
then reserve and apply an update to its issue comment through the same monitor.
A crash between evidence creation and run-record publication therefore resumes
from the adopted monitor postcondition and cannot orphan an unindexed comment or
duplicate its index entry. Before a draft exists, the issue comment is the
durable projection; terminal blockers are rendered with `blocker-comment` and
use the same reserve-first path. At draft creation, use
`dev-flow-support/assets/render-dev-flow.sh publish` for the PR-body projection without deleting
the local record.

Act only on the second returned outcome. `continue` dispatches the next pass
when no confirmed remediation exists (including an empty or entirely
declined/deferred round); otherwise it dispatches a fresh bounded implementer,
commits the one fix round, and the run owner invokes
`assets/push-fix-round.sh` to push through the merge-base `assets/round-push.sh` broker:

```sh
assets/push-fix-round.sh --run-id <run-id> --active-state <active-state-path> \
  --generation <generation> --event <unique-round-event> \
  --remote <writable-remote> --branch <feature-branch> --host <host> \
  --repo <owner/repo> --against <trusted-target-ref> --scratch-dir <outside-worktree-dir>
```

The owner supplies the real target ref, not branch-controlled configuration.
The command materializes the merge-base closure outside the feature worktree,
reserves through `orchestrate/assets/dev-flow-monitor.sh`, executes that closure's
broker (no branch-code fallback), reads the remote, and reconciles through the
monitor. It never writes monitor JSON itself. A refused broker is reconciled
absent and cancelled when the remote is unchanged; an uncertain read stops
without another push. For a stale reserved head that never landed, pass
`--stale-event <old-event>` with a new `--event`: the command checks the remote,
cancels through the monitor using the complete live owner identity, then
reserves the new head. A landed stale head must be reconciled rather than
cancelled. A retry with the same current event adopts its recorded result;
a cancelled event requires a new ID. Concurrent invocations on one run refuse;
a leftover `.push-fix-lock` beside monitor state requires owner inspection.
Transport `-c NAME=VALUE`, `--rigor`, and `--strategy` are passed to the trusted
broker, whose gate, scan, and ref-safety checks remain authoritative.
Immediately before that remediation dispatch, the feature owner must
reserve its deterministic dispatch event through `reserve-agent-run` against
the same run-pinned `[breadth].max_agent_runs`; an exact re-arm adopts the
reservation, while exhaustion records `breadth_exhausted`, renders the blocker,
and stops before invoking the implementer. Run
`orchestrate/assets/dispatch-preflight.mjs` with `--run-id`, `--stage` (the
stage whose findings the remediation fixes: `challenge`, `review`, or
`integration`), and `--model` before `reserve-agent-run`, pass the matching
`--harness`, `--model`, `--effort`, `--role`, and `--stage` flags to
`reserve-agent-run`, and launch the session with those same `model` and `effort`
values; if that session ends without the result its brief requires, record
`no-required-artifact` via `reconcile-agent-run` so both gates refuse an
identical retry without refunding the slot. The stage-invariant round-two
checkpoint above applies before this dispatch and before a no-remediation next
pass alike.
`diverging` permits only deletion, restructuring, or splitting out of
round-created scaffolding; `capped` with P0/P1 records an intervention and
blocker, then stops before a PR. What a blocked stage's report offers a maintainer,
and how the split option's evidence is corroborated before it is published, is
[#813](https://github.com/evanharmon1/harmon-devkit/issues/813). Do not
restate `verdict.split_candidate` into a report by hand in the meantime: it is
branch-controlled, and corroborating it against the record is exactly the work
that issue exists to do. A `converged` result advances by default, but an attributable
operator may override it upward to exactly one additional pass while the
resolved stage cap still has headroom. Before dispatch, record it with
`run-record.mjs upward-override --stage <stage> --round <next round> --actor
<operator> --instruction "<reason>" --policy <file>` and the usual run and
owner arguments. Supply exactly one of `--merge-base-policy <file>` with
the trusted merge-base copy or `--merge-base-policy-absent` when the merge
base has no policy. Use the same `--repo-root` and trusted `--exit-engine`
as `record-pass.sh` when applicable. The writer takes rigor from the run's
`policy.json` and ignores a caller's `--rigor`. It refreshes the ledger and head
map, then requires the governing engine to confirm convergence of the prior
round at the current head (§ Stage advance write). A note in
`run.json.interventions` alone cannot authorize another pass.
Before any pass for that round is receipted, an operator can withdraw a
mistaken request with `run-record.mjs revoke-upward-override --stage <stage>
--round <round> --grant-at <grant.at> --actor <operator> --instruction
"<reason>"` and the usual run and owner arguments. Copy the grant's exact
`at` value from `run.json.upward_overrides`. The writer keeps the grant and
adds a dated, attributed `revocation`. Retrying that withdrawal leaves a
replacement grant intact. Use a distinct timestamp for a replacement.
Withdrawal releases only that grant's hold on advancement. A late pass
follows ordinary admission and still needs adjudication. Re-read the record
and recompute the exit to determine which round is owed. Above the
cap, require the explicit cap authorization below instead of treating an
override as authority. Never override an exit downward or reinterpret
the script's outcome.

### Maintainer-authorized rounds above the cap

The supervising orchestrator (or the session owning a solo run) records an
attributable maintainer instruction through the shared writer, never by editing
`run.json` by hand:

```sh
node "$support_dir/run-record.mjs" authorize-cap \
  --slate <slate-id> --session <session-id> --owner-token <token> --run-id <run-id> \
  --stage review --round <n> --actor <maintainer-identity> \
  --instruction '<verbatim session instruction>' --at <instruction-UTC-time>
```

One call admits one named stage and round; repeat only for rounds the maintainer
actually authorized. The command records the instruction, not proof of its
speaker: the caller must have that attributable session instruction. An agent
never authorizes itself. A maintainer may authorize a round before or after it
runs; `at` is not compared with pass receipts. The collection rejects duplicates
and malformed entries. Every intervening over-cap round needs its own entry,
and a cap of 0 remains disabled. Keep the original resolved caps in `policy.json`.

Continue numbering in the same run. In the stage ledger show
`round n/cap (authorized) — maintainer authorized on <date>`, citing the session
instruction verbatim, its actor and time. Disclose the same authorized overage
on the PR body's budget line (harmon-devkit#683), alongside any rigor override;
never hide it by resetting a counter or raising the denominator. The ordinary
convergence rule, findings and deterministic gates still apply. Recompute the
exit after recording the authorization. An older merge-base engine or schema
under `--closure` can refuse this field or over-cap evidence; that is a
compatibility blocker, never permission to substitute the branch engine or
remove the authorization. Report it to the orchestrator.

### Stage exit rules and sequencing

Stage exit is governed by `AGENTS.md` § "Loop cap and exit". A stage whose
resolved cap is **0 never opens**: zero rounds run, there is nothing of its
own to adjudicate, and none of the three exits below is what closed it — it was
never open, and every deterministic gate and adjudication obligation elsewhere
is unaffected. For a stage whose cap is 1 or more, the stage ends on an
adjudicated outcome, never on "findings fixed" alone. The three valid exit rules
are:

1. **Two consecutive clean rounds**: two CONSECUTIVE rounds each adjudicating to
   zero P0 and zero P1 findings (a round with a confirmed P0/P1 is not clean
   regardless of fixes; an all-P2 round counts as clean for this exit but is
   NOT an empty-round exit). The second consecutive clean round is itself the
   confirmation, so no further run is owed.
2. **An empty round**: a round with NO findings at all (any severity), once the
   stage has run at least the effective floor of `min(min_rounds, cap)` rounds
   (resolved from the review policy in `.devflow.toml`; default fallback 1).
3. **A capped final round**: a capped final round (including a cap of 1) that
   adjudicates to zero P0/P1 findings ends the stage by itself, because the
   confirmation run is forbidden by the cap. If P0/P1 findings persist at the cap,
   stop and escalate to the maintainer.

At stage exit, record the exit reason and qualifying round in the `run.json`
stage transition string, the stage ledger, and stage reports; round history is
preserved in the pass and adjudication receipts.

**Stage sequencing:**
Per `AGENTS.md` § "Who decides, and what is delegated", stage sequencing is
strict: **challenge then review**, counted and capped separately (`.devflow.toml`
sets distinct caps for each). Concurrent rounds are invalid for exit purposes
(findings are still adjudicated, but concurrent rounds cannot satisfy an exit
condition); review begins only after challenge has legitimately exited (or
where challenge's resolved cap is 0 and the stage never opened).

**Hand-off to integration and the CI readiness condition:**
When a terminal `review` exits and hands off to integration (via `security`
and draft PR publication), the draft-first invariant is unchanged: publish the
draft PR first, and the CI readiness condition from `AGENTS.md` § Readiness gate
is evaluated by the integration stage once the draft exists: every required check
CONCLUDED successfully (pending or an empty check list is indeterminate, never a pass).
A terminal and clean current-head Codex result is required (or where the
resolved integration cap is 0 — a cap of 0 leaves no cloud-review cycle to
trigger a fresh `@codex review` from, so this one condition drops out; every
other readiness condition still applies unchanged).

### Stage advance write

Without that recorded upward override, an `action: advance` result is the sole
authority to advance the run record. `run-record.mjs transition` (below) takes
the shared `run.json.wlock` mutex itself and performs the read, the checks, the
append, the publication and the readback inside it. Never hold that mutex
around the command: it is not reentrant, so the command would wait on it and
fail after 15 seconds. A hand-written writer outside the command uses
`withMutex` and `writeValidated` instead. Inside the mutex, the command reads
and validates `run.json`, then works through these steps. First recognize and
validate an exact already-applied current-to-next transition; adopt it and
complete the remaining readback, publication, and next-stage steps without
appending a second transition. Otherwise require the last transition to name
the current stage and have no `exit`; any other state blocks.
Close the current transition by setting its `exit` to
`"<rule>: <detail>"`, where the rule is the verdict outcome and therefore starts
with one of `continue`, `converged`, `diverging`, or `capped`; the detail names
the verdict's exit reason and qualifying round. Capture one UTC timestamp. In
the same complete candidate, append exactly
`{"stage":"<next>","entered_at":"<timestamp>"}` to `stage_transitions` and its
matching `{"kind":"transition","stage":"<next>","entered_at":"<same timestamp>"}`
receipt to `receipts`. Never
append `{from,to,at,reason}`: those are verdict concepts, not the run schema's
transition shape. Publish the close and append together through
`run-record.mjs`'s `writeValidated('run', runPath, document)` while still
holding the shared mutex. Its validated canonical readback must succeed
before publishing evidence or entering the next stage.

Perform this write with `run-record.mjs transition`, bound to the record the
verdict was computed from (harmon-devkit#958):

```sh
node "$support_dir/run-record.mjs" transition --slate <slate> --session <session> \
  --owner-token <token> --run-id <run-id> --stage <next> --exit "<rule>: <detail>" \
  --at <timestamp> --from-stage <current> --record-digest sha256:<hex> --generation <generation>
```

`--record-digest` is the sha256 of the exact `run.json` bytes read by the exit
computation that authorized the advance. The round's evidence registration
changes `run.json`, so hash it after that registration, then recompute the exit
on those bytes and advance from that verdict. A digest refusal is then never
the routine first result. `--generation` is the active run generation the run was
dispatched under. The binding is required for every transition out of
`challenge` or `review` other than one back to `implement`. While holding the
mutex, the writer takes the active pointer's monitor lock (after the mutex, the
order `lane-init`'s activation uses) and holds it through publication, so no
generation bump can land between its check and the rename (harmon-devkit#2437).
Under both it checks all of the following, and refuses before renaming any
candidate if one fails:

- the run's active pointer names this run at `--generation`;
- the last transition is `--from-stage`;
- no upward override of `--from-stage` is outstanding;
- the current `run.json` bytes still hash to `--record-digest`.

Any write since that read moves the digest, so a concurrent advance or an
upward override recorded after the verdict is never overwritten. That includes
this orchestrator's own evidence registration. After a refusal, re-read the
record first. If its `upward_overrides` holds an entry without a `revocation` for this stage whose
round has no `adjudications/<stage>-r<round>.json` yet, the override is
outstanding: honor it as the rule at the top of this section requires and
dispatch that round's pass, or, when dev-flow-exit already reports action
adjudicate for a pass receipted for that round, adjudicate that pass instead,
rather than advancing over it. Once that round is
adjudicated the override is spent, and the new exit verdict governs. With no
outstanding override, recompute the exit and advance from that verdict and the
new digest. The writer adopts an already-applied transition only when it is
this exact advance: same `<next>` and `--exit`, the same explicitly supplied
`--at`, and undoing it reproduces the bound bytes. So retry with the same
captured timestamp, passed as `--at`; a retry without `--at` is refused,
because the defaulted timestamp is the current second, which a concurrent
advance can share. A duplicate advance with any other exit or timestamp is
refused.

After releasing the shared mutex, run
`node "$support_dir/stage-labels.mjs" reconcile --record "$record_dir"` for both
a fresh write and an adopted already-applied transition. Use the active run's
record directory for `record_dir`. If projection fails, report the warning and
retain the command for retry. The validated transition remains committed.

This advance recipe covers stages whose resolved cap is at least `1`. The next
stage is `review` after a terminal `challenge`; a terminal `review` enters
`security`. A cap-zero advance is outside this recipe and tracked in #957.
Deferred P2s remain recorded for integration, which settles each before the
lane PR merges (§ Stage invariants).

For a foreign lane, `record-pass.sh --repo-root` and `post-evidence.sh
--repo-root` name the conductor checkout that owns the run and monitor.
Provisioning records `repo` and `repo_root` in `branch.json`; the helpers
resolve the branch and exit-engine diffs in that verified clone and refuse
an origin that no longer matches the plan. The evidence destination `--repo`
remains the lane repository. A local lane needs no extra binding or flags.
