# Label lifecycle

This is the canonical transition table for the [PR lifecycle ADR](../decisions/2026-10-23-pr-lifecycle-handoff-check-and-merge-queue.md)
and [fleet runs](../decisions/2026-10-26-fleet-standardization-runs.md).
The [glossary](../glossary.md) defines the terms; this page owns label events,
writers, object scope and coexistence. All label names are lowercase.

## Transition table

| Label | Adding event | Removing event | Writer skill | GitHub object | Never coexists with | Asset |
|---|---|---|---|---|---|---|
| `claim:*` (`claim:<harness>` in the ADR) | A verified claim starts, draft publication mirrors the active claim onto the newly opened draft PR, or real work resumes on a draft (including pre-handoff integration fix rounds). The actual vocabulary is `claim:<family>[:<model>]`, resolved from the host identity. | The delivery PR passes the handoff check (released **before** promotion: whether remaining parked or moving to queue-head promotion); terminal close or abandonment releases the remaining claim record and assignee. | `/claim` starts or resumes (mirroring active claim labels onto open draft same-repo delivery PRs and verifying both by re-reading; at draft publication, `/orchestrate` runs `plan-revise.mjs bind-pr` then idempotent `lifecycle-labels.sh claim --pr <P>`, which takes `claim-transaction.sh`'s exact-record resume path without recording a new claim); **release runs before promote**: orchestrated runs release via `plan-revise.mjs handoff` (after verifying current passing handoff-check gate evidence), and standalone/solo runs release via `lifecycle-labels.sh park` (then `promote.sh` promotes and removes `parked`), while `close` releases at terminal close — `plan-revise.mjs handoff` and `lifecycle-labels.sh` (`park`, `close`) share the canonical `{repo, issue, branch}` idempotency key and release both the issue and open (or `--pr`-named) same-repo delivery PRs through `track-work/assets/release-claim.sh` (`lifecycle-labels.sh promote` refuses while `claim:*` remains); `/track-work` owns terminal release. | Issue and open draft same-repo delivery PR(s) if present | `parked`, `merge-ready` | `track-work/assets/lifecycle-labels.sh` (`add`: `claim`, `resume`, `fix-round` via `claim/assets/claim-transaction.sh`; `remove`: `park`, `close` via `track-work/assets/release-claim.sh`) |
| `slated` | An issue enters an orchestrator plan revision; a comment names the session and slate. | The issue leaves the plan, the slate closes, or the issue closes. | `/orchestrate` | Issue only | None; membership is independent of state and ownership. | `dev-flow-support/assets/plan-revise.mjs` (outside `lifecycle-labels.sh`) |
| `parked` | A non-head delivery PR passes the handoff check and waits in the merge queue as a draft. | It reaches the queue head and is re-checked for promotion, leaves the queue, resumes work, or closes. | `/orchestrate` | Both issue and delivery PR | `claim:*`, `merge-ready`, `blocked`, `stage:implement`, `stage:challenge`, `stage:review`, `stage:security`, `stage:integration`, `fixing`, `verifying` | `track-work/assets/lifecycle-labels.sh` (`add`: `park`; `remove`: `promote`, `unpark`, `resume`, `close`) |
| `merge-ready` | The queue head passes the live handoff check and is promoted; reapply only after a new live check passes. | Any late review, red required CI or base move invalidates readiness; also remove on return to draft or terminal close. | `/orchestrate` | Both issue and delivery PR | `claim:*`, `parked`, `blocked`, `stage:implement`, `stage:challenge`, `stage:review`, `stage:security`, `stage:integration`, `fixing`, `verifying` | `track-work/assets/lifecycle-labels.sh` (`add`: `promote`; `remove`: `unpromote`, `resume`, `close`) |
| `blocked` | Progress requires a human decision or input, named in a comment; the delivery PR stays draft. | The named blocker is resolved, work is abandoned, or the issue or delivery PR closes. | `/orchestrate` | Issue and delivery PR when one exists | `parked`, `merge-ready` | `track-work/assets/lifecycle-labels.sh` (`add`: `block`; `remove`: `unblock`, `close`) |
| `stage:implement` | Run first reaches implement; initial verify maps to implement. Fix rounds retain the furthest stage reached. | A later stage is reached, the handoff check passes, or the run terminates. | `/implement`, `/review`, `/integrate`, `/orchestrate` via the recorded transition | Issue and every open same-repository delivery PR | `parked`, `merge-ready`, `stage:challenge`, `stage:review`, `stage:security`, `stage:integration` | `dev-flow-support/assets/stage-labels.mjs` (projection; lifecycle cleanup: `park`, `promote`, `close`) |
| `stage:challenge` | Run first reaches challenge; initial verify maps to implement. Fix rounds retain the furthest stage reached. | A later stage is reached, the handoff check passes, or the run terminates. | `/implement`, `/review`, `/integrate`, `/orchestrate` via the recorded transition | Issue and every open same-repository delivery PR | `parked`, `merge-ready`, `stage:implement`, `stage:review`, `stage:security`, `stage:integration` | `dev-flow-support/assets/stage-labels.mjs` (projection; lifecycle cleanup: `park`, `promote`, `close`) |
| `stage:review` | Run first reaches review; initial verify maps to implement. Fix rounds retain the furthest stage reached. | A later stage is reached, the handoff check passes, or the run terminates. | `/implement`, `/review`, `/integrate`, `/orchestrate` via the recorded transition | Issue and every open same-repository delivery PR | `parked`, `merge-ready`, `stage:implement`, `stage:challenge`, `stage:security`, `stage:integration` | `dev-flow-support/assets/stage-labels.mjs` (projection; lifecycle cleanup: `park`, `promote`, `close`) |
| `stage:security` | Run first reaches security; initial verify maps to implement. Fix rounds retain the furthest stage reached. | A later stage is reached, the handoff check passes, or the run terminates. | `/implement`, `/review`, `/integrate`, `/orchestrate` via the recorded transition | Issue and every open same-repository delivery PR | `parked`, `merge-ready`, `stage:implement`, `stage:challenge`, `stage:review`, `stage:integration` | `dev-flow-support/assets/stage-labels.mjs` (projection; lifecycle cleanup: `park`, `promote`, `close`) |
| `stage:integration` | The run reaches integration or review entry; fix rounds retain the stage. | The handoff check passes or the run terminates. | `/integrate` and the recorded transition | Issue and every open same-repository delivery PR | `parked`, `merge-ready`, `stage:implement`, `stage:challenge`, `stage:review`, `stage:security` | `dev-flow-support/assets/stage-labels.mjs` (projection; lifecycle cleanup: `park`, `promote`, `close`); `track-work/assets/lifecycle-labels.sh` (`review-entry`) |
| `fixing` | Recorded implement transition after entering challenge or a later stage. | The next recorded transition, passed handoff or terminal close. | `/implement`, `/review`, `/integrate`, `/orchestrate` via the recorded transition | Issue and every open same-repository delivery PR | `parked`, `merge-ready`, `verifying` | `dev-flow-support/assets/stage-labels.mjs` (projection; lifecycle cleanup: `park`, `promote`, `close`) |
| `verifying` | Recorded verify transition (including the first verify). | The next recorded transition, passed handoff or terminal close. | `/implement`, `/review`, `/integrate`, `/orchestrate` via the recorded transition | Issue and every open same-repository delivery PR | `parked`, `merge-ready`, `fixing` | `dev-flow-support/assets/stage-labels.mjs` (projection; lifecycle cleanup: `park`, `promote`, `close`) |

**Working is not a label.** Working is the issue's `claim:*` marker (mirrored
on open draft same-repo delivery PRs — at draft publication via `plan-revise.mjs
bind-pr` followed by idempotent `lifecycle-labels.sh claim --pr <P>`), not a
second `working` label. Working lanes count toward `max_parallel_agents`, and a
draft PR retains both its active claim and Working slot until passing handoff
check.
The **in-flight set** is issues carrying `claim:*` **or an open delivery PR**,
counted once per issue toward `max_in_flight`, including parked and promoted
PRs. `slated` marks slate membership only: it is not a state, not ownership,
and counts toward no ceiling. It alone does not exclude an issue from the
Agent queue; `/claim` reports slate membership without treating it as a claim
conflict. An open delivery PR independently excludes an issue from that queue.

