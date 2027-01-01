---
name: dev-flow-support
description: >-
  Internal runtime support for the universal dev-flow v2 stage skills — policy
  resolution, result-schema validation, record rendering, and stage-exit
  computation. Do not invoke directly.
disable-model-invocation: true
user-invocable: false
---

# Dev flow support

**Agent-posture REST reads:** For each REST read shown as `gh api` below,
agent-posture sessions use `/usr/local/bin/gh-api-read` instead, keeping the
endpoint, pagination and output flags. When a read names `--hostname "$host"`,
remove that flag and set `GH_HOST="$host"` on the wrapper invocation. In dev
and bot postures the shown command remains valid. This substitution is for
GET reads only; do not route writes or GraphQL through the GET-only wrapper.

This package gives `review`, `integrate`, `orchestrate`, and `retro` one
implementation each of the mechanical steps the dev-flow v2 lifecycle depends
on. It is a `SKILL.md`-bearing package only so current and legacy
category-sync engines vendor it with the universal category; it has no
user-facing workflow.

It exists because a stage skill that invokes a repository-root `scripts/`
path installs into a consumer repository that cannot run it (harmon-devkit#974).
The skills sync is the only distribution channel for this runtime: a script one
skill uses lives in that skill's own `assets/`, and a script several skills
share lives here. Nothing is shipped through the harmon-init template.

## Owner-token caller contract

Take the one-time initial reservation once before the slate's first write by running
`node "$support_dir/run-record.mjs" lock acquire --slate <slate> --session <session> --issues <n,n,…>`
without capturing its output. Read the single printed token line from that
output. Pass it literally as `--owner-token <token>` on every later
run-record.mjs or plan-revise.mjs write, including normal release, except
`plan-revise.mjs membership --close --abandoned`, which takes no owner token.
Every later `lock acquire` (scope widening or re-acquisition) passes
`--owner-token <token>`; a tokenless re-acquire of a tokenized lock is refused.

The token lives only in the session's own context.
A restart, `/clear` or compaction loses it; recovery requires the
operator-confirmed `lock release --force --reason`, then a fresh `lock acquire`.

Never put the token in a shared path keyed by session name, and never write it
to repository files, logs, or PR or issue text. The token is a collision guard
between same-named sessions, not a credential. `RUN_RECORD_OWNER_TOKEN` is usable
within one process or script only; an export does not survive separate tool
calls. Re-acquisition requires the token and prints nothing.
Only the token's SHA-256 digest is
stored in the lock, status and recovery audit. An unlocked slate refuses
run-record.mjs and plan-revise.mjs writes with `lock acquire` guidance, except
that `plan-revise.mjs membership --close --abandoned` runs on an unlocked slate;
a token-less legacy lock continues to authorize by session with a
release/re-acquire warning.

A lock held under another slate id over the same issues or milestone is refused whatever its session name.

`review/assets/post-evidence.sh` is a separate write path: it uses its own
per-file mutex and takes no slate lock.

## Assets

| Asset | Used by | What it does |
|---|---|---|
| `assets/devflow-policy.mjs` | review, integrate, orchestrate, implement | Resolve rigor, strategy, rounds, breadth, and role tiers from `.devflow.toml` and `agent-registry.json` — including explicit named run profiles and the issue's tier inputs (the derived Tier from `[tier.matrix]`, the pinned Tier, `tier:<role>:*` labels), ported from harmon-init `81bbe787` (harmon-devkit#1248). |
| `assets/tier-inputs.mjs` | orchestrate, implement | The consumer half of tier resolution: translate an issue's labels (and, on an organization repository, its Risk/Complexity fields in place of rating labels) into `devflow-policy.mjs resolve` flags, reconciling label conflicts and refusing an ambiguous pin; `disclose` renders the PR-body tier disclosure from the reader's output. |
| `assets/.devflow-conformance-v2.json` | `scripts/test-devflow-conformance.sh` (source tree only) | harmon-init's portable v2 policy corpus, byte-identical and blob-pinned, so the vendored reader is held to harmon-init's answers. |
| `assets/lane-status.mjs` | lane workers | Atomic `set --file PATH --state STATE --stage STAGE --round N --head SHA --summary TEXT [--request-id ID] [--seq N]` writer. Derive PATH as `<record_directory>/lane-status-<attempt_nonce>.json` from the validated brief envelope. Starts seq at 1; advances exactly one, validates before rename, refuses concurrent writers. An existing invalid file fails closed. A crash may leave `PATH.lock`; the operator reconciles it before retrying. |
| `assets/lib/stage-outcome.mjs` | stage primitives | Maps documented primitive exit codes to immutable `stage-outcome.v1` results and projects outcomes to lane-status states. |
| `assets/validate-result-schemas.mjs` | review, integrate, orchestrate | Schema-check one brief, lane-status, result, adjudication, run, plan, or stage-outcome document, plus the receipt checks a raw schema cannot express. A strict integrator receipt supplies the retained run record; non-null Codex cycles also require checker state and checkout for live authentication, while a null cycle is checked against the retained policy without placeholder checker inputs. A required-Codex terminal CI failure remains a blocked diagnostic, not a completed immutable receipt. |
| `assets/run-record.mjs` | orchestrate | The run-record writer: stage transitions, interventions (including `--kind prompt --decision approved\|denied --command TEXT [--answered-by orchestrator\|human]`, and a stable ruling snapshot and SHA-256), `integration-review-capture` and `settle-retained-review` (narrow owner recovery settling an unreceipted single-attempt clean terminal Codex cycle as spent history only on a current live lane/pointer after head movement, #1928), PR bindings, immutable role-pass receipts (including authenticated integrator evidence), the promotion record (written by whichever session owns integration and decides promotion), and `close` (outcome plus archiving the run's orchestrator files), each through candidate → `validate-result-schemas.mjs run` → rename → readback; `promote` and `close` retire the matching active pointer after validated readback, and `prune` inspects or removes valid terminal pointers; `dev-flow-monitor.sh cancel` records an operator-confirmed absent action on an ended run; also the slate lock both writers take, with audited operator recovery through `lock release --force --reason`, and the shared `resolveEvidenceDestination` helper that binds issue-evidence destinations from canonical `run-<issue>-<name>` IDs or the latest validated owner plan's single matching current/retained lane. |
| `assets/stage-review.sh` | review, implement | Dispatch a stage’s selected finders. Check for the repository’s Codex runner before starting any finder that shares a stage with it. |
| `assets/finder-review.sh` | review, implement | Run a local CLI or agent finder with the resolved model and review scope. Its libraries and instructions under `assets/lib/` match the copies used by DevKit’s Codex runner in `scripts/lib/`. |
| `../review/assets/record-pass.sh` | review (owning orchestrator) | Chain role-envelope validation, pass receipt, stage ledger, verification-only exit, orchestrator-supplied adjudication and computed exit; forward the owner token to each shared-writer call without persisting it. |
| `assets/advance-to-integration.sh` → `assets/advance-to-integration.mjs` | orchestrate, review (stage owner) | Chain a converged confidence stage into integration entry in one resumable command: re-run the exit engine on the captured head and require `action: advance` for it, transition to security, run the run policy's `pre_pr` gate (only exit 0 passes), adopt or publish the draft PR and verify `headRefOid` and `isDraft`, transition to integration, then `bind-pr`. It requests no review: its `stage-outcome.v1` result names `drive-codex-cycle.sh` in the `review_trigger` order, or no cycle when `codexRequired` is false. Its header documents usage, exits and resume rules. Every asset it loads resolves beside the copy that runs, so the copy that runs must itself be trusted — the owner's default-branch checkout, or a materialized merge-base copy — with `--repo-root` at the lane worktree, per `AGENTS.md` § Rigor and Strategy. |
| `assets/plan-revise.mjs` | orchestrate | Write held-lock `genesis`, `add-issue` with lock-scope widening and resolved lane profile, dated `expand`, and `release`/`done` retirement decisions through candidate → validate → rename → canonical readback; compute intersections and refuse unresolved glob-aware collisions while preserving original fences. `base-move` retains its mechanical-only contract. Exports shared fence coverage helpers for lane provisioning. `bind-pr` (`--issue N --pr N`) records the delivery `issue.pr` binding on a live pre-handoff lane without changing `issue.verdict`, releasing the Working slot, or releasing the active claim. `handoff` (`--issue N --pr N --check-result FILE`) validates current passing handoff-check gate evidence (`status: "pass"`, `condition: "ready"\|"promoted"`, 40-hex `head`, `fingerprint`) against the live `OPEN` PR `headRefOid`, releases the branch's claim via `release-claim.sh` under the canonical `{repo, issue, branch}` key shared with `lifecycle-labels.sh` (`park`, `promote`, `close`), verifies both the issue and delivery PR have no surviving `claim:*`/`agent:*` markers, records `handed-off`, releases the Working slot, and retains the lane/profile for fix rounds while keeping its wave for prerequisite ordering, keeping overlaps and merge dependencies. The session stays idle until lane teardown after merge; `fix-request` and `reactivate` accept both retained handed-off lanes (admitting against Working capacity and restoring the claim) and live lanes with bound draft PRs (keeping the active claim and Working slot). Predecessors combine `merge_dependency` and `blocked_by` edges. Handed-off issues (never unhanded bound drafts) append to the tail of optional `merge_queue` once predecessors are done or queued, or wait unqueued while a predecessor is live and unqueued; `wave-release` likewise requires `done` or `handed-off` (bound PR). `handoff`, `done` and `release` also append waiting handed-off successors in dependency order, preserving the existing queue order. `queue-order --input FILE` takes `{ "issues": [N, ...] }`, a complete permutation of queued issues with PR bindings preserved; candidate validation refuses dependency inversions. `done` removes a handed-off issue from the queue and drops its overlaps. `base-move` ignores handed-off candidate paths; `--done N` removes merged queue entries and queues newly eligible handoffs. Otherwise it preserves the queue. |
| `assets/render-dev-flow.sh` → `assets/render-dev-flow.mjs` | review, integrate, retro | Render a run record into its PR-body and comment projections. |
| `assets/dev-flow-exit.sh` → `assets/dev-flow-exit.mjs` | review, retro | Compute a confidence stage's exit verdict from the run record. |
| `assets/gate-runner.mjs` | whoever starts a heavy gate: lanes, implement, integrate, the round-push broker, standardize-repo's `verify-applied.sh` (§ "Starting a gate") | `run <gate>` waits until the machine has the gate's estimated or measured memory and its class's cores, takes a slot, runs `task <gate>` and ends the way the gate did; `status [--json]` reports reserved or best-effort mode for the orchestrator's announcement. Slots are kernel file locks, so a dead owner's slot frees itself. With `--record <record directory>` it counts the full gate for the issue of that run and holds the slate's ceiling; `status --record` reports the attempts and `reopen --record` sets an expired hold aside. Operating note: `docs/guides/gate-runner.md` in harmon-devkit. |
| `assets/lib/gate-ledger.mjs` | `gate-runner.mjs` | The write-once attempt files of an issue's full gates, under `<git-common-dir>/dev-flow-v2/gate-attempts/<owner>/<repository>/<number>/`: a history, never read for concurrency. |
| `assets/lib/toml-lite.mjs` | the readers above | Restricted TOML parser. |
| `assets/lib/merge-base-policy.sh` | step 0 below, integrate | Decide the governing merge-base argument for a reader run directly: `--merge-base-policy <file>` when the merge base has `.devflow.toml`, `--merge-base-policy-absent` when it has none but the branch adds one (and only for a reader that supports the flag), neither flag when no side has a policy; indeterminate otherwise. A governing file itself. |
| `assets/lib/json-schema-subset.mjs` | the validators above | Hand-rolled JSON Schema subset validator. |
| `assets/lib/cap-authorizations.mjs` | `dev-flow-exit.mjs`, `render-dev-flow.mjs` | The one predicate for a maintainer-authorized round above the resolved cap: derives the in-memory ceiling from `run.json`'s `cap_authorizations[]` (contiguous rounds only, never lifting a cap of 0) without touching `policy.json`. |
| `assets/lib/directives.mjs` | `run-record.mjs`, `validate-result-schemas.mjs`, `dev-flow-exit.mjs`, `render-dev-flow.mjs`, `advance-to-integration.mjs`, `lib/stage-outcome.mjs`, orchestrate's `resume-slate.mjs` | The one replay of `run.json`'s append-only `directives[]` (harmon-devkit#1008): which stages an attributable human directive ended, the pending destination, a cancelled workflow, the carried findings, and each confidence stage's epoch. Every reader refuses the same things through it. See § Human workflow directives. |
| `assets/lib/open-findings.mjs` | `render-dev-flow.mjs`, orchestrate's `resume-slate.mjs` | Which adjudicated findings are still open, as two named rules (harmon-devkit#2525): `unsettled` (deferred, or carried by a directive, without a settlement; the only one the renderer uses) and awaiting review (a fix, restructure or delete that no later round and no end of the stage has passed). |
| `assets/lib/run-exit-fixtures.mjs` | `assets/test-dev-flow-exit.sh` | Fixture driver for the stage-exit corpus. |
| `assets/schemas/` | `validate-result-schemas.mjs`, `render-dev-flow.mjs` | The package's own copy of the shared JSON Schemas — the default schemas directory, so a vendored consumer validates without a separate schema sync. |

The tests for these assets live beside them (`assets/test-*.sh`) and are wired
into harmon-devkit's `task verify` through root Taskfile targets that call the
asset paths.

## Starting a gate

This section is the one place that says how a heavy gate starts. The other
skills, the briefs and the agent files point here.

**A heavy gate starts through the gate runner, never with `task` directly.**
A repository's heavy gate is its full gate: the definition-of-done gate that
`.devflow.toml` names as `[gates].round_code` (`verify` in a repository built
from harmon-init), and any other gate its cost table calls heavy. Start the gate
from the worktree whose change it checks. The commands below show the runner
invocation. A standalone `--lane` checkout also needs the prefix described below.

```sh
node <support-dir>/gate-runner.mjs run <gate>
```

`<support-dir>` is this skill's `assets` directory (§ "Calling it from another
skill"). The runner waits until the machine has room, runs `task <gate>` and
ends with the gate's own exit status. A light gate, such as the lint gate or
the secret scan, starts with `task` as before. Where this skill is not vendored
with the runner, `task <gate>` is still how a gate starts.

The runner sets `TASK_CONCURRENCY` and `DEVFLOW_GATE_WORKERS` for the gate.
It uses the class's cores, capped by the machine's known cores and any
smaller positive whole `TASK_CONCURRENCY` the caller set. Nested gates inherit
both values. When `DEVFLOW_GATE_WORKERS` is set, a test runner with its own
pool uses the smaller of its own worker count and `DEVFLOW_GATE_WORKERS`.

**Inside a run the full gate is counted, and the runner is told one thing: the
record directory of the run.**

```sh
node <runner> run <gate> --record <record directory>
```

The runner reads the rest. From the record: the full gate, the run's budget of
full gate runs, the branch and the slate. From the slate's plan: the issue the
attempts are counted for, and the slate's ceiling of full gates at once. It
writes the attempts of the issue beside the runs. `<runner>` is the gate runner
that your brief names; in a session without a brief it is `gate-runner.mjs` of
the skills that the session runs from. It refuses another gate than
the record's full gate, a checkout that is not on the run's branch, and a
record or a plan whose shape it does not know. The command is the same
whichever of the two values is set, the budget or the ceiling: a value that is
not set bounds nothing. Outside a run omit `--record`.

**Standalone worktrees created with `task worktree:new -- <name> --lane`.**
Save the printed gate prefix, including the absolute launcher path, lease ID
and trailing `--`. In every shell, enter the new worktree and use the same
`DEVFLOW_GATE_DIR` setting as at creation. Prefix each top-level gate command,
including light gates, with that exact text. The launcher verifies the lease
and holds it for that command only. Running the printed `task check` leaves
later commands in the shell unleased. Nested gates inherit the environment.

When a heavy gate is due, set `runner` to the absolute path of the trusted
session's `gate-runner.mjs` and `gate` to the resolved target. For a counted
full gate also set `record_dir` to the run's record directory. Use the matching
printed command. In these examples, replace `<gate prefix>` with the saved text.

```sh
# Outside a run
<gate prefix> --gate node "${runner:?}" run "${gate:?}"
# Full gate inside a run
<gate prefix> --gate node "${runner:?}" run "${gate:?}" --record "${record_dir:?}"
```

Keep `--gate` after the prefix in both standalone commands, along with any
required runner flags. The launcher resolves the runner path and checks for
leased command group protocol v1 before each invocation. Lane briefs name
`gate-runner.mjs` directly and receive the same check without `--gate`.
This checks compatibility only. Use the trusted session's runner throughout.
If the prefix or trusted runner is unavailable, or either check fails, stop.
Never substitute a helper from the feature worktree or retry without the prefix.

To cancel a leased full gate, send `SIGTERM` to the outer Node process
running `provision-lane.mjs run`. It forwards the signal to the runner and
its task together. Signalling only the runner can leave its task running.

**Pre-PR gate for a leased lane.** Before creating a run or writing any new
fields, verify that the governing recorder, advance command's run writer,
validators and schema support every planned field, including a pass receipt's
`digest` and `escaped_defects` when used. For changes to policy, the registry
or the support package, use the merge base's recorder and
`advance-to-integration.sh` together. Keep the same approved package
throughout the run.

Before dispatch, verify **timeout-safe lease support** in the approved,
trusted `advance-to-integration.sh` and every nested gate runner. The owner
must verify the lease and cancel the whole gate process group on timeout.
Before releasing the lease, it must wait for the task to exit and stop any
remaining group members, even on success. The lease prefix alone cannot
add cancellation to an older advance command. Never wrap one to run a
leased `pre_pr` gate.

If either check fails or support is unknown, stop before writing or
dispatching. Preserve all evidence and ask the operator for a compatible
governing package or an updated merge base. Never strip fields or substitute
tools from the feature worktree.

Run the verified advance command once without a prefix or a separate gate
invocation. Keep the original `DEVFLOW_GATE_DIR`, point `--repo-root` at
the leased checkout and pass the owner token through `RUN_RECORD_OWNER_TOKEN`.
The owner sets `DEVFLOW_LEASED_PRE_PR=1` for the gate. Nested runners inherit
it and keep their tasks in the same group. Commands that clear the marker,
detach or start a new session can escape cancellation. Do not dispatch a
leased gate that does so.

To cancel a leased `pre_pr` gate, send `SIGTERM` to the outer advance owner,
the Node process running `advance-to-integration.mjs`. It stops the whole
gate group. Signalling a nested runner alone can leave its task running
until the owner's timeout.

**In an orchestrated slate the lane starts its own full gate, with the command
in its brief.** `lane-brief-values.mjs` writes the finished command into the
brief: the runner of the checkout that provisioned the lane, and the record
directory. The lane runs it as printed, in its own worktree, on a committed and
clean tree. No step needs the slate owner's token. The runner writes the
attempt into the git directory and takes its slot in the machine's gate
directory: a lane in a sandbox that may not write those two asks for the
approval to run exactly this command outside the sandbox, as it does for a
commit, and takes no other route. Where it cannot write, the runner says so
with 125, and nothing is spent.

From the start of the command until the runner has ended, the lane changes
nothing in the tree: not while the runner waits for room, and not while the
gate runs. It polls the log.
**The runner's last line says how a counted run ended, and `status` says it
again at any time.** Read those, not the number alone:

| The runner ends with | It means | The lane |
|---|---|---|
| 0 | The gate passed, and the attempt the runner wrote down reads as green: the record's full gate, on one clean commit that did not move from the call to the end, with no stop signal sent on to it. | Goes on. |
| another status of the gate | The gate ran and failed. The attempt is spent. | Fixes the cause, then starts the gate again. With budget left it runs. Without, the runner refuses it: see the row of the refusals, "125, with any other `gate-runner:` line". |
| 124, with a `gate-runner:` line | The hold ran out before the gate was admitted. The gate did not start, and no attempt is spent. | Reports BLOCKED with that line. |
| 125, with a `gate-runner:` line that says the attempt is unknown | The gate ran and ended 0, but its attempt does not read as green: a file was written or a commit was made while the gate ran, a stop signal was sent on, or the result could not be written down. The attempt is spent. | Reports BLOCKED with that line. Whether a further gate may start is in the row of the refusals, "125, with any other `gate-runner:` line". |
| 125, with a `gate-runner:` line that says an attempt is running | The gate did not start, and nothing was spent: one issue has one full gate at a time. | Does not report BLOCKED for this. A lane that was resumed while its own gate still runs polls `status` until that attempt has ended, and reads how it ended. |
| 125, with any other `gate-runner:` line | The gate did not start: the budget is spent, another runner took the attempt, the checkout is not on the run's branch, the tree is not clean, the checkout changed while the gate waited, an attempt file is damaged, or the command is wrong. The line says which. A gate that is refused for its checkout spends nothing: commit, leave the tree alone, and start it again. It keeps the deadline of its hold, if it had one, so start it again soon. | Reports BLOCKED with that line, unless the line says that nothing was spent and the cause is the lane's own to put right. After a spent budget with a green last gate, the gate of a fix round, below, applies instead. After a spent budget with a red or unknown last gate, only the operator's word gives one more attempt. |

**The way out of a spent budget is the operator's word for one more attempt.**
No record is edited and no command raises a budget. When the orchestrator
passes on the operator's instruction in words, the lane starts the gate once
more with those words:

```sh
node <runner> run <gate> --record <record directory> --spent-budget-permission '<the operator's instruction>'
```

The runner accepts it only when the budget is spent and no attempt is running.
The attempt's start file keeps the words, `status` shows them, and the count
goes on: the attempt after that one needs the operator's word again.

The orchestrator has two commands, and neither starts a gate:

- `node <support-dir>/gate-runner.mjs status --record <record directory>`
  reads the attempts of the run's issue: how many, how the last one ended, an
  open or expired hold with its deadline, and whether a request would be
  admitted, held or refused. Anyone may run it, from any checkout.
- `node <support-dir>/gate-runner.mjs reopen --record <record directory>`
  sets an expired hold aside, so that the next request starts a new one. The
  orchestrator runs it, after the operator's decision.

**The gate of a fix round** is stated here and nowhere else. It is what a code
push owes when the full gate has run before, beside the secret scan that every
push owes, and on a clean tree. (A change that is documentation as a whole owes
`[gates].round_docs`, whatever the budget.)

- While full-gate budget is left, or none is set: the full gate, as above.
- Once the budget is spent and the last full gate was green on a commit of this
  change: `[gates].round_docs` and the targeted tests of the fix. This holds only
  where `round_docs` names another target than `round_code`, the push carries no
  merge made after that full gate (one the remote branch has does not count),
  required CI will run the full gate on the pull request's head (not on a fork
  whose jobs are skipped), and the pull request body names the commit of the last
  full gate and what changed since.
- In any other case: stop and ask the operator.

A push through `review/assets/push-fix-round.sh` follows this rule by itself. Its
broker runs the full gate or `round_docs`, the targeted tests that the push names
with `--fix-test`, and the secret scan. The fixer names the narrowest target that
shows the fix and does not run it once more by hand right before the push. The
broker cannot tell whether that target tests the fix; that, required CI and the
pull request body stay with whoever pushes. A merge base whose broker does not know
`--fix-test` is refused: bring the branch up to date, or run the tests yourself and
push without the option. Where the broker refuses, it names the way out.

The rules of the runner itself (the attempt files, the deadline of a hold, the
slots, and the way out when a file is damaged) are in harmon-devkit's
[gate runner guide](https://github.com/evanharmon1/harmon-devkit/blob/main/docs/guides/gate-runner.md).

## Human workflow directives

An attributable human instruction that ends or redirects a stage — "stop
challenge here", "skip review", "move straight to review", "authorize one more
round", "cancel this run" — is persisted, never left in conversation
(harmon-devkit#1008). The record is `run.json`'s append-only, hash-chained
`directives[]`; `assets/lib/directives.mjs` is the one replay every reader
uses.

**Recording one.** Before the transition it authorizes, the session owning
the run records the instruction verbatim:

```sh
run-record.mjs directive --slate ID --session ID --run-id ID \
  --kind stop-stage|skip-stage|move-to-stage|extend-cap|cancel-workflow \
  --actor LOGIN --instruction 'the words, verbatim' --source 'where it was given' \
  --head "$(git rev-parse HEAD)" [--to-stage STAGE] [--end STAGE,...] \
  [--cap-stage STAGE --cap-round N] [--carry FINDING_ID,...] [--at TS]
```

- `stop-stage` ends the open confidence stage (`--end` defaults to it) and
  names `--to-stage`; `skip-stage` ends another confidence stage; and
  `move-to-stage` redirects, optionally ending stages. Only `challenge` and
  `review` can be ended. verify, security and integration are deterministic
  gates, and a directive is never permission to bypass one, merge or release.
- `extend-cap` authorizes `--cap-stage` round `--cap-round` above the cap and
  writes the identical `cap_authorizations[]` entry in the same write, so
  `lib/cap-authorizations.mjs` stays the only cap predicate. `authorize-cap`
  remains for records that predate directives.
- `--head` must be the live branch head: an instruction given against
  another head is refused and re-confirmed with the operator.
- The destination must be reachable from the open stage over the actual
  lifecycle edges. The run may enter only the destination or not-ended
  stages before it, and implement → integration needs a prior integration
  visit. An order with no such route, or naming the open stage itself, is
  refused before persistence and names the reachable destinations.
  Example: verify → implement has no edge, and no extra review or security
  is manufactured to make one. Record it from a stage that can enter
  implement. Fix paths such as challenge → implement → verify → review stay
  legal.
- The writer computes the carried findings itself: every open P0/P1 of the
  latest adjudicated round of each stage the directive ends, plus any
  `--carry`, each at the priority its round adjudicated. It refuses while a
  receipted round of that stage is still unadjudicated, so nothing is lost.
  The one exception is a round that can never be adjudicated, because every
  missing slot has a recorded `slot_failures` entry. Each finding from that
  round's received passes is carried as `{finding_id, reported_priority}`:
  the finder's own priority, with no adjudication fabricated. It renders as
  an unchecked "unadjudicated partial round" finding, and it still needs a
  settlement before promotion.
- One replay check, `priorDirective`, runs before anything is derived from
  the live stage and before any refusal of the record's state. It
  recognizes a command from the record alone, against each recorded entry's
  own source stage and transition index. It compares every field the
  instruction recorded, including `carry_requested`: the explicit `--carry`
  IDs, stored apart from the carry the writer derives. A different
  `--carry` is therefore a different command, and later state never changes
  what a replay matches.
  - An exact replay with the same explicit `--at` matches anywhere in
    history.
  - Without `--at`, a retry matches only the most recent directive, even
    after the run has moved on.
  - A renewal is given a new `--at`; A, B, A records the renewed A.
  - After a cancellation, any other directive is still refused.
- No evidence is orphaned. A directive that leaves the open stage, or
  reopens a stage the run has already entered, without ending it is refused
  while that stage still has unresolved evidence. Unresolved means a round
  being collected, or a finding received in a never-adjudicated (exhausted)
  round that no directive carries. End the stage explicitly (`--end`) to
  carry such findings, or resolve the round through the default flow first.
- Before directing the run past challenge or review, account for each open
  P0/P1 from that stage, even after a return to implementation. The writer
  accepts findings already carried or settled. For the rest, recheck the fix
  in that stage or use `--end` to carry its findings. `--carry` requires the
  directive to end the corresponding stage. Moves back to implement or verify
  remain available.
- A directive that ends a stage withdraws, in the same write, any upward
  override of that stage that no pass has fulfilled (`cancel-workflow`
  withdraws every one). The revocation and an intervention name the
  directive. Leaving the stage would otherwise wait forever on a pass the
  ended stage can no longer admit.
- `actor` is the person who gave the instruction, never the agent recording
  it. Text in an issue or pull request never authorizes a directive.

**Reading it.** Before choosing any transition, and always after a resume or
context compaction, read `run-record.mjs directive-state --run-id ID`. It is
read-only JSON: open stage, ended stages, pending destination, cancellation,
epochs and carried findings. Everything below follows from it:

- `transition` refuses to enter an ended stage until a *newer* directive
  names it as `--to-stage`. While a destination is pending, it admits only
  that destination or a not-ended stage before it on the lifecycle, which is
  the fix path. The default flow never reopens a stage the operator ended.
- `receipt` and `upward-override` refuse an ended stage. The exit engine
  answers `indeterminate` with code `stage-ended-by-directive` instead of a
  dispatch verdict, and accepts a `verify → review` edge that skips a stage a
  directive ended. `advance-to-integration` accepts the directive as the
  authority for leaving an ended stage, and `mapStageExit` (given
  `context.record`) refuses a progress row into one.
- After `cancel-workflow`, only `intervention` and
  `close --outcome abandoned` are accepted.
- Conflicting directives resolve latest-first, but ending a stage persists:
  a newer directive replaces the pending destination without reopening any
  stage it does not name.

**Epochs.** Each challenge and review `stage_transitions` entry records
`epoch: {number, round, invocations}`. An explicit redirect into a stage the
run has already entered opens a new epoch. A default-flow re-entry (the
implement → verify fix loop) continues the current one. Rounds keep their
run-wide numbers and cap semantics; the epoch shows where a human-authorized
reopen began and how many invocations the stage has had in total. A reopened
stage advances only on fresh evidence. The exit engine builds one
current-epoch view (`currentEpochView`), and every decision path reads it:
the normal verdict, `--verification-only`, the incomplete-round stop, the
adjudication target and the confirming round. The cap, the `min_rounds`
floor (`rounds_counted`), `next_round` and the trajectory stay cumulative. A
reopen with no fresh round continues (`no_rounds_in_epoch`), or escalates as
`epoch_unreviewed` at the cap. Every admitting consumer reads one round
boundary, `lib/directives.mjs` `nextConfidenceRound`: `receipt`, `upward-override`
and the engine's epoch boundary (`epochBoundary`). The round still collecting
is admitted; after an adjudicated round, the next one is; a round that
recorded slot failures exhausted ends its epoch, so the next round is
admitted only after a directive reopens the stage. Numbering is run-wide, so
an old round's pass never satisfies a new epoch. In epoch 1 the round is always
`invocations + 1`, including the first stamped entry after a legacy,
epochless one.

**Rendering.** `render-dev-flow.mjs directives` (a publishable PR-body section)
and `render-dev-flow.mjs stage-ledger` (the ledger's Stage, Directive and Next
rows) print the same `directiveLine` for each directive, so the ledger and the
handoff never keep independent summaries. `deferred-findings`,
`readiness-input` and `blocker-comment` treat every carried finding as deferred
work. It stays unchecked, naming its directive as the carry reason, until a
settlement terminalizes it, and the validator requires that settlement before
promotion.

## Resolving an issue's Tier

`/orchestrate` and `/implement` resolve the implementer tier from the issue,
not only from `.devflow.toml`, and both follow this one procedure. The reader
owns the order (operator tier instruction > pinned Tier >
`tier:implementer:*` label > derived Tier > the resolved rigor's profile, ADR
2026-09-30 D5 as amended by harmon-init's ADR 2026-12-26). Choosing a rigor
never displaces the derived Tier; to set the implementer's tier, give a tier
instruction or pin the Tier. The skill owns reading the issue and reconciling
its labels, which `assets/tier-inputs.mjs` does so both skills do it
identically. An unqualified `tier:<value>` label is not a role override: it is the issue's
stored Tier, a cache of the derived Tier, or the pinned Tier when
`tier:pinned` is also present. The Tier is a label on every owner type.

0. **Hold the self-modification boundary first** (`AGENTS.md`: a branch may
   not choose the values or code that govern its own review).
   **Invariant: every tier resolution runs this whole procedure, step 0
   included, whenever it happens: at loop entry, at dispatch, at the PR
   profile line, or on any re-resolution.** Which step is resolving never
   decides whether step 0 applies; the working tree does.
   - **When it applies:** the **working tree** differs from the merge base
     in a governing file: `.devflow.toml`, `agent-registry.json`,
     `assets/devflow-policy.mjs`, `assets/lib/toml-lite.mjs`,
     `assets/lib/merge-base-policy.sh` or `assets/tier-inputs.mjs`. Commits alone are not enough; an uncommitted,
     staged or untracked edit governs just as much:

     ```sh
     # step0_probe — $remote is the target remote the calling skill already
     # validated against $repo (owner/name). Pass its name as the argument.
     # Returns 0 and prints the governing files when step 0 applies, 1 when
     # the working tree changes none of them, and 2 when the answer is
     # INDETERMINATE: stop, never read "no output" as "no file".
     step0_probe() {
         local remote="${1:-}" default mb changed untracked files
         [ -n "$remote" ] || { echo "step 0 indeterminate: no validated target remote bound" >&2; return 2; }
         default="$(git symbolic-ref --short "refs/remotes/$remote/HEAD" 2>/dev/null)" && [ -n "$default" ] ||
             { echo "step 0 indeterminate: $remote has no default branch (git remote set-head $remote --auto)" >&2; return 2; }
         mb="$(git merge-base HEAD "$default")" && [ -n "$mb" ] ||
             { echo "step 0 indeterminate: no merge base between HEAD and $default" >&2; return 2; }
         changed="$(git diff --name-only "$mb")" || { echo "step 0 indeterminate: git diff failed" >&2; return 2; }
         untracked="$(git ls-files --others --exclude-standard)" || { echo "step 0 indeterminate: git ls-files failed" >&2; return 2; }
         files="$(printf '%s\n%s\n' "$changed" "$untracked" |
             grep -E '(^|/)(\.devflow\.toml|agent-registry\.json|dev-flow-support/assets/(devflow-policy\.mjs|lib/toml-lite\.mjs|lib/merge-base-policy\.sh|tier-inputs\.mjs))$')" || true
         [ -n "$files" ] || return 1
         printf '%s\n' "$files"
     }
     rc=0; governing="$(step0_probe "${remote:-}")" || rc=$?
     ```

     The caller passes its validated `$remote` binding: `/implement` binds
     it in step 1; `/orchestrate` validates it for the lane's target checkout
     before tier resolution. The probe never re-discovers it by URL suffix,
     which could select a same-path mirror on another host. The default branch
     is that remote's `refs/remotes/<remote>/HEAD`. Nothing is hard-coded to
     one remote name.
     `git diff --name-only "$mb"` (no `...HEAD`) compares the merge base with
     the working tree, so committed, staged and unstaged edits all count, and
     `git ls-files --others --exclude-standard` adds untracked files.
     **`rc` 0 means step 0 applies; 1 means it does not; 2 means stop as
     indeterminate.** Every lookup's status is checked, so a remote, default
     branch or merge base that cannot be resolved is never mistaken for "no
     governing file".
   - **What to do:** before running any branch copy, materialize the
     **merge-base** copy of all six *outside the worktree*
     (`git show <merge-base>:<path>` into a scratch closure that keeps
     `tier-inputs.mjs` and `devflow-policy.mjs` beside their shared `lib/`,
     with `lib/merge-base-policy.sh` in it). Materialize the merge-base `Taskfile.yml` and
     any `taskfiles/` it includes into the same closure. Run *that*
     `tier-inputs.mjs` with the closure's `.devflow.toml` as `--policy`, and
     *that* `devflow-policy.mjs` with the governing merge-base argument
     below, the merge-base registry as `--merge-base-registry`, and
     `--taskfile-dir <closure>`, so the gate-target list also comes from the
     merge base, never the branch's.
   - **The merge base may have no `.devflow.toml`** — a branch that adds
     it. That is not "no merge-base rule": the built-in fallback governs,
     never the branch's own new file. Ask the shared helper rather than
     inferring absence from a failed `git show`; it looks the path up with a
     checked tree read, materializes the file when present, and answers one
     word, mapping it to the one argument both recipes pass. Both this step and `/integrate`'s merge-base recipe call it, so
     the whole stage chain resolves the same governing policy:

     ```sh
     # $mb is step0_probe's merge base; $closure the materialized closure,
     # $mb_reader the merge-base devflow-policy.mjs inside it; tier_args are
     # step 3's translated flags, from the closure's tier-inputs.mjs.
     # The helper and the reader govern too: trusted_copy (the First adoption
     # rule below, implemented once, here) prints the merge base's own copy
     # when it declares the capability marker, and nothing otherwise.
     trusted_copy() {
         [ -f "$1" ] && grep -Fq 'dev-flow-capability: merge-base-absent-v1' "$1" && printf '%s' "$1"
         return 0
     }
     mb_helper="$(trusted_copy "$(dirname "$mb_reader")/lib/merge-base-policy.sh")"
     [ -n "$mb_helper" ] ||
         { echo "step 0 indeterminate: the merge base's lib/merge-base-policy.sh does not declare the capability (first adoption)" >&2; exit 2; }
     mb_reader="$(trusted_copy "$mb_reader")"
     [ -n "$mb_reader" ] ||
         { echo "step 0 indeterminate: the merge base's devflow-policy.mjs does not declare the capability (first adoption)" >&2; exit 2; }
     mb_state="$(bash "$mb_helper" "$mb" "$mb_reader" "$closure/.devflow.toml" .devflow.toml)" ||
         { echo "step 0 stopped: merge-base policy lookup failed or the reader is too old" >&2; exit 2; }
     case "$mb_state" in
     present) mb_policy=(--merge-base-policy "$closure/.devflow.toml") ;;
     absent) mb_policy=(--merge-base-policy-absent) ;;
     none) mb_policy=() ;;
     *) echo "step 0 stopped: unexpected answer '$mb_state'" >&2; exit 2 ;;
     esac
     node "$mb_reader" resolve --policy .devflow.toml ${mb_policy[@]+"${mb_policy[@]}"} \
         --merge-base-registry "$closure/agent-registry.json" \
         --registry agent-registry.json --taskfile-dir "$closure" \
         --json ${tier_args[@]+"${tier_args[@]}"}
     ```

     `present` passes `--merge-base-policy <file>`; `absent` (the merge base
     has no policy, the branch adds one) passes `--merge-base-policy-absent`;
     `none` (neither side has a policy, so step 0 fired on another governing
     file) passes **neither** flag, because the reader refuses
     `--merge-base-policy-absent` without an existing `--policy` file and
     resolves the built-in fallback on its own when the file is missing. The
     helper's fourth argument is the branch policy path the reader gets as
     `--policy`, which is how it tells `absent` from `none`. On `absent` and
     `none`, `tier-inputs.mjs` reads the closure's missing `.devflow.toml`,
     which is the built-in fallback's catalog too. **Any non-zero status stops step 0 as indeterminate** —
     never read it, or empty output, as "absent". On `absent` the helper has
     already confirmed the merge-base reader's source names
     `merge-base-policy-absent` (the same check the reader's own `--closure`
     probe makes): a reader written before the flag accepts any option,
     would ignore it, and would let the branch policy govern, so the helper
     exits 1 instead, and that is a stop, exactly like a missing reader.
     Both readers refuse an **empty** `--merge-base-policy` with usage status
     2 — an unset variable is a caller bug, never "no merge-base policy" —
     and refuse it combined with `--merge-base-policy-absent`.
   - **First adoption:** when the merge base predates `tier-inputs.mjs`, the
     merge base has no trusted helper. Use an **operator-pinned** helper and
     reader supplied *outside the candidate branch* (`AGENTS.md`: "an
     operator-pinned reader supplied outside the candidate branch"). Feed
     them only the materialized merge-base policy, registry and target list.
     Only when no such pin exists is tier resolution **indeterminate**: stop
     and report it. Never fall back to the branch copy.
     **The same rule governs `devflow-policy.mjs` and
     `lib/merge-base-policy.sh`**, here and in
     `/integrate`'s merge-base recipe, **and `dev-flow-exit.mjs`** in
     `/integrate`'s integration-exit recipe; both point at this sentence
     rather than restating it. A branch that edits the helper could answer
     `absent` and swap the merge-base policy for the built-in fallback, and
     one that edits the engine could ignore the merge-base argument or lower
     its own caps. **One rule picks every governing copy:** it is the merge
     base's own copy, and it qualifies **iff its source declares the
     capability marker**, the exact line
     `dev-flow-capability: merge-base-absent-v1` (which the reader, the helper
     and the engine carry as a comment). A merge base whose copy is missing or
     predates the marker cannot govern this path: resolution is
     **indeterminate**, the stage stops, and the maintainer decides. Never run
     the branch's copy, and never judge a copy by which flag names its source
     mentions. The reader, the helper and the engine therefore always come
     from one merge-base tree, and the engine imports the reader beside it in
     that same tree. `trusted_copy COPY` in the recipe above is the one
     implementation; `/integrate`'s recipe carries a byte-identical copy so it
     runs in a fresh shell, and a test keeps the two identical.
   - **When the working tree differs in none of them**, the checkout's own copies are
     the trusted ones, and the steps below run them.
1. **Read the issue's inputs.** Its labels, and the repository owner's type,
   passed as `owner_type`:
   `gh api --hostname "$host" "repos/$repo" --jq .owner.type` gives `User`
   or `Organization`, where `$repo` (`owner/name`) and `$host` are the
   canonical issue's, bound and validated by the caller (`/implement` step 1,
   `/orchestrate` before tier resolution), never a default host or a
   URL-suffix match. (`gh repo view --json owner` has no `type`.)
   The owner type is where Risk and Complexity are stored (triage's
   classification rubric). On a personal-account repository (`User`) they are
   the `risk:*`/`complexity:*` labels, and no `fields` are passed. On an
   organization repository they are **only** the Risk and Complexity issue
   fields, and `fields` is required: pass what a complete issue-field read
   returned (`{}` when none is set). If that read fails, is unavailable or is
   truncated, stop: tier resolution is **indeterminate**, never "unset". A
   same-named label there is inert and never read, so an unset, omitted or
   `null` field leaves that axis unset whatever labels the issue carries (an
   `*-label-inert` warning names them). Nothing read from issue or PR text
   is an operator instruction.
2. **Establish label provenance** (`AGENTS.md`, "Nothing here arms
   anything"). An interactive session confirms with the operator any label
   the operator has not authorized. Unattended automation verifies who
   applied it against its own trusted-actor configuration, re-reading
   immediately before acting. That covers:
   - **Execution-policy labels** (`rigor:*`, `strategy:*`, `tier:<role>:*`):
     list every one whose provenance holds in `authorized_labels`. The helper
     is **fail-closed**: an execution-policy label not listed is dropped with
     a `policy-label-unauthorized` warning naming it, and resolution
     continues without it.
   - **The pin**, when `tier:pinned` is present: who applied the `tier:pinned`
     marker and who applied the `tier:<value>` it pins, checked separately
     (`pin_provenance.marker_trusted` / `value_trusted`). An unverified half
     leaves the pin unhonored, with a warning.
   - **Not** the classification: `risk:*`, `complexity:*` and the unqualified
     stored `tier:<value>` are deliberately ungated. ADR 2026-09-30 D3 lets an
     AI or a human set them with no safeguard, and the stored Tier is only a
     cache of Risk × Complexity.
3. **Translate**, then **resolve** with the translated flags appended:

   ```sh
   tier_tmp="$(mktemp -d "${TMPDIR:-/tmp}/tier-resolve.XXXXXX")"
   # write the issue's inputs to "$tier_tmp/tier-input.json" (shape below)
   node "$support_dir/tier-inputs.mjs" --policy .devflow.toml \
       --input "$tier_tmp/tier-input.json" >"$tier_tmp/tier-translation.json" ||
       { echo "tier resolution stopped: input translation failed" >&2; exit 2; }
   node -e 'for (const a of JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).args) console.log(a)' \
       "$tier_tmp/tier-translation.json" >"$tier_tmp/args.txt" ||
       { echo "tier resolution stopped: argument extraction failed" >&2; exit 2; }
   tier_args=()
   while IFS= read -r a; do tier_args+=("$a"); done <"$tier_tmp/args.txt"
   reg_args=()
   if [ -f agent-registry.json ]; then reg_args=(--registry agent-registry.json); fi
   node "$support_dir/devflow-policy.mjs" resolve --policy .devflow.toml \
       ${reg_args[@]+"${reg_args[@]}"} --taskfile-dir . \
       --json ${tier_args[@]+"${tier_args[@]}"} >"$tier_tmp/resolved.json"
   ```

   When the operator explicitly selects a named run profile, include its name
   as `operator.run` in the tier-input translation. The translation passes
   `--run <name>` to the reader and keeps label provenance available for
   warnings and disclosure. Never derive that value from an issue label,
   field, or PR text. The profile's rigor, breadth, and strategy resolve as a
   bundle: a conflicting scalar operator choice is refused, while a label or
   default value may be replaced with a warning naming its source. The reader
   reports `run: <name> (source: operator)`, and disclosure names the run and
   identifies each profile axis the run decided as operator-chosen, including
   breadth when it differs from the selected rigor profile's default. Unknown
   names and profiles that do not exist in the governing policy are refused.
   A self-modifying policy is still governed by its merge-base reader and
   policy, including this option.

   Pass `--registry agent-registry.json` only when that file exists; when both
   policy and registry are absent this ordinary recipe reaches the built-in
   fallback. This guard does not apply to step 0: that path deliberately passes
   the materialized merge-base registry from its trusted closure.

   Run it from the repository root. `--taskfile-dir .` hands the reader this
   checkout's gate-target list. Without it (or `--task-targets`),
   cross-validation is indeterminate and `resolve` always exits 3, which
   would hide the one exit 3 that matters: the derived Tier's. On the step-0
   path, `--taskfile-dir` is the merge-base closure instead.
   With neither a policy file nor a requested registry, the built-in fallback
   is determinate and `resolve` exits 0 when the other checks complete.
   Any indeterminate entry, especially the derived Tier's, still stops
   resolution exactly as before. Exit 3 always stops this recipe.
   Translation and argument extraction must both succeed before `resolve`
   runs. Either failure prints a message and stops the recipe; the file-backed
   extraction preserves its exit status instead of losing it in process
   substitution. Run this block in a shell where `exit 2` stops the resolution.
   The working files live in `"$tier_tmp"`, a scratch directory
   outside the checkout, never in the worktree, where a commit could sweep
   them up.

   `tier-input.json` is `{"labels": [...], "authorized_labels": [...],
   "owner_type": "User" | "Organization",
   "fields": {"risk": …, "complexity": …}, "operator": {"rigor": …,
   "orchestration_rigor": …, "strategy": …, "run": …, "tiers": {…}},
   "pin_provenance": {"marker_trusted": …, "value_trusted": …},
   "risk_at_start": {"value": …, "actor": …, "trusted": …},
   "risk_accepted": …, "risk_decrease_confirmed": …}`. Every key is optional, and an omitted
   `authorized_labels` honors no execution-policy label. The document must be
   a JSON object. An unknown top-level key, an `operator` key other than
   `rigor`, `orchestration_rigor`, `strategy`, `run` and `tiers`, or a
   `fields` key other than `risk` and `complexity`, is a usage error (exit 2),
   never silently ignored. So is a
   missing `owner_type` on an issue carrying a `risk:*`/`complexity:*` label
   or a set field (its storage is then unknown), an `owner_type` other than
   `User` or `Organization`, and any `fields` key with `owner_type` `User`.

   `risk_at_start`, `risk_accepted`, `risk_decrease_confirmed` and
   `operator.orchestration_rigor` are schema v3 inputs (harmon-devkit#2262).
   Against any other policy they are a usage error.
   - `risk_at_start` is the issue's Risk when the orchestration started, read
     from the issue's history: a Risk value, or `none` when it had none. It
     carries the login that set it and whether that actor is trusted.
   - `risk_accepted` is the highest raise this orchestration already applied,
     beside `risk_at_start`. A later fall below it is a decrease.
   - `risk_decrease_confirmed` is the Risk the maintainer confirmed a decrease
     to, or `none` for a removed Risk. It applies only when it names the
     current Risk.
   - `operator.orchestration_rigor` is the operator's rigor for the whole
     orchestration. `operator.rigor`, the rigor for this issue, outranks it.

   Without `risk_at_start` the reader reports the start value missing,
   because it cannot then detect a decrease since the start.

   **Label conflicts are settled here, before the reader runs.**
   - `tier:pinned` with more than one unqualified `tier:<value>` is an
     ambiguous pin. No pinned Tier is passed, a `pin-ambiguous` warning names
     every value, and the pin rung is dropped: resolution continues through
     the remaining rungs (a `tier:implementer:*` label can still decide;
     otherwise the derived Tier, then the resolved rigor's profile).
   - Two `tier:<role>:*` values for one role resolve to the stronger on
     `tier_order`, and two `rigor:*` labels to the stronger on `rigor_order`;
     either conflict is disclosed.
   - A `rigor:*`/`strategy:*` label that names no `[rigor.*]`/`[strategy.*]`
     table in the policy (`--policy`) is ignored with a `*-label-unknown`
     warning, never forwarded for the reader to refuse.
   - Two `strategy:*` labels are ambiguous: the helper passes neither and
     emits a `strategy-label-ambiguous` warning (`AGENTS.md`: strategy
     conflicts are not orderable). On that warning an **interactive session
     stops and asks the operator** which strategy applies, then re-runs with
     the answer as `operator.strategy`. **Unattended automation** takes
     `default_strategy`, with the warning carried into the PR body.
   - Both Risk and Complexity are required to derive the Tier. With either
     missing, or conflicting (the helper passes the off-scale `conflict`
     value), the derived Tier is indeterminate, never guessed.
   - Ambiguity is counted over the **raw** labels: a malformed value still
     makes its family ambiguous, and is never forwarded.
4. **Disclose** (a schema v2 policy). `node "$support_dir/tier-inputs.mjs" disclose --inputs
   "$tier_tmp/tier-translation.json" --resolved "$tier_tmp/resolved.json"`
   prints one PR-body line per
   item. The first is the selections line: rigor and strategy as the reader
   resolved them, each with its source (`operator`, `label` or `default`).
   That source is read from the translation's `inputs.rigor.source` and
   `inputs.strategy.source`, never from the reader. A label-chosen and an
   operator-chosen strategy reach the reader as the same `--strategy` flag,
   so only the translation knows which it was. Use the same two fields for
   the profile announcement. Then: the implementer tier and its **source** (`pinned`, `rigor`,
   `derived`, `default`, or `operator`); every off-profile role tier; every
   companion left below the implementer, named a **pin-caused
   invariant break** where a pin set the implementer, and an **invariant
   break** with the implementer's source otherwise (disclosed, never
   corrected); every valid `tier:<role>:*`
   label a stronger rung overrode; every one the reader rejected (a retired
   or off-ladder value), named once, as rejected, with the reader's reason;
   and every other warning. Carry those lines into
   the PR body's policy disclosure verbatim.

   `disclose` reads a schema v2 resolution only; on a schema v3 result,
   which has no `roles`, it exits 2. Against a v3 policy, read the rigor
   and its source and scope from `run.rigor`, and the Risk from `run.risk`.
   Take the disclosures from `exceptions` and `warnings`.

**A policy without `[tier.matrix]`** has no derived-Tier rung, and a
classified issue's `issue_tier.status` is `indeterminate`. Whether that stops
the resolution depends on which rung decides:
- **Only when the derived rung would decide** does it make the resolution
  indeterminate: there is no operator tier, no honored pin, no
  `tier:implementer:*` label and no chosen rigor. The reader then exits 3
  with "the implementer's derived Tier cannot be computed", and the
  implementer keeps its profile tier, disclosed rather than guessed around.
- **When a stronger rung decides**, that rung applies and the reader exits 0,
  still reporting `issue_tier` indeterminate. Do not stop such a run.

A repository with **no** `.devflow.toml` at all takes the
built-in fallback. There the **derived** Tier is recorded but not applied
(`issue_tier.status` is `inert`), while a pin, a `tier:<role>:*` label and an
operator tier still apply. That is the conformance corpus's
`absent-policy-classified-issue-keeps-an-honored-pin`. Only standard rigor
and plan strategy exist there, so any other `rigor:*`/`strategy:*` label is
ignored with a warning.

## Calling it from another skill

Resolve this package relative to the calling asset's own **physical**
directory, never from a repository root — the same shape
`track-work/assets/check-issue-metadata.sh` uses for `issue-title-support`.
A **skill file** does the same thing one level up, resolving
`${CLAUDE_SKILL_DIR}` physically before appending the sibling hop:

```sh
skill_dir="$(cd "${CLAUDE_SKILL_DIR}" && pwd -P)"
support_dir="$skill_dir/../dev-flow-support/assets"
```

Either way the physical resolution comes first:

```sh
asset_dir="$(cd "$(dirname "$0")" && pwd -P)"
support_dir="$asset_dir/../../dev-flow-support/assets"
```

`pwd -P` matters, and the failure it prevents is subtle enough to be worth
spelling out. Categories are flattened on vendor, so the sibling package is two
levels up in a consumer's `.claude/skills/` tree; in harmon-devkit's own source
tree it is two levels up from `ai/skills/universal/<skill>/assets` as well, and
the `.agents/skills/<name>` dogfood entries are symlinks whose physical target
is that same source path.

A **logical** `..` there splits by resolver rather than failing cleanly:

```sh
# ls follows the link, then applies `..` — succeeds.
ls .agents/skills/review/../dev-flow-support/assets/validate-result-schemas.mjs
# node collapses `..` first, looks beside the LINK's parent — MODULE_NOT_FOUND.
node .agents/skills/review/../dev-flow-support/assets/validate-result-schemas.mjs
```

The kernel follows the symlink and then applies `..`; Node collapses `..` with
`path.resolve()` *before* touching the filesystem, so it looks beside the link's
parent instead of beside its target. Resolving physically first — `cd` then
`pwd -P` — makes every resolver agree. Consumers are unaffected either way,
because their `.claude/skills/<name>` entries are real directories; this is a
hazard of the source tree's own dogfood links, which is exactly where it would
go unnoticed.

A `.mjs` asset uses a path relative to its own file for the same reason.

## Resolving the assets from an agent file

The section above is for another skill's *script* resolving this package via
`$0` / `import.meta.url`. An **agent file** (`ai/agents/integrator.md`) has no
such anchor — it is prose run by an LLM in a shell, not a script with a
physical location of its own — so it must resolve this package's `assets/` the same way
`devflow-policy.mjs` resolves its own vendored copy: probe, in order, the
vendored skill layouts that `CLOSURE_READER_PATHS`
(`assets/devflow-policy.mjs`) carries — `ai/skills/universal/`, then
`.claude/skills/`, then `.agents/skills/` — and use the first one that exists.
This resolution assumes the current directory is the repository root — the
anchor a dispatched agent runs from — which is precisely why an agent file
cannot use the `${CLAUDE_SKILL_DIR}`-relative resolution the rest of this file
uses: it has no skill directory of its own to be relative to. An agent file
that needs this package's `assets/` directory names this rule by section title
and file instead of re-enumerating the layouts, and sets it once:

```sh
for c in ai/skills/universal/dev-flow-support/assets .claude/skills/dev-flow-support/assets .agents/skills/dev-flow-support/assets; do
    [ -d "$c" ] && { DEV_FLOW_SUPPORT="$c"; break; }
done
[ -n "${DEV_FLOW_SUPPORT:-}" ] || { echo "dev-flow-support assets not found (looked in: ai/skills/universal/dev-flow-support/assets, .claude/skills/dev-flow-support/assets, .agents/skills/dev-flow-support/assets)" >&2; exit 2; }
```

Keep this candidate list in the same order as `CLOSURE_READER_PATHS` in
`assets/devflow-policy.mjs` — that array is the reference order the reader
uses; this snippet is a derived copy, not a second source of truth, and must
be updated if that array's order or membership changes.

## Schemas

`ai/schemas/` in harmon-devkit remains the authoring source of truth: its
README, its conformance fixture corpus, and Foreman's reference all point
there. `assets/schemas/` is a byte-identical copy that travels with the
package, so a consumer that vendored only skills still has the schemas its
vendored validators default to. `task test:schema-parity` fails the build when
the two diverge.

A consumer that *also* wants the schemas at a stable top-level path may add the
optional `schemas:` block to its `.skills-sync.yaml`; it is not required, and
this package does not depend on it.

### Stage outcome contract

`stage-outcome.schema.json` and the byte-identical authoring copy
`ai/schemas/stage-outcome.schema.json` define the immutable result returned by
a stage primitive. The `stage-outcome` validator kind checks its structure.
`assets/lib/stage-outcome.mjs` maps each documented review and integration
primitive exit code to one of the seven outcomes and its typed `next_action`.
One table owns every mapping: an unknown primitive or exit is always a
`terminal-blocker`, and every fixed `progress` row declares its own
continuation stage. The run-dependent rows, `record-pass.sh` exits 0, 20, and
25 and `push-fix-round.sh` exit 0, take a validated contextual stage instead.
The mapper reports retryability only while its caller-supplied,
validated attempt remains below the row's maximum; a spent bound becomes a
terminal blocker and an over-budget retry is rejected by the validator.
`push-fix-round.sh` exit 4 cannot tell a landed, an absent and an indeterminate
push apart, so before retrying the owner reconciles the attempt and uses a new
event id for the replacement push.

The drive-cycle rows derive from the cloud-review checker rows, so shared
exits cannot diverge. The driver consumes only carry's exit 17; pending and
transient-read outcomes can propagate after a successful carry, and reserve
exit 18 remains retryable. In
particular, `record-pass.sh` exit 21 requests judgment, exit 22 blocks a capped
stage that requires escalation, exits 23 and 24 remain non-terminal, and exit
25 advances a clean or disabled capped stage. `promote.sh` exit 12 continues
integration for a fresh readiness audit rather than claiming a completed handoff. Promotion
exits 10, 15, and 16 are terminal blockers, not approval requests. Completeness
tests read each primitive's documented exit list and reject both missing and
extra table rows; the mapper never changes primitive exit codes or performs a
stage transition.

`advance-to-integration.sh` is itself mapped there: exits 0, 10 and 11 continue
integration with a detail naming the next step (`drive-codex-cycle.sh` after CI,
`drive-codex-cycle.sh` now under a with-push trigger order, or no cycle when
`lib/integration-finder-requirements.mjs` `codexRequired` is false); exit 4 requests judgment
because a confidence stage is still owed, no advance verdict binds the captured
head, or the head moved since the gates ran; and exits 2, 3 and 5 are terminal
blockers for an indeterminate step, a blocked security step (a dirty or moved
checkout, no `pre_pr` gate, or a gate that did not pass), and a draft that
could not be published or verified.

`integrate/assets/drive-handoff.sh` is mapped there too. It drives the owner
half of an integrator pass: validate the bounded result, retain it, record a
supplied adjudication, publish the round's evidence and render the PR body;
with `--promote`, it also evaluates `readiness-gate.sh`, catches a behind draft
up through `update-branch.sh` (with fresh CI via `settle-wait.sh checks` and
eligible Codex verdict carry via `check-codex-cloud-review.sh carry`), and
promotes only through `promote.sh`.
Exit 0 continues integration once those writes are current (or, under
`--promote`, when a catch-up needs a new review cycle or integrator pass, or
`promote.sh` exit 12 asks for a fresh `promoted` audit). Exit 20 reports
`handoff-complete` only when `promote.sh` exits 0. Exit 10 requests judgment
because the retained result's findings have no recorded adjudication; the
outcome's evidence names each finding.
Exits 11 and 12 carry the integrator result's own `wait` and `retry` actions
unchanged (or `wait` with event `CI checks on <head>` under `--promote` when CI
checks are still pending on catch-up or at `readiness-gate.sh`; pass
`--retry-catchup` under `--promote` only after inspecting GitHub when an
unresolved catch-up left the PR head unmoved). A command timeout also exits 12, with the driver's own
retry key (`drive-handoff.sh:12`) and the timed-out command in the detail (except
a `promote.sh` timeout or signal, which reports exit 14 — remote state unknown,
terminal blocker). If a helper leaves a stale lock, the detail names it and
explains how to recover. A timeout stops the command's process group. Before the
run and head bind, a command timeout writes the diagnostic to stderr with no stdout.

The driver forwards SIGINT, SIGTERM and SIGHUP to the command's process group,
then exits by the received signal with no outcome on stdout. A detached
watchdog owns the command group and sends SIGKILL immediately when the driver's
lifeline closes, with up to one second to drain the command's pipes. The watchdog
reports each launched PGID to the driver, which SIGKILLs the group on an
unexpected watchdog exit and exits 2 with
`command watchdog exited unexpectedly`.
When a command returns, the watchdog makes a best-effort attempt to kill any
background jobs still in that command's process group. A descendant that
leaves the group and a write already in flight are outside that guarantee
([harmon-devkit#2159](https://github.com/evanharmon1/harmon-devkit/issues/2159)).
A watchdog killed during a command's launch, or killed together with the
driver, can leave that command's group running.

Exits 2, 13 and 14 are terminal blockers for a failed or
indeterminate step, a result that is not a handoff (blocked, a stop, no
collection record, or a duplicate wakeup) and a head or review activity that
moved since the result's final snapshot. A judgment is requested only for a
result the driver has retained and whose adjudication is not yet recorded:
for a findings result the receipt cannot admit, and once an incomplete
result's adjudication is recorded, exits 11, 12 and 13 name what its
collection still owes instead. The table
fixes each exit's outcome class; the driver supplies the specific
`next_action`: the result's own, what the collection still owes, or the stop
reason.

The outcome-to-lane projection is: `progress`, `waiting`, and `retryable` →
`working`; `judgment-needed` → `decision-request`; `approval-blocked` and
`terminal-blocker` → `blocked`; `handoff-complete` → `handoff`. The outcome
schema carries a run ID and generation, current head, and evidence references;
the lane status remains a separate mutable signal. For a `judgment-needed`
result, copy `next_action.question` to lane-status `request_id` only when it
contains no carriage return or line feed and at least one non-whitespace
character; otherwise the consumer projects `blocked`.

## Per-reviewer integration settings

Keep `finders = ["codex-cloud"]` for ID-only configuration. To declare reviewer
settings, use `[stage.integration].finder` as an array of inline tables (the
portable TOML subset does not support array-of-tables headers). Each entry has
an `id`; its ID joins the existing `finders` list once, preserving slot identity.
Resolved settings live in `stages.integration.finder`; the ID list remains
`stages.integration.finders` for existing consumers.

Supported fields are `trigger` and `trigger_incremental` (nonempty comment
bodies), `budget` (nonnegative total per PR; absent means unspecified), `gates`
(boolean), and `carry` (`identity`, `identity-or-incremental`, or `fresh`).
`rounds = N` means the first N rounds; `rounds = { full = [1], incremental =
[2, 3] }` declares distinct positive rounds by mode. `completion` is a table
with `kind` (`review`, `comment`, `reaction`, or `workflow`) and a positive
trusted `actor_id`. A review permits only those two fields; a comment also
requires `body`, a reaction requires `reaction`, and a workflow requires
`workflow` and `conclusion`. Fields from another kind are refused. All signal
strings must be nonempty. A gating reviewer cannot have budget zero. Declared
rounds must fit the budget; an advisory reviewer explicitly disabled with
`gates = false, budget = 0` may retain its schedule. Incremental rounds or
`carry = "identity-or-incremental"` require `trigger_incremental`. These settings describe reviewer
policy; they never establish that a review completed or authorize a trigger.
Consumers still owe head binding, actor verification and the readiness gate.

Repository settings resolve first. For a per-PR change, the trusted caller
records the operator instruction in the run, then supplies its JSON projection
through `--finder-overrides <file>` and `--run-id <run-id>` (library:
`opts.finderOverrides` and `opts.runId`):
`{ "run_id": "run-123", "instruction": "Operator: cap Claude at one review",
"finders": [{ "id": "claude", "budget": 1, "rounds": 1, "gates": false }] }`.
The reader checks the instruction's `run_id` against the run ID the caller passes. Integration IDs
configured by the repository or added with `--add-finder` may be overridden;
additions resolve before overrides. The reader rejects an override that makes
an actor listed in `expected_activity.notices` a gating reviewer. Omitted fields inherit;
nested `rounds` and `completion` tables replace the whole field. The resolver
retains the instruction and its `instruction_sha256` as `finder_overrides`,
and the repository settings as `finder_repository`. `validateResolvedPolicy`
replays that baseline and the disclosed override, refusing any effective setting
difference not covered by the disclosure or any instruction digest mismatch.
These checks establish that the projection is internally consistent with its
disclosure and matches the caller-supplied run ID; they do not bind it to a
recorded run. Binding the projection to that recorded run is the caller's job:
the caller must validate the projection, compare `policy.run_id` with the actual
run ID, verify the operator instruction and retain it in that run before use;
run IDs and instruction text alone are not proof of authority. Labels, issue
text and PR text are never override sources. The merge-base policy/reader rule
still applies; an older governing reader that lacks the new flag must refuse.
Template-owned schema and registry definitions arrive through harmon-init;
this package's independent finder fixtures do not replace those definitions.

## Recorded stage labels

`assets/stage-labels.mjs` projects the committed run and owning slate state onto
the issue and all open same-repository delivery PRs. `run-record.mjs` calls it
after a transition, PR binding or terminal write; `plan-revise.mjs handoff`
calls it after committing handoff. The record write succeeds independently of
GitHub. Retry a warning with `node <support-dir>/stage-labels.mjs reconcile
--record <record-directory>`; read back its exit status before reporting repair.

The furthest recorded stage determines one of `stage:implement`,
`stage:challenge`, `stage:review`, `stage:security`, `stage:integration`.
Kickoff and claim have none. Implement/verify fix transitions retain the furthest
stage; `fixing` marks implement after a confidence stage, and `verifying` marks
any verify transition. The next transition replaces activity. Passed handoff
and terminal outcome clear both families. Lifecycle park/promote/close clears
them too. `stage:integration` stays through remediation and pull-back. See the
canonical label lifecycle table for coexistence.
