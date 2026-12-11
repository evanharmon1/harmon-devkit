# Spec: Dev flow v3

- **Status:** Draft
- **Owner:** Evan Harmon
- **Date:** 2026-12-04
- **Related:** [Dev flow v2 spec](dev-flow-v2.md),
  [workflow diagrams](../docs/dev-loop/dev-flow-v3.md),
  [batch landing ADR](../docs/decisions/2026-12-04-batch-landing.md),
  [policy scopes ADR](../docs/decisions/2026-12-04-policy-scopes-rigor-and-tier.md),
  [gate cadence ADR](../docs/decisions/2026-12-04-gate-cadence.md),
  [PR lifecycle, handoff check and merge queue ADR](../docs/decisions/2026-10-23-pr-lifecycle-handoff-check-and-merge-queue.md),
  [docs/glossary.md](../docs/glossary.md),
  [docs/product/domain.md](../docs/product/domain.md).

This spec is the umbrella for a revamp of the dev flow. It records what was
decided in the design session of 2026-12-04 and what each part must do. It
does not change any behavior by itself: until an implementing issue lands, the
v2 flow in `AGENTS.md`, `.devflow.toml` and the stage skills is what runs.

## Problem / Why

The v2 flow was measured on two repositories: 45 merged PRs in harmon-devkit
(2026-11-24 to 2026-12-04) and 171 runs across 185 PRs in ponderousdev/omator
(2026-11-16 to 2026-12-04). omator is the highest-priority consumer, and where
the two repositories disagree, omator decides.

**Landing is where the time and the CI money go.**

- Every lane branches from the default branch and opens its own PR into it. A
  dependent or overlapping issue waits for its prerequisite's human merge.
- The default branch requires every PR to be current with it. On omator, 31%
  of PRs sat parked for a median 3.8 hours, PRs were caught up 1.59 times each
  on average, and 52% of heavy CI minutes ran on catch-up heads. In
  harmon-devkit, 54 of 103 PR CI runs were catch-ups and 53% of first CI runs
  were cancelled by one.
- The human merge is not the bottleneck: `merge-ready` to merge is a median
  5 minutes on omator and 12 minutes in harmon-devkit.
- omator's Preview workflow (deploy plus end-to-end tests) takes 48% of CI
  wall-minutes, runs on every push, and is not a required check.

**The local loop repeats expensive work.**

- A fix round runs `task verify` twice: once in the implementer and again in
  the push broker. One fix round has a median of 1.39 hours in harmon-devkit.
- The first CI run on a PR failed on 0 of 45 harmon-devkit PRs and 9% of
  omator PRs, so most of that local verification repeats what CI proves.
- Challenge rounds find real defects late (confirmed P1s by round on omator:
  61, 19, 10, 2, 1). Review rounds after the first confirmed no P1 in 100
  rounds across both repositories. The maintainer chose to keep review rounds
  as they are.

**The flow ships defects it already knew about.**

- About 4 unknown defects escaped per 100 feat and fix PRs on omator, with no
  reverts. About 30 per 100 came back as a fix for a finding the introducing
  PR's own review had deferred.
- omator's one production data-loss escape followed a related finding that
  was declined as having no demonstrated trigger.
- Four security-relevant escapes were the same weakness.

**The policy file confuses the agents that read it.**

- "Run" means one issue in code and the glossary, and the whole orchestration
  in prose. `[run.*]` profiles and "the run's wall clock" add to it.
- `[breadth.*]` mixes limits for one lane with limits for an orchestration.
- A chosen rigor replaces the implementer tier the issue asked for. On omator
  the implementer's tier matched the issue's Tier label in 45 of 86 cases.
- Three documents give three precedence orders.

**Nothing manages machine load.**

- No lock or admission exists around a gate. `task verify` fans out to about
  a hundred parallel suites, no worker count is set anywhere, and seven past
  fixes addressed load-induced flakes.
- Limits are enforced per slate inside one clone, so two orchestrations on one
  machine do not see each other.

The maintainer reads a PR's diff about 1–2% of the time and its preview about
5%. The system, not a human reader, has to make a change trustworthy.

## Goal

In priority order:

1. **Wall-clock time** from claim to the default branch goes down.
2. **CI minutes** per landed issue go down, most of all on omator.
3. **Trust without a human reader** is a constraint, not a goal to trade.
   Nothing in 1 or 2 may weaken it.

Done looks like this:

- Agent work reaches the default branch in batches. One human merge lands
  several issues, each as its own commit.
- A fix round costs minutes, and full verification runs once or twice before a
  PR exists.
- The policy file has four named scopes, and an agent can tell which one a key
  belongs to from where the key sits.
- Rigor decides how hard a change is checked. The issue decides who builds it.
- Several orchestrations on one machine share it without overloading it.

### Success measures

Measured over a closed cohort, with the v2 numbers above as the baseline:

| Measure | Baseline (omator) | Direction |
|---|---|---|
| Claim to default branch, median | 8.9 h | down |
| Workflow job-minutes per landed issue | about 134 | down |
| Share of heavy CI minutes on catch-up heads | 52% | down |
| Fix PRs for a finding the introducing PR deferred, per 100 | about 30 | down |
| Unknown escaped defects per 100 feat and fix PRs | about 4 | not up |
| Reverts | 0 | not up |

## Non-goals

- **A cloud merge queue.** GitHub's native merge queue is unavailable on both
  repositories, and third-party queues solve unrelated contributors, which is
  not the problem here.
- **Removing the human merge.** Merging to the default branch stays a human
  decision in every configuration.
- **Changing review round caps.** The `[rounds.*]` tables keep their values.
- **Removing rigor levels or strategies.** All six rigor levels and every
  `[strategy.*]` table stay.
- **Foreman batching.** Foreman keeps landing a single issue directly until a
  follow-up extends it.
- **Renaming the policy file.** It stays `.devflow.toml`.
- **Fixing each repository's slow gates.** Duplicate suite runs in
  harmon-devkit's `verify` and omator's sequential lint are follow-up issues
  in those repositories.

## Vocabulary

New and changed terms. They enter [the glossary](../docs/glossary.md) as
planned vocabulary now and replace the current terms when the implementing
milestone lands.