A passed parked draft or queue head stays orchestrator-owned until merge or
close. Catch-up and re-check upkeep do not re-add a claim. Actual resumed work
returns a promoted PR to draft before reclaiming. Base movement removes
`merge-ready` during the live check; the PR may remain promoted unless its new
head owes review. These are the ADR's transitions, not new states.

## Executable write inventory

`/claim` applies ownership, never a lifecycle state label. The only claim
machinery is `claim/assets/claim-transaction.sh`,
`claim/assets/resolve-claim-label.sh` (read-only plan resolver), and
`track-work/assets/release-claim.sh`. The claim machinery adds claim labels and releases them on close.
`/integrate` releases the chain-owned claim labels at handoff-check pass
**before** promotion — orchestrated runs through `plan-revise.mjs handoff`
and standalone/solo runs through `track-work/assets/lifecycle-labels.sh park`
(shared through `track-work/assets/release-claim.sh` under the `{repo, issue,
branch}` idempotency key), releasing the issue claim together with its delivery
PR mirrors and re-reading both rather than invoking raw `gh issue edit
--remove-label` writes; after release (or `park`), `promote.sh` promotes and
its `lifecycle-labels.sh promote` event removes `parked` and applies
`merge-ready` (`lifecycle-labels.sh promote` never releases `claim:*` and
refuses if any `claim:*` label remains); reconciling the
remaining `#1988` multi-branch PR scope is tracked in
[#1988](https://github.com/evanharmon1/harmon-devkit/issues/1988). A missing or unreadable record leaves labels
untouched; already-absent labels are skipped and successful writes are verified
by re-reading the issue. Release removes only proven
chain-owned labels; restoration of a displaced claim follows the parsed record.
Legacy `agent:*` aliases remain supported by that same machinery.

The table below inventories **existing executable sites**, not permission to
add new lifecycle transitions. Paths are relative to `ai/skills/universal/`;
operands are literal source expressions. Dynamic claim operands must be resolved and
validated by the named machinery. Filing labels are caller-supplied metadata
validated by the issue-metadata preflight, not additional lifecycle authority.
`needs-triage` is filing metadata, not a lifecycle state.

| Asset | Operation | Source operand | Label vocabulary |
|---|---|---|---|
| `claim/assets/claim-transaction.sh` | `--add-label` | `"$claim_label"` | `claim:*`, `agent:*` |
| `claim/assets/claim-transaction.sh` | `--add-label` | `"$model_label"` | `claim:*` |
| `dev-flow-support/assets/plan-revise.mjs` | `--add-label` | `slated` | `slated` (2 sites) |
| `dev-flow-support/assets/plan-revise.mjs` | `--remove-label` | `slated` | `slated` |
| `dev-flow-support/assets/stage-labels.mjs` | `--add-label` | `label` | `stage:implement`, `stage:challenge`, `stage:review`, `stage:security`, `stage:integration`, `fixing`, `verifying` |
| `dev-flow-support/assets/stage-labels.mjs` | `--remove-label` | `label` | `stage:*`, `fixing`, `verifying` |
| `track-work/assets/release-claim.sh` | `--remove-label` | `"$l"` | `claim:*`, `agent:*` |
| `track-work/assets/release-claim.sh` | `--add-label` | `"$restore_displaced"` | `claim:*`, `agent:*` |
| `track-work/assets/clear-stage-integration.sh` | `--remove-label` | `"$label"` | `stage:integration` |
| `track-work/assets/lifecycle-labels.sh` | `--add-label` | `"$add_label"` | `parked`, `merge-ready`, `stage:integration`, `blocked` |
| `track-work/assets/lifecycle-labels.sh` | `--remove-label` | `"$remove_label"` | `parked`, `merge-ready`, `blocked`, `stage:implement`, `stage:challenge`, `stage:review`, `stage:security`, `stage:integration`, `fixing`, `verifying` |
| `track-work/assets/file-review-finding.sh` | `--label` | `"$label"` | Caller-supplied lowercase filing metadata (validated by the issue-metadata preflight). |
| `track-work/assets/file-review-finding.sh` | `--label` | `needs-triage` | `needs-triage` |
| `track-work/assets/file-review-finding.sh` | `--add-label` | `needs-triage` | `needs-triage` |

There are currently no executable label writes in orchestrate or integrate
assets, and no REST label mutation calls in these four asset trees. The
conformance test enumerates the trees rather than trusting that absence.
Event-causing callers delegate through `track-work/assets/lifecycle-labels.sh`
(omitting `--skip-cross-repository` refuses explicit cross-repository PRs with exit `1`; passing `--skip-cross-repository` emits a one-line `NOTE:` on stderr and exits `0` without writes):

- `integrate/assets/drive-codex-cycle.sh` invokes `lifecycle-labels.sh review-entry --skip-cross-repository` when posting a `@codex review` trigger.
- `integrate/assets/promote.sh` passes `--skip-cross-repository` when rehearsing `lifecycle-labels.sh promote --check` before `gh pr ready` (refusing while `claim:*` remains on the issue or any delivery PR), verifies a fresh `readiness-gate.sh promoted` pass after recording promotion and applies `lifecycle-labels.sh promote` (removing `parked` and adding `merge-ready`), and withdraws `merge-ready` via `lifecycle-labels.sh unpromote --skip-cross-repository` on gate or post-label failures.
- `integrate/assets/update-branch.sh` invokes `lifecycle-labels.sh unpromote --skip-cross-repository` on a same-repository promoted PR before sending the update-branch request (refusing before any mutation if the issue cannot be resolved or `unpromote` fails), and skips the promoted-PR label block with a `NOTE:` on cross-repository fork PRs.
- `claim/assets/claim-transaction.sh --approve-review-pullback` invokes `lifecycle-labels.sh fix-round` when open delivery PRs exist; the integration stage remains present.

The non-write preflight helper `metadata+=(--label "$label")` in
`track-work/assets/file-review-finding.sh` is inventoried separately from the
`create+=(--label "$label")` write. Each inventory row accounts for one site
unless its count is stated.

### Terminal stage cleanup

`stage:integration` remains present through integration fix rounds and claim pull-back; a claimed draft in integration is normal. Review-clear and fix-round do not remove it, so a sibling stage no longer refuses a fix-round.

`track-work/assets/clear-stage-integration.sh --repo OWNER/NAME --issue N [--pr N] [--branch BRANCH]` clears selected terminal deliveries and retains the issue marker while a discoverable open same-repository sibling delivery carries it. Discovery uses closing links and the recorded branch. A Refs delivery on another branch is not discoverable. The helper verifies each removal; `STAGE-INTEGRATION-RETAINED` reports issue retention.

`lifecycle-labels.sh close` with `--pr` and `--branch` also finishes a merged delivery whose claim was already released: where the older handoff proof holds, it goes on as before; otherwise it proves the claim, the release and the merge belong together, or refuses without a write (`release-claim.sh --reconcile-merged`).

**The `queue` label belongs to Queuekeeper, not to this table.** Where a
repository merges through Queuekeeper, a maintainer adds `queue` to a ready pull
request as their approval, and removes it to stop the merge; Queuekeeper reads
it, then tests and merges the pull request. It leaves the label in place after
the merge. No asset here adds, removes or checks `queue`, and `close` keeps it.
On an open pull request it means approved and waiting. On a merged one it only
records that past approval: it is neither pending work nor a failed cleanup.

### Lifecycle label audit

`track-work/assets/label-lifecycle-audit.mjs --repo OWNER/NAME [--slate SLATE]`
is a read-only audit of open slated or claimed issues and their delivery PRs.
It reads `never-coexist` pairs and mirrored/managed state labels from
`track-work/assets/lifecycle-labels.sh --rules-json`, reports violations as a
JSON array naming `{repo, object, labels, class}` (exiting non-zero when any
violation exists), and writes nothing to GitHub. It compares stage and activity
labels on every open same-repository delivery PR and uses the claim branch for
the other mirror checks. Repairing reported violations remains a transition
through `lifecycle-labels.sh` or a human decision.

### Retained lanes and Working capacity

Handoff releases the lane's Working slot and removes its `claim:*`, while its
session, tab, panes, worktree and branch remain idle. A parked or blocked lane's
pane or tab may close only where the repository's own `AGENTS.md` permits it at
a passing handoff (`orchestrate` § Orchestrator autonomy contract); where
`AGENTS.md` still requires the session to stay alive, it stays. Closing a pane
retains the worktree and branch. An open delivery PR still
counts toward `max_in_flight`. Every code-change round returns to the existing
session, after admission under `max_parallel_agents`; a held open-PR fix takes
the next free Working slot before a new dispatch. The claim returns for that
round, and another passing handoff check releases the slot again. Only lane
teardown after merge removes its worktree. Closing a PR
without merging still needs maintainer approval for teardown. A fresh run
record does not require a fresh session; replace a session only if it is gone.

### Recorded stage projection and recovery

`stage:*` shows the furthest stage entered; `fixing` and `verifying` show the
current activity. Kickoff and claim carry none. Stage and activity labels coexist
through fix rounds until handoff.
The run writer commits and validates the record before best-effort projection.
GitHub failures warn and leave the record intact. `plan-revise.mjs handoff`
projects after committing the passed handoff; lifecycle `park`, `promote` and
`close` also clear stage and activity labels before applying readiness labels.

Repair a failed write with `node <support-dir>/stage-labels.mjs reconcile --record
<record-directory>`. It reads the current owning slate revision and run, refuses a
run no longer owning a current lane, and refuses obsolete cleanup if a live
replacement owns the issue in another slate. It discovers open same-repository
closing-linked, bound and branch-matching delivery PRs (including Refs PRs),
then refreshes issue and PR state with their labels when applying and verifying
changes. Before a PR exists, it updates only the issue. Re-run after draft
binding so the new delivery gets its mirror. No project-board field is involved.
