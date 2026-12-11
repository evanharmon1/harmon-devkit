# Batch landing

Date: 2026-12-04

## Status

Proposed. The maintainer agreed the model in the design session of
2026-12-04. It is implemented by the milestones that follow
[specs/dev-flow-v3.md](../../specs/dev-flow-v3.md), and it amends the
[PR lifecycle, handoff check and merge queue](2026-10-23-pr-lifecycle-handoff-check-and-merge-queue.md)
record when it is accepted. Until then that record governs.

## Context

Every lane branches from the default branch and opens its own PR into it. The
default branch requires each PR to be current with it, and a dependent issue
waits for its prerequisite's human merge.

Measured on ponderousdev/omator over 185 PRs (2026-11-16 to 2026-12-04):

- 31% of PRs sat parked for a median 3.8 hours.
- PRs were caught up with the default branch 1.59 times each on average, and
  52% of heavy CI minutes ran on catch-up heads.
- The Preview workflow took 48% of CI wall-minutes, on every push.
- `merge-ready` to merge took a median 5 minutes, so the human merge is not
  what holds PRs back.

Constraints:

- GitHub's native merge queue is unavailable on both measured repositories.
- Every omator merge to the default branch deploys to production.
- The maintainer reads a diff on about 1–2% of PRs. The merge is an
  authorization, and it must stay a human act.
- omator tried a long-lived `milestone/**` branch once. It lived for more than
  a week, every unit was merged by hand, and it landed as one 59,545-line
  commit that nobody could review.

## Decision

### Agent work lands in batches

A batch is a short-lived branch created from the default branch tip. Each
issue's lane branches from the batch and opens a lane PR into it. The
orchestrator squash-merges a lane PR when its checks are green and its
findings are settled. The batch reaches the default branch as one batch PR,
merged by the maintainer with a rebase merge, so the default branch receives
one commit per lane PR.

### The two pull requests do different jobs

- A lane PR carries the per-issue review and a small CI run. It is not kept
  current with the batch.
- A batch PR carries everything deterministic once (full build, security,
  Preview, end-to-end tests), strict currency with the default branch, and
  one deep review that looks across the issues.

### Agents merge into batches and nowhere else

The orchestrator may merge a PR whose base matches `batch/**`. A lane never
merges. Only a human merges into the default branch, in every configuration.
The ruleset, permission, hook and constitution changes this needs are each
made as their own explicit, approved step.

An approval requirement alone does not deliver that: today a bot credential
can merge a PR once a human has approved it. So the default branch also gains
a server-side restriction on who may merge, and agents merge only through a
broker, and only into a batch. The broker runs only under an identity the
server refuses on the default branch. A session under the maintainer's own
login cannot be told apart by the server, so the agent there does not merge
into a batch at all: the maintainer merges, or the orchestration runs under a
bot identity. The spec states the properties.

### A batch cannot change its own rules

Every governing input of a batch and its lanes (policy, registry, policy
reader, review guidelines, finder prompts, gate and scanner configuration) is
read from the batch's governing commit, which is always on the default
branch and is inherited when one batch is stacked on another. A lane's merge
base is the batch, which holds agent-merged changes no human has authorized,
so the v2 merge-base rule would let one lane lower the gates for the rest.

### Batches are bounded

Target 5 issues and 24 hours; hard caps 15 issues and 72 hours; a
critical-Risk issue lands alone. One filling batch per orchestration by
default. A batch at its target keeps filling while a sealed batch is still
waiting ahead of it.

### An issue is complete on the default branch

From its lane merge until the batch lands, the open issue carries `batched`.
It closes when its commit reaches the default branch, through the closing
keyword in that commit.

### A batch is never rewritten

When the default branch moves or an issue must be removed, the batch is
rebuilt on a fresh branch by replaying its commits. A replayed commit that is
byte-identical keeps its review; one that needed conflict resolution owes a
new one. No batch lands holding an issue whose prerequisite is not on the
default branch, in the same batch, or in a batch ahead of it, so removing an
issue removes its dependents from every open batch. A rebuilt batch owes full
CI and its deep review again. A lane PR that moves to a rebuilt batch must
contain only that lane's own changes, by replaying the lane onto a fresh
branch where a catch-up would bring removed changes back. Its earlier
verdicts carry only when its diff is byte-identical.

> **Amended 2026-12-11 by the #2270 spike.** When the default branch moves, a
> sealed batch created from the default branch, with an open batch PR, is
> caught up with GitHub's update-branch where that is clean, and rebuilt only
> on a conflict or `rebaseable: false`. Still-filling and stacked batches, and
> every removal, keep the rebuild above. The scoped rule is in
> [specs/dev-flow-v3.md](../../specs/dev-flow-v3.md) § "When the default
> branch moves"; the evidence is in
> [docs/research/2270-rebase-merge-after-catch-up.md](../research/2270-rebase-merge-after-catch-up.md).
> The text above is kept as decided.

### A merged lane PR is still watched

The orchestrator watches every PR in a batch's lineage until the batch lands:
lane PRs, fix PRs, and any lane PR or batch PR a replay or rebuild
superseded. A late finding on any of them fails the batch handoff check until
it is settled. A batch with no issues in it is retired, whether a removal
emptied it or it reached a limit with nothing merged.

### Alternatives rejected (the explicit "not")

- **Not a cloud merge queue.** The native queue is unavailable, and the
  third-party queues solve unrelated contributors. Here one orchestrator
  already knows the whole slate, its dependencies and its file surfaces.
- **Not dropping the strict rule.** A merged tree that was never tested would
  deploy to production.
- **Not one squash commit per batch.** It loses per-issue history, per-issue
  release notes and the ability to revert one issue.
- **Not a long-lived integration branch.** Milestone 14 showed what that
  becomes without a size limit, an age limit and agent merges.
- **Not agent merges into the default branch.** The human merge is the one
  control that does not depend on the agents being right.
- **Not several filling batches by default.** Each open batch pays for full
  CI and owes a catch-up when another lands, which recreates the pile-up one
  level up.

## Consequences

- A dependent issue starts as soon as its prerequisite is in the batch.
- Full CI, Preview and the production deploy run once per batch.
- One human merge lands several issues. A defect found after landing may need
  one issue's commit reverted rather than a PR.
- The batch PR is larger than any PR today. The size and age limits, the deep
  review and the exceptions report are what keep it trustworthy.
- About a dozen places in the tooling assume one issue, one branch, one PR
  into the default branch. The spec lists them.
- Consumer workflows have to run for PRs into `batch/**`, and the release
  guards have to judge each commit a rebase merge will land.
- The merge queue in the 2026-10-23 record keeps its name and orders batch
  PRs.