| Term | Meaning |
|---|---|
| machine | One host, shared by every clone, container and orchestration on it. The widest scope. |
| repo | One repository's checked-in policy. |
| orchestration | One orchestrator session working a slate. |
| run | One issue's trip through the flow, executed in a lane. Unchanged. |
| lane | The worktree, branch and session that execute one run. |
| batch | A short-lived branch that collects finished issues and reaches the default branch as one PR. |
| lane PR | The PR that takes one issue's lane branch into a batch. |
| batch PR | The PR that takes a batch into the default branch. |
| fix PR | A small PR into a batch that fixes a finding raised on the batch. |
| filling | A batch that still accepts lane PRs. |
| sealed | A batch that accepts no new issues and is on its way to the default branch. |
| rebuild | Re-creating a batch on a fresh branch from the current default branch by replaying its recorded lane and fix commits, never a catch-up merge. No pushed branch is rewritten. |
| `batched` | The label on an open issue whose lane PR has merged into a batch that has not reached the default branch. |
| ready set | The issues that may be dispatched now: every prerequisite is landed, or batched in the batch the issue will join or in one ahead of it, and no live lane holds its files. An issue that lands alone needs every prerequisite landed. Replaces numbered waves. |
| checker | The challenger and reviewer roles together. |
| governing input | Anything that decides how a change is checked: policy, registry, reader, review guidelines, finder prompts, gate and scanner configuration. |
| merge broker | The only path by which an agent merges, and only into a batch. |
| fix round | One correction made before the lane PR exists. |
| fix push | One correction pushed after the lane PR exists. |
| cycle | One review request to a PR-side finder on one head. Used for nothing else. |
| handoff check | The one live predicate before promotion. Replaces "readiness gate" everywhere. |
| gate runner | The single entry point that runs a gate under machine admission. |
| admission | The gate runner's decision that the machine has room for a gate now. |
| lease | A port range or sandbox the gate runner hands to one lane and takes back. |
| collector | A standing issue that holds one checklist line per P3 finding for an area. |
| profile | A named bundle of orchestration settings (`[profile.*]`). Replaces `[run.*]`. |

Retired by this spec: **remediation** (it meant both a fix push and the cap
on fix pushes), **readiness gate**, **wave**, and `[run.*]` as a table name.
The `remediation` cap key is renamed `fix_pushes`.

## Policy model

### Scopes

Every key belongs to exactly one scope, and its table says which.

| Scope | Lives in | Holds |
|---|---|---|
| machine | An optional per-host file outside any repository, plus what the gate runner detects | Shared lock directory, capacity overrides |
| repo | `.devflow.toml` top level and the tables named below | Defaults, tables that the other scopes select from |
| orchestration | `[orchestration]`, `[batch]`, `[profile.*]` | Orchestrator tier, lane counts, batch limits |
| run | `[rigor.*]` and the `[rounds.*]`, `[breadth.*]` and `[gates.*]` tables it selects | How one issue's change is checked |

One file per repository. An implementer never reads the file: it reads the
resolved projection in its lane brief.

### What decides what

- **The issue's Tier chooses the implementer.** Tier is derived from Risk and
  Complexity through `[tier.matrix]`, unchanged.
- **Rigor controls checking only**: the rounds table, the breadth table, the
  challenger, reviewer and integrator tiers, checker effort, and the gate
  cadence. A rigor level never names the orchestrator and, by default, never
  changes the implementer.
- **Rigor is derived from the issue's Risk** through `[rigor.by_risk]`. An
  issue with no Risk uses `default_rigor`.
- **The orchestration decides how many lanes run.**

### Rigor resolution

First match wins:

1. An operator instruction for one issue.
2. An operator instruction for the orchestration. A scalar instruction beats
   the profile the orchestration selected.
3. A trusted `rigor:*` label on the issue, under the existing provenance
   rules.
4. The level `[rigor.by_risk]` derives from the issue's Risk, under the
   rules below.
5. `default_rigor`.

Risk is a classification that agents can write, and three safeguards are
keyed to it: the derived rigor, landing alone (`alone_at_risk`), and the
ultrareview recommendation. One property covers all three: **an orchestration
cannot reduce a safeguard on an issue it executes by changing that issue's
classification.**

- **Read as of the start.** Every safeguard uses the Risk the issue had when
  the orchestration started, read from the issue's history and recorded with
  the actor that set it. The existing trusted-actor rules for a label apply
  to that value.
- **Raising is free.** An increase in Risk after the start applies at once,
  to every safeguard.
- **Lowering needs the maintainer.** A decrease after the start applies only
  when the maintainer confirms it. Until then the earlier value governs, at
  every level and not only below `default_rigor`.
- **Disclosed.** Every run checked below `default_rigor`, and every
  unconfirmed decrease that was ignored, is listed in the opening
  announcement and in the exceptions report.

The boundary of this rule is stated, not hidden: a classification made
before the orchestration started is trusted as triage output, exactly as the
derived Tier already is. Guarding triage itself is outside this spec.

An operator instruction is exact in both directions. It can put a lane above
or below its derived level, because the maintainer uses the same instruction
to say that lighter checking is acceptable. The orchestrator's opening
announcement lists every lane an instruction put below its derived level, and
the batch PR's exceptions report repeats the list.

### Tier resolution

**Implementer**, first match wins:

1. An operator tier instruction.
2. A pinned Tier (`tier:pinned`).
3. A trusted `tier:implementer:<value>` label, as in v2.
4. The issue's derived Tier, raised by the resolved rigor level's
   `implementer_tier_bump` (shipped as 0 on every level).
5. `[role.implementer].tier`, when the issue has no Tier.

The bump applies only to the derived Tier. An operator instruction, a pin and
a scoped label are exact choices.

**Checkers.** `challenger_tier` and `reviewer_tier` each take either a tier
name or an offset from the resolved implementer tier: `"implementer"`,
`"implementer+1"`, `"implementer+2"`. The result is limited to the range from
`[tiers].checker_min` to the top of `tier_order`. At the top, a different
model family supplies the independence. A `tier:<role>:<value>` label still
targets exactly one role.

**Integrator** stays a fixed tier per level. Its work is mechanical.

**Orchestrator** comes from `[orchestration].tier`.

### File shape (schema v3)

```toml
schema_version = 3
default_rigor    = "standard"   # used when the issue has no Risk
default_strategy = "plan"

[orchestration]                 # one orchestrator session
tier                = "frontier"
lanes               = "auto"    # or a number; an operator instruction wins
max_lanes           = 5         # lanes working at once
max_in_flight       = 15        # dispatched and not yet merged into a batch
max_filling_batches = 1

[batch]
target_issues    = 5
target_hours     = 24
max_issues       = 15
max_hours        = 72
max_fix_prs      = 3
alone_at_risk    = "critical"   # this Risk lands as a batch of one
single_issue     = "direct"     # a batch of one is one PR into the default branch
tip_ci           = "build"      # none | build | full, after each lane merge

[rigor.by_risk]
trivial  = "light"
low      = "standard"
medium   = "thorough"
high     = "deep"
critical = "forensic"

[rigor.deep]                    # one lane: how hard the change is checked
rounds          = "deep"        # depth
breadth         = "deep"        # width
gates           = "default"     # test cadence
challenger_tier = "implementer+1"
reviewer_tier   = "implementer+1"
integrator_tier = "economy"
effort          = "high"
implementer_tier_bump = 0

[breadth.deep]
challenge_finders   = 2
review_finders      = 2
max_parallel_agents = 3         # this lane's own sub-agents
max_agent_runs      = 12

[tiers]
checker_min = "standard"        # no checker runs below this

[role.implementer]
tier = "standard"               # used only when the issue has no Tier

[gates.default]
after_implement = "verify"
after_fix       = "check"
targeted_tests  = true
fix_proof       = "fail-then-pass"
before_pr       = ["verify", "security"]
after_pr        = "check"
every_push      = "security:secrets"
docs_only       = "check"

[gates.cost]
check    = "light"
verify   = "heavy"
security = "medium"

[gates.reuse]                   # empty by default; a repository opts a gate in
# verify = true                 # only when the gate reads the tree and nothing else

[stage.challenge]                # preference order; three cover every level
finders = ["codex-adversarial", "gemini-challenger", "claude-challenger"]

[stage.review]
finders = ["codex-verification", "gemini-reviewer", "claude-reviewer"]

[stage.lane_pr]
review_trigger = "with-push"
preview        = "on-request"

[stage.batch_pr]
min_other_families = 1          # from a family other than the lane PR gate's
on_no_other_family = "disclose" # or "refuse"
recommend_ultrareview_at_risk = "critical"

[findings]
p2 = "fix-before-landing"
p3 = "collector"
```

The shipped values per level:

| Level | Finders per round (challenge / review) | Challenger tier | Reviewer tier | Effort |
|---|---|---|---|---|
| cursory | 1 / 1 | `implementer` | `implementer` | medium |
| light | 1 / 1 | `implementer` | `implementer` | medium |
| standard | 1 / 1 | `implementer+1` | `implementer` | high |
| thorough | 2 / 2 | `implementer+1` | `implementer+1` | high |
| deep | 2 / 2 | `implementer+1` | `implementer+1` | high |
| forensic | 3 / 3 | `implementer+2` | `implementer+1` | xhigh |

The finder counts, the `deep` row, `[orchestration]` and the batch limits are
the maintainer's numbers. The `[rigor.by_risk]` map, the effort column and
the sub-agent budgets for the other levels are accepted first values. Every
one is a key, so a repository changes it in its own file.

What moves from schema v2:

| v2 | v3 |
|---|---|
| `[rigor.*].orchestrator_tier` | `[orchestration].tier` |
| `[rigor.*].implementer_tier` | Removed from rigor. The issue's Tier decides; `implementer_tier_bump` is the opt-in. |
| `[rigor.*].challenger_tier`, `reviewer_tier` as tier names | The same keys, accepting an offset as well |
| `[breadth.*].max_in_flight`, and lane concurrency read from breadth | `[orchestration].max_lanes`, `max_in_flight` |
| `[breadth.*].max_agent_runs`, `max_parallel_agents` | The same keys, meaning one lane's own sub-agents |
| `[breadth.fleet]` | `[profile.*]` values |
| `[run.*]` | `[profile.*]` |
| `[rounds.*].remediation` | `[rounds.*].fix_pushes` |
| `[rounds.*].wall_clock_min` | The same key, documented as one run's limit |
| `[gates]` flat keys | `[gates.<name>]`, selected by the rigor level |
| `[role.*].tier` (never read) | The fallback when nothing else names a tier |
| `[stage.integration]` | `[stage.lane_pr]` and `[stage.batch_pr]` |

Nothing is deleted. The reader's compatibility window for a v2 file follows
the [versioned compatibility contract](../docs/decisions/2026-08-25-versioned-devflow-compatibility-contract.md).

### Breadth

A breadth table describes how wide one lane's work is.

- **Finders per round.** `challenge_finders` and `review_finders` are counts.
  Each stage lists its finders in preference order, and a round runs the
  first N, preferring families that differ from each other and from the
  implementer's.
- **Enough finders by default.** The shipped stage lists hold three finders
  each, so every shipped level can be met. The second and third are `agent`
  finders this spec adds, and their names above are placeholders. One is
  listed by default only for a family whose harness the repository's
  `[role.*]` tables already name, so the defaults still add no account.
- **Shortfall.** When fewer than N of a stage's finders are usable on the
  machine, but at least one is, `[breadth].on_shortfall` decides:
  `"disclose"` (default) runs what is available and lists the shortfall in
  the announcement and the exceptions report; `"refuse"` stops the run. The
  policy reader warns at resolve time when a stage list is shorter than a
  level's count.
- **Never zero.** A round of a stage whose cap is above 0 counts only when at
  least one finder completed a pass. When none is usable, or none completes,
  the run stops and reports the finder as unavailable, as it does today. No
  key changes this, and a later PR review does not stand in for the stage.
- **Sub-agent budget.** `max_parallel_agents` and `max_agent_runs` bound the
  agents a lane starts for its own purposes, such as exploration or a parallel
  sub-task. The passes the flow itself dispatches are already bounded by
  rounds and finders and do not spend this budget.

### Fixed invariants

New behavior is a policy key with a default wherever that is possible. Five
things are not keys and cannot be configured away:

1. Only a human merges into the default branch.
2. Every push passes a secret scan.
3. A finding is settled and never dropped.
4. A gate is never bypassed.
5. Every governing input of a change is read from its batch's governing
   commit, which is always a commit on the default branch.

A **governing input** is anything that decides how a change is checked: the
policy file, the registry, the policy reader, the review guidelines, finder
prompt files, the gate-guard and secret-scanner configuration, and anything
else a gate or a reviewer takes its instructions from. That list illustrates
the term; the property below defines it, and the implementing work enumerates
what each gate and reviewer reads and tests each one.

The fifth invariant is the v2 merge-base rule, restated for batches. A lane's
merge base is the batch, and a batch holds changes an agent merged that no
human has authorized yet. If governing inputs came from there, one lane could
lower the gates or rewrite the reviewers' instructions for every later lane
in the same batch. So **no governing input is read from a commit that only
agents have merged.** A change to one takes effect when it lands. An explicit
operator instruction still overrides, as it does today.

A batch's **governing commit** is separate from the commit its branch was
created from, because those differ when one batch is stacked on another:

| Batch | Governing commit |
|---|---|
| Created from the default branch | That default-branch commit |
| Created from another batch's tip | The governing commit of that batch, inherited |
| Caught up onto the default branch by update-branch | The default-branch commit the verified catch-up merge brought in (its second parent) |
| Rebuilt onto the default branch | The default-branch commit the rebuilt branch is created from |
| Rebuilt onto another batch | The governing commit of that batch, inherited |
| A single PR into the default branch | Its merge base with the default branch, as in v2 |

The plan records it for each batch, and every lane brief carries it.

## Landing

### The model

All agent work reaches the default branch through a batch.

1. The orchestrator creates a batch branch from the default branch tip.
2. Each issue's lane branches from the batch tip and opens a **lane PR** into
   the batch.
3. The orchestrator squash-merges a lane PR when its checks are green and
   every finding is settled. A lane never merges its own PR.
4. A dependent issue joins the ready set as soon as its prerequisite is
   `batched`, and its lane branches from the batch tip that contains it.
5. The orchestrator seals the batch and opens the **batch PR** into the
   default branch.
6. The maintainer merges the batch PR by rebase merge. The default branch
   receives one commit per lane PR and per fix PR.

### Lane PR

| Aspect | Rule |
|---|---|
| Base | The batch branch |
| CI | The build-and-test aggregate and the security scan |
| Preview and end-to-end tests | Only when the lane asks (`preview = "on-request"`) |
| Currency with the batch | Not required. A lane catches up only when its merge would conflict. |
| AI review | The gating PR finder (Codex cloud by default), requested with the push; other PR finders are advisory per repository |
| Merge | Squash, by the orchestrator, with an explicit commit title and message |
| Commit title | The lane PR title, a conventional commit |
| Commit message | Carries the closing keyword for the issue |

The lane PR is where all per-issue PR-side review happens, on the small diff.
The handoff check applies to it without the currency condition.

The closing keyword travels in the squash commit, because GitHub resolves a
PR's closing keyword only for the default branch. The issue closes when that
commit reaches the default branch.

### Batch PR

| Aspect | Rule |
|---|---|
| Base | The default branch |
| CI | Everything deterministic, once: full build, security, Preview deploy, and end-to-end tests as a required check |
| Currency | Strict, as the default branch requires today |
| AI review | One required deep review on the sealed batch, alongside CI |
| Merge | Rebase merge, by the maintainer only |
| Body | The exceptions report first, then the issue table, then evidence |

The deep review looks for what no lane review could see: interactions between
the issues, migration and deploy order, and the repository's invariants across
the whole diff. At least `min_other_families` of the batch finders come from a
family other than the one whose PR finder gated the batch's lane PRs. The
local confidence stages do not count against this; at `forensic` they already
use every shipped family. Where no finder from another family is usable,
`on_no_other_family` decides: `"disclose"` (default) runs the review with the
best available finder and lists the gap in the exceptions report, and
`"refuse"` holds the batch. Greptile is advisory on the
batch. An ultrareview can only be started by the maintainer and is billed
separately, so the report recommends one when the batch contains an issue at
or above `recommend_ultrareview_at_risk`; no agent runs it.

### Findings on the batch

A confirmed P0 or P1 from the batch review, or a failure in batch CI, is
fixed by a **fix PR** into the batch: a short run in a fresh lane that
branches from the batch tip. It follows the lane PR rules and lands as its own
commit that references the issue. A batch accepts `max_fix_prs` fix PRs
(default 3). An issue whose finding is still open at that limit is removed by
a rebuild, and it moves to the next batch.

**A batch with no issues in it is retired, however it got there.** That
covers a removal that takes the last issue out, and a batch that reaches a
limit with nothing merged because every lane failed or escalated. Retiring
means: no batch PR is opened, an open one is closed with a note, nothing
replaces it, and any issue it held loses `batched` and returns to the ready
set. A retired batch runs no further CI or review, and a closed batch PR
stays in the lineage that is watched until its issues land.

Removal is governed by one property, which every batch handoff check tests:
**no batch lands holding an issue whose prerequisite is not on the default
branch, in the same batch, or in a batch ahead of it in the landing order.**

So when an issue is removed:

- Every batched issue that depends on it, directly or through other issues,
  is removed from whichever open batch holds it, by a rebuild of that batch.
- A live lane that depends on it stops and moves with it.
- A live lane that does not depend on it moves to the rebuilt batch under the
  lane-move property in "When the default branch moves", so the removed
  changes cannot return inside its diff.
- A batch that started from the tip of a rebuilt batch is rebuilt onto the
  new one.
- Any replayed commit that is not byte-identical owes a new review, and a
  rebuilt batch owes full CI and its deep review again.

### Late findings on a merged lane PR

A reviewer can post on a lane PR after it has merged into the batch, or on a
batch PR after a rebuild replaced it. The orchestrator keeps watching every
PR in the batch's lineage until the batch lands: each lane PR and fix PR,
each lane PR a replay superseded, and each batch PR a rebuild superseded. The
batch handoff check requires, read live, that none of them has unsettled
review activity. That holds across rebuilds. A late
finding that needs code becomes a fix PR; one that needs none is settled on
the lane PR where it was raised.

### Limits and sealing

| Limit | Default |
|---|---|
| Target size | 5 issues |
| Target age | 24 hours |
| Hard cap, size | 15 issues |
| Hard cap, age | 72 hours |

- A batch seals when it reaches a target and no sealed batch is still waiting
  ahead of it. While one is waiting, it keeps filling toward the hard cap, so
  sealed batches do not stack up while the maintainer is away.
- At a hard cap the batch seals regardless. Unfinished lanes move to the next
  batch.
- A batch that reaches a limit holding no issues is retired, not sealed.
- An issue at or above `alone_at_risk` lands as a batch of one. It enters the
  ready set only when every prerequisite is on the default branch, because a
  PR of its own cannot carry an unlanded prerequisite. The same holds for any
  issue landing through a single direct PR.
- No file or line cap: nobody reads the diff, and issue count plus age bound
  what one merge can break.
- `max_filling_batches` is 1. A sealed batch waiting to land and a batch of
  one for a critical issue do not count against it. An operator may raise it
  for a slate with unrelated areas.

A batch of one is a single PR into the default branch when
`single_issue = "direct"`: no batch branch, the lane PR's review, the batch
PR's CI, and the deep review when the run's rigor is `deep` or above. This is
also how a solo session and Foreman land an issue.

### Keeping a batch healthy

A lane PR's CI tests that lane alone, so two lanes can each pass and still
break each other once both are in the batch. `[batch].tip_ci` decides when the
combination is first tested:

| Value | What runs on the batch branch after each lane merge | Trade |
|---|---|---|
| `build` (default) | The build-and-test aggregate | Finds a broken batch at the merge that broke it, for one build per lane merge |
| `none` | Nothing | Cheapest; a break is found only by the batch PR's CI at seal, across every merged issue |
| `full` | Build, Preview and end-to-end tests | Most expensive; for a repository whose lanes often interact |

A red batch tip stops further lane merges until a fix PR turns it green. A
lane PR is never caught up for currency alone.

### When the default branch moves

The default branch stays strict, because every omator merge deploys to
production and the tested tree must be the merged tree. Required properties,
whatever the mechanism:

- After any catch-up, the batch PR's diff contains only the batch's own
  commits.
- Each lane commit keeps its title, message and closing keyword.
- No pushed branch is rewritten.
- A replayed commit whose diff is byte-identical keeps its review verdict
  under the existing carry proof. One that needed conflict resolution owes a
  new review.

**What the spike observed**
([docs/research/2270-rebase-merge-after-catch-up.md](../docs/research/2270-rebase-merge-after-catch-up.md)),
on a batch PR into a default branch with a linear-history ruleset and a batch
branch with no ruleset: after a GitHub update-branch catch-up (merge mode,
pinned with `expected_head_sha`), a rebase merge landed one commit per lane PR
with each title, message and closing keyword intact, left the catch-up merge
commit out, and passed the ruleset. A conflicting catch-up was refused by
update-branch (HTTP 422). A conflict resolved in a merge commit on the batch
left the PR reading `mergeable_state: clean` but `rebaseable: false`, and
GitHub refused its rebase merge (HTTP 405).

**The catch-up rule** applies only to a sealed batch that was created from
the default branch and has an open batch PR. A still-filling batch has no
batch PR for update-branch to act on, and a batch stacked on another batch's
tip was not exercised; when either is brought onto a new base, that is a
rebuild. A
stacked batch is never caught up onto a rebuilt parent, because a clean merge
there would keep what the rebuild removed: a parent rebuild rebuilds the
child onto it, as § "Findings on the batch" already requires.

For a batch in scope, the orchestrator requests update-branch with the batch
head it read as `expected_head_sha`, under the catch-up provenance the
current policy states, and acts on the outcome:

- **The head moves to a verified catch-up merge** (parents exactly the
  captured head, then the default-branch tip read; committer GitHub;
  web-flow signature verified). Read `rebaseable` on that head. `true` lets
  the batch go on to its handoff check; `false` requires a rebuild; `null`
  means GitHub is still computing it and is re-read within a bounded wait,
  after which a value still `null` is indeterminate: the handoff check does
  not pass, and that read alone orders no rebuild.
- **update-branch refuses with a merge conflict** (observed: HTTP 422,
  "merge conflict between base and head", with the PR `mergeable: false`).
  This requires a rebuild.
- **The head moved to anything else, or the refusal names a stale
  `expected_head_sha`.** That is a newer push, not a conflict, and orders no
  rebuild: the head is re-read and the catch-up retried from it. Inferred:
  the spike never sent a stale `expected_head_sha`.
- **Any other outcome** is indeterminate and reported; it orders nothing by
  itself.

A conflict is never resolved in a merge commit on the batch.

After a catch-up, the batch's required CI runs again on the caught-up head,
and the batch handoff check reads it there. The batch's deep review is not
assumed to cover the new head: it carries only under the canonical diff
digest carry proof, and a changed diff owes the review its reviewer's rule
names. A non-conflicting base edit to a lane's file (the spike's variant B)
stays `rebaseable: true` and can still change that diff.

A **rebuild** creates a fresh batch branch from the current default branch
(or from the rebuilt parent, for a stacked batch) and replays, in order, only
the lane and fix commits the run recorded for the batch. It never replays a
catch-up merge commit or anything that came in through one. A new batch PR
supersedes the old one, and the rebuilt batch owes full CI and its deep
review again.

Inferred, not observed: the spike's batch branch had no ruleset, so
update-branch on a batch branch under the planned "Protect Batch" ruleset
(§ "Merge permission") and the orchestrator identity is untested. A refusal
there falls under "any other outcome" above until it is tested.

Open lane PRs move with their batch, under one property: **after the move, a
lane PR's diff against its new base contains only that lane's own changes.**

- When the new base holds the same content as the old one (a batch that
  landed, or a rebuild that replayed every commit), retargeting the PR and
  catching it up once satisfies the property.
- When the new base dropped something the lane was built on top of, a
  catch-up would carry the dropped changes back inside the lane's diff, and
  the squash merge would restore what the rebuild removed. The lane's own
  commits, as the run recorded them, are instead replayed onto a fresh branch
  from the new base, and a new lane PR supersedes the old one. No pushed
  branch is rewritten. It is the same run: its budgets, round counts and
  evidence carry over, and the superseded PR is kept as lineage and stays
  watched for late findings until the batch lands.

Whether a review carries across the move is a separate question, answered by
the canonical diff digest. A lane PR whose diff is byte-identical after the
move keeps its verdicts under the carry proof. One whose diff changed owes a
new review, and that includes a clean replay: when the removed issue touched
the same file elsewhere, the lane's diff changes even though the lane's own
edits did not.

The handoff check's `base-retargeted` stop learns this sanctioned move and
still refuses any other retarget.

### Issue lifecycle

- An issue is complete only when its commit is on the default branch.
- From its lane PR's merge until then, the open issue carries `batched`.
- `batched` never coexists with `claim:*`, `parked` or `merge-ready` on the
  issue. `merge-ready` and `parked` now describe batch PRs.
- A lane releases its Working slot at the lane handoff check and is torn down
  when its lane PR merges. It no longer waits for a human merge.

### Merge permission

Agents merge into `batch/**` and nowhere else. This is a security-relevant
change. Each item below is its own explicit, separately approved change, and
none of them is made by merging this spec:

1. A "Protect Batch" ruleset on `batch/**`: pull requests required, required
   checks, squash only, no force-push.
2. Permission for the orchestrator identity to merge PRs whose base matches
   `batch/**`.
3. A merge broker as the only agent merge path, with the agent profile's
   blanket `gh pr merge` allowance narrowed to it.
4. The wording of the constitution's first rule, which today forbids every
   `gh pr merge`.
5. A server-side restriction on who may merge into the default branch.

The fifth item closes a gap that exists today and matters more once agents
merge routinely. The "Protect Main" ruleset requires a code-owner approval,
which no agent identity can give, but it does not restrict who performs the
merge: once a human has approved, a bot credential can merge the PR. The bot
and agent devcontainer profiles also run no merge guard. Required properties,
whatever the mechanism:

- **Bot identities.** A merge into the default branch by any identity other
  than the maintainer's is rejected by the server, whatever approvals and
  checks the PR has.
- **No agent merge under an identity that can reach the default branch.**
  The broker runs only under an identity the server refuses on the default
  branch, and refuses to run under any other. An attended session on the
  host or in the `dev/` profile authenticates as the maintainer, so the agent
  there does not merge into a batch at all, asked or not: the platform's
  merge call binds the head and not the base, so a lane PR retargeted to the
  default branch after a confirmation would land there on the maintainer's
  credential. In such a session the maintainer merges a lane PR himself, or
  the orchestration runs under a bot identity. This is not a key.
- **A merge into the default branch is unchanged.** It stays a human
  decision, asked for each merge, as the merge guard and the ask-rule
  require today.
- **One merge path.** An agent merges only through the merge broker, in
  every profile. A lane never calls it.
- **The broker merges only what was checked.** A merge is valid only for the
  base and the head the lane handoff check read, into a batch the requesting
  orchestration owns.
- **A batch holds only what was authorized into it.** At seal and at every
  batch handoff check, each commit on the batch beyond its starting commit
  maps to a recorded, passed lane handoff check that named that batch. Two
  kinds of commit are not batch content and are exempt: a commit already on
  the default branch, and a verified catch-up merge as § "When the default
  branch moves" defines it, whose second parent is on the default branch. A
  commit that is none of these is removed by a rebuild. This catches a PR retargeted
  between the check and the merge, whatever the platform lets the broker bind
  at merge time.

### Planning

- `/breakdown` keeps recording blocked-by edges and each issue's file surface.
- `/orchestrate` plans batches, when live state and machine capacity are
  known. Grouping: an issue with its prerequisites, then by area, then fill to
  the target.
- Numbered waves are replaced by the ready set.
- Each orchestration has its own filling batch. Before claiming, an
  orchestrator checks the issue's file surface against every other open
  batch; an overlapping issue waits or is handed over. Batches land in the
  order they were sealed.

### What has to change

The v2 tooling assumes one issue, one branch, one PR into the default branch
in these places. Each is a requirement for the landing milestone.

- The plan schema and `plan-revise.mjs`: batches, a lane's base, the ready
  set, several lanes per PR base.
- Lane provisioning, which refuses any base but the default branch tip.
- Lane briefs and `gh pr create`, which pass no `--base`.
- `fence-check.sh`, which diffs against the default branch.
- Closing-keyword handling in `readiness-gate.sh`, `promote.sh` and
  `update-branch.sh`.
- The closing-keywords, release-content and tracking guards, which run only
  for PRs into the default branch. The release-content guard must judge each
  commit a rebase merge will land, not the batch PR's title.
- The `base-retargeted` stop.
- Claim release, which happens only on a default-branch merge.
- `delete-merged-branch.sh`, which never checks the base.
- Review carry, which is proved per PR.
- The cloud-review checker, which stops at a merged PR and so would miss a
  late finding on a lane PR.
- The exit engine's invalidation rule, which has no carried outcome for a
  fix forced by the final `verify`.
- The trusted source of every governing input, which is the merge base
  today: the policy reader, the review-guidelines read, and the push broker's
  policy, registry and secret-scanner closure.
- The run record, which holds one PR.
- Lifecycle labels, mirrored per issue and PR.
- Consumer workflows, which must trigger for PRs into `batch/**`.

## Local loop

### Gate cadence

| Moment | Gate |
|---|---|
| After implementation | `verify` |
| After each fix round | `check`, plus the targeted tests the fixing agent names |
| Before the lane PR | `verify` and `security` |
| After the lane PR exists | `check` and targeted tests locally; CI is the proof |
| Every push | The secret scan |
| A docs-only diff | `check` |

- So a change sees full verification twice before its PR exists, or once
  where the repository has opted `verify` into reuse and no fix changed the
  tree.
- **Targeted tests.** For each fix, the agent names the tests that show the
  fix works and runs them. This is far smaller than `verify` and stronger
  than `check` alone.
- **Fail-then-pass.** A fix for a confirmed finding carries a test that fails
  before the fix and passes after it, where a test can express the defect.
  Where none can, the adjudication record says why.
- A fix forced by the final `verify` moves the head after the confidence
  stages converged, and v2's exit engine treats a moved head as invalidating
  them. What that fix owes depends on who still reviews the published head:
  - Where the lane PR has a gating PR finder, that finder reviews the exact
    head the PR publishes, and the handoff check requires its verdict on that
    head. The fix owes no new local round, and the exit engine records the
    convergence as carried to the new head with this reason.
  - Where no PR finder gates (the integration cap is 0, or none is
    configured), the fix owes one confirming round within the stage's cap,
    and an escalation when none remains.
- **Reuse is opt-in, for gates that read the tree and nothing else.** A
  result may be reused only when everything its gate reads is identical. No
  gate is reusable by default. A repository lists a gate in `[gates.reuse]`
  after confirming that it reads only the tree; its result is then keyed by
  the tree, the gate invocation and the governing commit. Aggregates often
  fail that test: this repository's own `check` reaches a guard that reads
  remote refs, so neither its `check` nor its `verify` qualifies today.
  Where a repository does opt `verify` in, the second `verify` is free when
  nothing changed.
- **A gate that reads anything else is never reused.** The secret scan reads
  the history being pushed, where a secret that was added and then removed
  leaves the tree unchanged. It runs on every push, always, and cannot be
  listed in `[gates.reuse]`. `security` is not reused either.
- The record is local evidence for the flow; CI never trusts it.

The cadence is a `[gates.<name>]` table selected by the rigor level, so a
level can run more.

### Finders

A finder is anything that produces findings for a stage. Three kinds:

| Kind | What runs | Examples |
|---|---|---|
| `cli` | An outside tool; the role agent normalizes its output | Codex CLI, CodeRabbit CLI, Greptile CLI |
| `agent` | The challenger or reviewer agent reviews, on a named harness, family and tier, with a prompt file | A Gemini challenger with a custom prompt |
| `pr` | A cloud reviewer on the PR | Codex cloud, Greptile, Claude |

- The challenger and reviewer agents stay as they are: the wrapper that runs
  one pass and returns the typed result, with no writes and no adjudication.
- An `agent` finder declares its role, harness, family, prompt file, and
  optionally an exact model, tier and effort. Without a tier it uses the
  rigor level's checker tier. Its prompt file is a governing input, like
  the review guidelines (see Fixed invariants).
- `task challenge` and `task review` run the stage's resolved finder list
  and take a finder and a focus on the command line. They are no longer
  bound to Codex.
- A lane brief may carry a per-issue focus from the orchestrator.
- A CLI finder runs only where its tool is installed and logged in. The
  shipped defaults add no account and no paid dependency.
- Findings from different finders that match in one round are adjudicated
  once and marked with every finder that raised them.

### PR-side review timing

`review_trigger = "with-push"` is the default: a review is requested with the
push while CI runs. `after-ci` and `after-ci-first` remain as values.

### Findings

- **P0 and P1** gate, as today.
- **P2.** A confirmed P2 is fixed before the change lands. A lane fixes a
  small one in the round that finds it, and the rest before its lane PR
  merges, unless the orchestrator moves them to a sweep: fix PRs into the
  batch before it seals. A batch seals only when every confirmed P2 is
  fixed, declined with evidence, or filed as a follow-up with a recorded
  reason. A filed one appears in the exceptions report.
- **P3.** One collector issue per area holds a checklist line per P3 with its
  file and source PR. A lane brief lists the open P3s for the files the lane
  will touch, to fix in passing. A collector over its threshold becomes one
  polish issue. Grooming prunes lines whose code has changed.

## Trust controls

- **Audit of adjudication.** When the orchestrator declines a P0 or P1, or
  downgrades one below P1, a finder from a family other than the
  orchestrator's and the original finder's checks that decision. Agreement
  lets it stand. Disagreement restores the finding or escalates it.
- **Gate guard.** A change that removes assertions, adds skips or
  suppressions, raises timeouts, or edits CI workflows, hooks, test
  configuration or the policy file is flagged in the exceptions report. It
  flags and does not block.
- **Escape tracking.** A fix for an escaped defect records the PR that
  introduced it and the stage that should have caught it. A class that recurs
  becomes an issue for a deterministic check.
- **Exceptions report.** The batch PR body leads with what the system could
  not verify, findings declined or downgraded with their audit result,
  gate-guard flags, sensitive paths touched, off-default resolutions, and
  lanes run below their derived rigor. Evidence follows.

## Machine capacity

Every heavy gate goes through one gate runner.

- **Admission.** The runner admits a gate only when the machine has the
  memory and CPU the gate needs. It works in one of two modes and reports
  which.
  - **Reserved.** Runners that share a directory take a slot in it atomically
    before a gate starts, so two requests are never admitted into the same
    room. Clones in one container share such a directory with no setup.
    Containers on one host share it when the host mounts one into each.
  - **Best effort.** Without a shared directory across containers, each
    runner reads machine-wide load and waits while the machine is busy. Two
    runners can still admit at the same moment, so this mode reduces overload
    and does not rule it out.

  A host that runs orchestrations in more than one container should mount the
  shared directory. The orchestrator's opening announcement names the mode.
- **Worker counts.** The runner sets `TASK_CONCURRENCY` and a worker-count
  variable from its allotment. Repositories pass that to their test runners.
- **Leases.** The runner hands a lane its port range and sandbox identity and
  takes them back at teardown.
- **Cost classes.** `[gates.cost]` marks each gate light, medium or heavy.
  First estimates: heavy needs 4 cores and 8 GB, medium 2 cores and 3 GB,
  light 1 core and 1 GB, and the runner keeps 25% of memory free. After a few
  runs the measured cost of each gate in that repository replaces the
  estimate.
- **Lane count.** `lanes = "auto"` is bounded by `max_lanes` and by the
  machine. An operator instruction for lanes or in-flight count overrides
  both. A high number cannot overload the machine, because gates still queue
  at the runner.
- **Machine file.** An optional per-host file outside the repository names
  the shared directory and any overrides. Without it everything is detected.

Target environments: local hosts, Coder devcontainers on Linux and on Windows
under WSL (about 30–40 GB usable), and larger 16-core hosts with 64–128 GB.
One orchestration per host is supported and not required.

## Sequencing

Five phases, each its own milestone or part of one:

1. **Terms and scopes.** Schema v3, the reader, the vocabulary, the docs.
2. **Landing.** The rebase-merge spike first. The acceptance test is one real
   batch of 3–5 low-Risk issues on omator.
3. **Local loop.** Gate cadence, finders, P2 and P3 handling, trust controls.
4. **Machine capacity.** The gate runner.
5. **Rollout to omator**, which pins harmon-devkit v0.69.0 against v0.77.0
   today.

The work is built and proven in harmon-devkit. Workflow triggers and the
ruleset template belong to harmon-init.

## Requirements

- [ ] Schema v3 and its reader resolve the four scopes as specified.
- [ ] Rigor never changes the implementer unless `implementer_tier_bump` says
      so.
- [ ] Checker tiers accept offsets and respect `checker_min`.
- [ ] A lane can branch from, and open a PR into, a batch branch.
- [ ] The orchestrator can merge a lane PR into `batch/**` and nothing else.
- [ ] A merge into the default branch by an agent identity is rejected server
      side, even on an approved PR.
- [ ] A batch and its lanes read every governing input from the batch's
      governing commit, including a batch stacked on another.
- [ ] A batch holds only commits whose lane handoff check named that batch,
      and no issue whose prerequisite is behind it.
- [ ] A lane PR that moves to a new base contains only the lane's own
      changes, and keeps its verdicts only when its diff is byte-identical.
- [ ] A batch PR lands by rebase merge with one commit per lane PR and fix PR.
- [ ] An issue is `batched` between its lane merge and its landing, and
      closes at landing.
- [ ] The gate cadence resolves from `[gates.<name>]`.
- [ ] `task challenge` and `task review` run any registered finder.
- [ ] The gate runner admits, sets worker counts and leases resources.
- [ ] The batch PR body leads with the exceptions report.
- [ ] Each security-relevant setting change is made in its own approved step.

## Acceptance criteria (Given / When / Then)

### Scenario: rigor does not choose the builder

- **Given** an issue whose derived Tier is `economy`
- **When** the operator says `deep` for the orchestration
- **Then** the implementer resolves at `economy`, the challenger and reviewer
  at `standard`, and the announcement names the instruction as the source

### Scenario: a checker is never weaker than its floor

- **Given** an issue whose derived Tier is `local` and a resolved level whose
  reviewer tier is `implementer`
- **When** the policy resolves
- **Then** the reviewer runs at `checker_min`

### Scenario: an instruction below the derived level is disclosed

- **Given** an issue whose Risk derives `forensic`
- **When** the operator says `deep` for the orchestration
- **Then** the lane runs at `deep`, and both the announcement and the batch
  PR's exceptions report list it as below its derived level

### Scenario: a lowered Risk does not lower checking by itself

- **Given** an issue whose Risk was `critical` when the orchestration started
- **When** a session in that orchestration lowers it to `low` before the run
  kicks off
- **Then** the run still resolves the level `critical` derives, the issue
  still lands alone, and the announcement lists the decrease as ignored
  pending the maintainer's confirmation

### Scenario: a final-verify fix is still reviewed

- **Given** a lane whose confidence stages converged and whose final `verify`
  forced a fix
- **When** the lane PR opens with a gating PR finder configured
- **Then** no new local round runs, the exit engine records the convergence
  as carried, and the handoff check requires the PR finder's verdict on the
  published head
- **And given** no PR finder gates
- **Then** one confirming round runs within the cap, or the run escalates

### Scenario: a dependent starts without a human merge

- **Given** issue B is blocked by issue A in the same batch
- **When** A's lane PR merges into the batch
- **Then** A is `batched`, B enters the ready set, and B's lane branches from
  a batch tip that contains A

### Scenario: a lane cannot merge

- **Given** a lane whose PR has green checks and settled findings
- **When** the lane attempts to merge its own PR
- **Then** the attempt is refused, and only the orchestrator's merge succeeds

### Scenario: an agent cannot merge into the default branch

- **Given** a PR into the default branch with a human approval and green
  checks
- **When** a bot identity attempts to merge it, through the broker, the CLI
  or the API
- **Then** the broker refuses, and the server rejects the direct attempts

### Scenario: no agent batch merge under the maintainer's login

- **Given** an attended session authenticated as the maintainer
- **When** the orchestrator asks the broker to merge a lane PR into a batch
- **Then** the broker refuses to run under that identity, the lane PR stays
  open, and the session reports that the maintainer or a bot identity must
  merge it

### Scenario: a retargeted lane PR does not stay in a batch

- **Given** a lane PR that passed its handoff check for one batch
- **When** it is retargeted and merges into a different batch
- **Then** that batch's next handoff check finds a commit with no recorded
  check naming it, and the commit is removed by a rebuild

### Scenario: a batch cannot rewrite its own rules

- **Given** a batch in which lane A's merged change lowers a gate in
  `.devflow.toml`, rewrites a finder prompt and loosens the secret-scanner
  configuration
- **When** lane B, dispatched afterwards, runs its gates and reviews
- **Then** lane B reads all three from the batch's governing commit, and none
  of lane A's changes applies to it

### Scenario: a stacked batch is governed from the default branch

- **Given** a sealed batch whose merged lanes changed `.devflow.toml`, and a
  later batch created from its tip
- **When** a lane in the later batch resolves its governing inputs
- **Then** it reads them from the default-branch commit the sealed batch was
  created from, not from the sealed batch's tip

### Scenario: the default branch gets one commit per issue

- **Given** a sealed batch of four lane PRs and one fix PR
- **When** the maintainer merges the batch PR
- **Then** the default branch gains five commits with their conventional
  titles, and the four issues close

### Scenario: a batch at its target waits behind a sealed one

- **Given** a sealed batch whose PR is not yet merged
- **When** the filling batch reaches `target_issues`
- **Then** it keeps accepting lane PRs until `max_issues` or `max_hours`

### Scenario: a batch finding that cannot be fixed removes its issue

- **Given** a batch with `max_fix_prs` fix PRs already merged
- **When** the deep review confirms another P1 against one issue
- **Then** the batch is rebuilt without that issue's commits, the issue loses
  `batched`, and it joins the next batch

### Scenario: removing an issue removes what depends on it

- **Given** a batch that holds issue A and issue B, where B is blocked by A,
  and a live lane for issue C that is blocked by B
- **When** A is removed from the batch
- **Then** the rebuild leaves out A and B, C's lane stops, all three move to
  the next batch, and the rebuilt batch runs full CI and its deep review again

### Scenario: a removed issue does not return inside another lane

- **Given** a batch that held issue A, and a live lane for an unrelated issue
  D that branched from a batch tip containing A
- **When** the batch is rebuilt without A and D's lane PR moves to it
- **Then** D's lane is replayed onto a fresh branch, its diff against the
  rebuilt batch contains none of A's changes, and its earlier verdicts carry
  only if that diff is byte-identical to the one reviewed

### Scenario: a clean replay that changes the diff is reviewed again

- **Given** the same batch and lane, where A and D edited different parts of
  one file
- **When** D is replayed onto the rebuilt batch without conflict
- **Then** the move is allowed, D's diff digest differs from the reviewed
  one, and D owes a new review before it can merge

### Scenario: an issue that lands alone waits for its prerequisites

- **Given** a critical-Risk issue B that is blocked by issue A, and A is
  `batched` but not on the default branch
- **When** the orchestrator computes the ready set
- **Then** B is not in it, and B is dispatched only after A's batch lands

### Scenario: a dependent in a later batch does not outlive its prerequisite

- **Given** a sealed batch that holds issue A, and a later batch, started
  from its tip, that already holds issue B, which is blocked by A
- **When** A is removed from the sealed batch
- **Then** the later batch is rebuilt onto the rebuilt sealed batch without
  B, and neither batch can pass its handoff check while it holds an issue
  whose prerequisite is behind it

### Scenario: a late finding on a superseded batch PR is not lost

- **Given** a batch that was rebuilt, so its first batch PR is closed and a
  new one is open
- **When** a reviewer posts a finding on the closed batch PR
- **Then** the new batch PR's handoff check fails until that finding is
  settled

### Scenario: a batch emptied by a removal is retired

- **Given** a batch whose only issues are a prerequisite and its dependents
- **When** the prerequisite is removed at the fix PR limit
- **Then** the batch PR is closed, no replacement is opened, and every issue
  loses `batched` and returns to the ready set

### Scenario: a batch with nothing merged is retired at its limit

- **Given** a batch whose every lane failed or escalated before merging
- **When** the batch reaches its age limit
- **Then** it is retired without a batch PR, and its unfinished lanes move to
  the next batch

### Scenario: a late finding on a merged lane PR blocks the batch

- **Given** a sealed batch whose CI and deep review are green
- **When** a reviewer posts a finding on one of its merged lane PRs
- **Then** the batch handoff check fails until that finding is settled

### Scenario: a rebuild keeps reviews that still apply

- **Given** a sealed batch and a default branch that has moved
- **When** the batch is rebuilt and every replayed commit is byte-identical
- **Then** each lane verdict carries, full CI runs on the new head, and no
  pushed branch was rewritten

### Scenario: a fix round does not run full verification

- **Given** a lane in its second challenge round with one confirmed P1
- **When** the fix is committed
- **Then** `check` and the named targeted tests run, a test fails before the
  fix and passes after it, and `verify` does not run until the lane PR is due

### Scenario: an unchanged tree is not verified twice

- **Given** a repository that lists `verify` in `[gates.reuse]`, and a lane
  whose confidence stages produced no fix
- **When** the lane reaches the gate before its PR
- **Then** the recorded `verify` result for that tree, gate and governing
  commit is reused and only `security` runs
- **And given** a repository that lists nothing in `[gates.reuse]`
- **Then** `verify` runs again

### Scenario: the secret scan is never served from a saved result

- **Given** a branch where a commit added a credential and a later commit
  removed it, leaving the tree identical to one already scanned clean
- **When** the branch is pushed
- **Then** the secret scan runs on the pushed history and reports it

### Scenario: no usable finder stops the run

- **Given** a level that asks for two challenge finders, `on_shortfall =
  "disclose"`, and a machine where every listed challenge finder is
  unavailable or out of quota
- **When** the challenge stage starts
- **Then** no round is counted, the run stops and reports the finder as
  unavailable, and no lane PR is opened

### Scenario: two finders agree

- **Given** a round with two challenge finders
- **When** both raise the same defect
- **Then** it is adjudicated once and records both finders

### Scenario: a declined P1 is audited

- **Given** the orchestrator declines a finding its finder labelled P1
- **When** the round is adjudicated
- **Then** a finder from another family checks the decision, and the result
  appears in the exceptions report

### Scenario: two orchestrations share a machine

- **Given** two orchestrations on one host whose containers share the machine
  directory, each with a lane ready to verify
- **When** both request `verify` at the same moment and the machine has room
  for one
- **Then** exactly one is admitted, the other waits, and neither times out
  from load

### Scenario: a runner without a shared directory says so

- **Given** a container with no machine directory shared with other containers
- **When** an orchestration starts
- **Then** its announcement names best-effort admission, and no document or
  report claims exact accounting for that host

### Scenario: an operator sets the lane count

- **Given** `lanes = "auto"` and `max_lanes = 5`
- **When** the operator says eight lanes and twenty in flight
- **Then** the orchestration uses those numbers, and gates still queue at the
  runner

## Open questions

- **Rebase merge after a catch-up.** Answered by the spike
  ([docs/research/2270-rebase-merge-after-catch-up.md](../docs/research/2270-rebase-merge-after-catch-up.md)).
  Yes for a clean catch-up: after an update-branch merge commit, the rebase
  merge kept one commit per lane PR, and a linear-history ruleset accepted it.
  No for a catch-up that resolves a conflict: GitHub refuses that rebase merge.
  The rule is in § "When the default branch moves": for a sealed batch with a
  batch PR, created from the default branch, update-branch when it succeeds
  and the head reads `rebaseable: true`; a rebuild on a conflict or
  `rebaseable: false`; stacked and still-filling batches are rebuilt. Not yet
  tested: update-branch under the planned "Protect Batch" ruleset.
- **omator's `[rigor.by_risk]` map.** The shipped map is accepted as the
  default. omator has run `deep` on almost every issue, so the derived map
  lowers checking for its low-Risk issues unless omator sets its own. The
  rollout decides.
- **`rigor:*` labels.** They have never been used. Their place in the order
  is kept from v2.
- **What `max_agent_runs` counts today.** The v3 meaning is a lane's own
  sub-agents; the current enforcement point has to be checked against that.
- **Rebase-only default branch.** Restricting the default branch to rebase
  merges would stop a batch being squashed by mistake. It is a ruleset change
  and needs its own approval.
- **Merges under the maintainer's own login.** On 2026-12-04 the maintainer
  accepted, for now, that every merge there asks and that unprompted lane
  merges need a bot identity, and said he wants to revisit agent permissions
  soon. Challenge round 5 then tightened it: the agent does not merge into a
  batch under his login at all. That goes further than what he accepted and
  needs his confirmation. Any loosening is a security-relevant change with
  its own approval.
- **Second finder.** No data shows whether a second finder per round shortens
  the rounds. The first runs measure it.

## Notes

- Measurements, their windows and their limits are in the Problem section.
  Test-integrity counts were regular-expression counts; the diffs were not
  read.
- The existing merge queue (an ordered list with a promoted head and parked
  drafts) is a different thing from a batch and keeps its name. Under this
  spec it orders batch PRs.
- omator's `milestone/**` branch was an earlier form of this idea. It lived
  for more than a week, every unit was merged by hand, and it landed as one
  59,545-line commit that neither a human nor a reviewer could read. The
  limits, the agent merges and the per-issue commits answer those three
  failures.
