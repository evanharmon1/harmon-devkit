# Devflow v2 execution policy

`.devflow.toml` is the portable policy vocabulary behind the Dev Loop in
`AGENTS.md`. It separates two decisions:

- **rigor** selects how much review depth, breadth, time, and model capability
  a run receives;
- **strategy** selects how the implementation work is organized.

The TOML file is the source of truth for values. This guide explains how to
read it without duplicating its tunable numbers.

## Compatibility

The shipped policy declares `schema_version = 2`. Its structural contract is
`.devflow.schema.json`; unknown top-level keys are errors. A v2 consumer must
reject v1 and unversioned input with a migration diagnostic rather than guess
at an interpretation. The frozen `.devflow-conformance-v1.json` remains a v1
compatibility artifact. `.devflow-conformance-v2.json` is the corpus for v2
readers.

The reference reader is `ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs` —
a **vendored skill asset**, not a repository-root script
([#974](https://github.com/evanharmon1/harmon-devkit/issues/974)): `task sync:skills`
ships `ai/skills/` and nothing from `scripts/`, so the whole dev-flow v2 runtime
lives with the skills that call it — shared parts in the `dev-flow-support`
package, single-owner parts in the owning skill's own `assets/`. In a consumer
repository the same file is `.claude/skills/dev-flow-support/assets/devflow-policy.mjs`.
It parses TOML, accepts
an already-authorized rigor/strategy request, resolves the selected profile,
and cross-validates registry and Taskfile references. It deliberately does not
authenticate GitHub actors, read labels, reconcile label conflicts, or arm a
workflow; those are consumer trust boundaries. A consumer applies the
precedence below and passes the resulting request to the reader: the rigor and
strategy, who chose the rigor (`--rigor-source operator|label`, echoed back as
`rigor.chosen_by`, which is null when no rigor is passed), role-tier
overrides already split into operator instructions (`--tier-overrides`) and
authorized `tier:<role>:*` labels (`--tier-labels`), the issue's classification
and stored Tier (`--risk`, `--complexity`, `--stored-tier`), and any pin (`--pinned-tier` with
`--pin-marker-trusted` / `--pin-value-trusted`). The reader owns the order those
resolve in, not the trust decisions behind them.
`scripts/test-devflow-config.sh` checks both dogfood copies and exercises the
reader. Generated repositories receive the declarative policy and schema; the
reader is distributed separately at a pinned harmon-devkit release.

## Schema v3 (in progress)

`.devflow.schema.json` also accepts `schema_version = 3`, the shape in
[specs/dev-flow-v3.md](../../specs/dev-flow-v3.md) § "File shape (schema v3)".
This repository's own policy stays v2 until
[#2318](https://github.com/evanharmon1/harmon-devkit/issues/2318).

The stage skills accept a v3 policy but do not operate under it yet
([#2268](https://github.com/evanharmon1/harmon-devkit/issues/2268)). `detect`
reports a v3 file as shape `v3` and exits 0, or as `mixed` when it also
carries an older-shape key, and every vendored skill's `policy-contract.json`
lists versions 2 and 3. A stage that resolves the policy (the exit engine,
`record-pass.sh`, the handoff driver) stops on a v3 resolution as
**indeterminate**, naming the semantics that are not resolved yet (breadth,
gates and tier offsets:
[#2263](https://github.com/evanharmon1/harmon-devkit/issues/2263) to
[#2265](https://github.com/evanharmon1/harmon-devkit/issues/2265)). It is not
refused as an older shape. A mixed file is refused, with a repair that names
its stray keys.

`resolve` reads a v3 file
([#2261](https://github.com/evanharmon1/harmon-devkit/issues/2261)) into the
spec's two scopes for one orchestration and one lane:

- **`orchestration`**: `[orchestration]` (`tier`, `lanes`, `max_lanes`,
  `max_in_flight`, `max_filling_batches`), overridden by the selected
  `[profile.<name>]`. `--profile <name>` selects it. `[profile.*]` replaces v2's
  `[run.*]`: a v3 file containing `[run.*]`, or `--run` against a v3 file, is
  refused with a message naming `[profile.*]`.
- **`run`**: the rigor level and strategy, and the `[rounds.*]`, `[breadth.*]`
  and `[gates.<name>]` tables the level selects, plus its checker keys
  (`challenger_tier`, `reviewer_tier`, `integrator_tier`, `effort`,
  `implementer_tier_bump`). The fix-push cap is read from `[rounds.*].fix_pushes`
  and reported under that name only. A v3 `remediation` key is refused, naming
  `fix_pushes`.

Every value is reported as `{ "value": …, "source": … }`. The source is one of:

- `operator`: an explicit instruction;
- `profile`: the selected `[profile.*]`;
- `label`: `--rigor-source label` or `--strategy-source label`;
- `derived`: selected by the rigor level, or for the rigor itself,
  `[rigor.by_risk]` of the effective Risk;
- `default`: the repository's own `[orchestration]` or `default_*` value.

An operator value records what it replaced under `overrides`. That covers
`--lanes <auto|n>`, `--max-in-flight <n>`, `--rigor`, `--strategy` and
`--breadth`. An operator lane count above `max_lanes` raises `max_lanes` with it,
so eight lanes under `max_lanes = 5` means eight. An operator value wins over the
profile. A profile replaces a label value with a `profile-override` warning.
`--profile`, `--lanes` and `--max-in-flight` are refused against a policy that
is not v3.

The reader resolves `challenge_finders` and `review_finders` as counts per
round. Supply `--finder-evidence <file.json>` to identify the implementer's
family and map each available finder ID to its family. For example, this
snapshot reports two available finders for a GPT implementer.

```json
{
  "implementer_family": "gpt",
  "available": { "codex-adversarial": "gpt", "gemini-reviewer": "gemini" }
}
```

Omitting the file leaves availability unknown. An empty `"available": {}`
means no finder is usable. For each enabled stage, the reader selects from
its configured list, preferring distinct families and families other than the
implementer's. List order breaks ties. A `finder-list-short` warning identifies
each breadth level that requests more finders than the stage lists, even if
the run selected another level. When a registry is supplied, eligibility at
that stage is checked before family preference. Only primaries count toward
availability. A `finder_fallbacks` entry can substitute for one primary after
its runtime retry fails, so a usable fallback alone still leaves the stage
unavailable at resolution.

When at least one finder is usable but fewer than requested,
`[breadth].on_shortfall = "disclose"` (the default) selects the available
finders and records a `finder-shortfall` exception. With `"refuse"`, resolution
fails with exit 1, even without evidence if the configured list is already
too short. An enabled stage with no usable finder fails under either setting.

`max_parallel_agents` limits concurrent sub-agents and `max_agent_runs` limits
their total runs for the lane's own work. Neither counts the lane lead or
review passes dispatched by the flow. The reader checks the strategy's
topology against the run limit and, for parallel coordination, the concurrent
limit. A lead with workers needs `min_agents - 1` sub-agents. A council needs
all `min_agents` proposers, plus one run if it dispatches synthesis.

A successful v3 resolution always exits 3 (resolved, indeterminate). Finder
cross-validation runs when a registry is supplied: a listed finder that is
unknown, or whose kind, role or stage affinity cannot run at its stage, is an
error and exits 1, and the `prompt_file` of an agent finder in the governing
registry is reported in `governing_inputs`. The remaining registry checks,
tier offsets
([#2263](https://github.com/evanharmon1/harmon-devkit/issues/2263)) and gate
semantics ([#2265](https://github.com/evanharmon1/harmon-devkit/issues/2265))
are still pending. The reader applies `--risk` to rigor (below) and reports
`--complexity`, `--stored-tier`, `--pinned-tier`, `--tier-overrides` and
`--tier-labels` as unapplied. V3 refuses per-run finder selection and overrides.

The merge-base rule below applies to v3 unchanged. The merge base governs with
every operator selection, whichever shape each document is. A branch policy of
the same shape is validated under those selections; one of the other shape is
validated with none of them, because they name the governing document's tables.
A branch that moves the policy to v3 therefore resolves the merge base's v2
values, and `--run` or `--breadth` reaches that v2 base. A v3 candidate's
`finder-list-short` warnings and finder validation errors appear under
`branch_cross_validation`. They are advisory. Only the governing registry
can constrain the run's selection or supply its prompt paths.

That holds only when the merge base already contains this reader. A v3
migration branch whose merge base predates it is governed by an older reader,
which refuses the v3 branch with exit 1. Land the reader upgrade first and
update the migration branch to a base that contains it. The operator-pinned
reader in "First adoption" (dev-flow-support skill) applies only when the
merge base predates the reader altogether, not to a base whose reader merely
lacks v3 support.

The trust boundary is launching the materialized merge-base reader directly.
`--closure <dir>` on a reader the branch launched is only a hand-off: that
module and its imports have already run, so passing it a closure path cannot
create the boundary. It moves the work to the trusted copy before this reader
resolves anything. `--profile`, `--lanes` and `--max-in-flight` cross into a
`--closure` reader only when it carries their capability marker; an older reader
is refused rather than left to drop them.

The `orchestration`/`run` output comes only from the command line. A library
caller of `resolvePolicy` receives it only with `acceptSchemaV3: true`. Every
other caller, including the stage entry points that import the reader, goes
through resolveStagePolicy: they accept a v3 file and stop on its resolution
as indeterminate (see above).

### Rigor from Risk (v3)

A v3 rigor follows the issue's Risk
([#2262](https://github.com/evanharmon1/harmon-devkit/issues/2262)). The first
match wins:

1. `--rigor <level>` (an operator instruction for this issue);
2. `--orchestration-rigor <level>` (one for the whole orchestration);
3. the selected profile's `rigor`;
4. `--rigor <level> --rigor-source label` (a trusted `rigor:*` label);
5. `[rigor.by_risk]` of the effective Risk;
6. `default_rigor`, when there is no Risk.

An operator entry carries `scope` (`issue` or `orchestration`). Every
`[rigor.by_risk]` value must name a level on `rigor_order` that has its own
`[rigor.<level>]` table. The reader checks this on every resolution.

The **effective Risk** is what the derived rigor, landing alone and the
ultrareview recommendation read. It starts from the Risk when the orchestration
started:

- `--risk-at-start <risk|none>` sets that start Risk, with
  `--risk-at-start-actor <login>` and `--risk-at-start-trusted` recording who
  set it.
- `--risk-accepted <risk>` is the highest raise this orchestration already
  applied.
- `--risk` is the current Risk.

A raise, by Risk rank alone, applies at once. A fall below the higher of the
start Risk and the accepted Risk is a decrease. It is ignored until
`--risk-decrease-confirmed <risk|none>` names the current value. An issue with
no Risk at the start ran at `default_rigor`. A first Risk that derives a lower
level therefore holds the rigor at `default_rigor` until the maintainer
confirms that Risk, while the effective Risk itself still rises.

The output carries `run.risk`: `current`, `start`, `accepted`,
`effective { value, source }`, `ignored_decrease`, `confirmed_decrease`,
`held_at_default` and `governs`. A top-level `exceptions` list carries what the
opening announcement and the exceptions report must show:

- `rigor-off-default`: a rigor other than the derived level, with its
  direction, source and scope;
- `rigor-below-default`: a run below `default_rigor`;
- `rigor-held-at-default`: a first Risk held at `default_rigor`;
- `risk-decrease-ignored`: a decrease that has not been confirmed;
- `risk-start-missing`: no start Risk was supplied, so a decrease cannot be
  detected. This one is also reported as indeterminate.

The rigor flags are refused against a policy that is not v3. `--closure` passes
them only to a reader carrying the `devflow-rigor-by-risk-v1` marker.
`tier-inputs.mjs` translates `risk_at_start`, `risk_accepted`,
`risk_decrease_confirmed` and `operator.orchestration_rigor` into these flags.

## Resolution

Resolve rigor and strategy in this order:

1. explicit, attributable operator instruction;
2. trusted `rigor:*` or `strategy:*` issue labels;
3. `default_rigor` or `default_strategy`;
4. the reader's built-in fallback when the policy file is absent, or when
   `--merge-base-policy-absent` explicitly declares an absent merge-base policy.

Use `--merge-base-policy-absent` for a branch that adds `.devflow.toml`.
It requires an existing `--policy` file and cannot be combined with
`--merge-base-policy`. The candidate is validated independently; built-in
values govern the run. An empty `--merge-base-policy ""` is a usage error
(exit 2), never permission for the branch policy to govern. Invalid flag
combinations (including `--rigor-source` without `--rigor`) or malformed operator `--tier-overrides` /
`--rigor-source` values exit with usage status 2. Successful resolution exits
0; invalid policy exits 1. Exit 3 means resolved but indeterminate:
cross-validation could not finish (no registry was supplied, or no gate-target
list from `--task-targets` / `--taskfile-dir`), or the derived Tier could not
be computed where it decides the implementer tier.

With no policy file and no requested registry, the built-in fallback is
determinate: resolution exits 0 with no registry indeterminate, provided
the other cross-validation checks complete. A present policy without a
supplied registry still exits 3. An explicitly requested registry file
that cannot be read (`--registry <missing>`) still exits 2. Merge-base
governance is unchanged: `--merge-base-policy-absent` without a governing
`--merge-base-registry` still exits 3.

The **implementer** tier has two more rungs (ADR 2026-09-30 D5). Strongest
first:

1. an operator tier instruction;
2. the pinned Tier;
3. a `tier:implementer:*` label, or the profile of a rigor the operator or a
   `rigor:*` label chose;
4. the derived Tier (see "Issue Tier" below);
5. the `default_rigor` profile.

A tier input refines whatever profile resolved, so an operator *rigor*
instruction selects the profile and a pin still sets its implementer tier; an
operator who means to displace a pin gives a tier instruction. Pass a rigor to
the reader only when the operator or a `rigor:*` label chose it — a rigor that
is merely the default does not outrank the derived Tier. The other four roles
resolve operator tier > label tier > profile.

Rigor conflicts resolve to the strongest known label using `rigor_order`.
Strategy conflicts are ambiguous: interactive runs ask, while unattended
automation warns and uses `default_strategy`. Unknown label values are
ignored. Labels are advisory and arm nothing; Foreman's trusted-actor and
arming policy remains in `.foreman.toml`.

When a change edits `.devflow.toml`, `agent-registry.json`, or the policy
reader, every governing value and the reader itself comes from the merge-base
copies. Branch-controlled policy cannot lower its own review. An explicit
operator instruction may still override that result and must be disclosed.
The trusted broker materializes and invokes that merge-base reader directly;
an option interpreted by the branch reader would run too late, after the
branch-controlled module and its imports had already loaded.

## Rigor profiles

Each `[rigor.<level>]` profile points to:

- one `[rounds.*]` policy;
- one `[breadth.*]` envelope;
- concrete tiers for orchestrator, implementer, challenger, reviewer, and
  integrator;
- whether tier escalation is permitted.

`rigor_order` is the only ranking of rigor names. The five `*_tier` fields use
`tier_order`; role floors and other cross-field invariants are enforced by the
reader. Only an unqualified operator tier instruction targets the implementer;
`tier:<role>:<value>` targets exactly one role. An unqualified `tier:<value>`
label is not a role override — it is the issue's stored Tier (a cache of the
derived Tier, or, with `tier:pinned`, the pinned Tier). Every off-profile role
choice is visible in the PR body.

## Rounds and convergence

The selected `[rounds.*]` table supplies separate ceilings for:

- `challenge`: adversarial confidence passes;
- `review`: verification confidence passes;
- `integration`: current-head cloud-review cycles;
- `remediation`: integration-stage fix pushes.

Only a cycle that reviews something new is charged against `integration`. A
cycle whose head differs from the last reviewed head **only** by a base merge
that changed nothing under review re-reads identical code by construction, so
it is exempt: it runs, and it spends a separate ceiling of the same size —
which the reader exposes as `integration_exempt` — rather than `integration`.
Exempt is not free, and the separate ceiling is why: otherwise a busy base
branch could spend a whole run on re-reviews of code nobody changed. A merge
that resolves a conflict, or that touches any file the change under review
touches, is ordinary work and charges normally. The ceiling is derived, never
authored. On the operating path it equals `integration` — including at 0, where
cloud review is off and there is no cycle of either kind to run. The one
exception is a **historical merge-base decode**: a legacy or v1 policy spends
integration and remediation from a single shared total and knows no exemption,
so the ceiling resolves to 0 there even where `integration` is positive.
Granting exempt cycles on that path would hand a branch budget its merge-base
policy never allowed. A run's ledger names which
counter each cycle spent, so `round n/cap` stays honest.

The reader defines the two ceilings; the integration stage spends them. The
exemption therefore takes effect only once that stage's implementation
accounts for it — until then its single cycle counter governs, no cycle is
exempt, and a cycle ordinal above `integration` is rejected by the readiness
gate as `codex-cap-mismatch`.

A PR that falls behind its base is caught up at the gate in a fixed order:
GitHub **update-branch** first (merge mode, pinned to the captured head with
`expected_head_sha`, never `--rebase`, after re-reading `baseRefName`), then
**CI** on the new head, then, where Codex cloud review is enabled and the
`integration` cap is positive, **`carry`** or the ordinary current-head cycle.
Where available, use the integrate skill's `assets/update-branch.sh` helper.
Before any further local commit, explicitly fetch the PR's head repository and
branch, fast-forward to the recorded catch-up OID, and confirm `HEAD` equals it.
A server-side catch-up authors no bytes, so it runs no local round gate or
secret scan and spends no `remediation` round; the readiness gate's CI
condition gates it. That head counts only if its parents are exactly the
captured head, then the base tip, its committer is `GitHub <noreply@github.com>`,
and its web-flow signature verifies; any other head is a newer push, which
restarts the gate.
A genuine merge refusal, or a base merge that must ship with a fix, falls back
to a local merge, which is an ordinary remediation round.
`AGENTS.md` § "Policy invariants" states the standard path and fallback.
That order is for agent and human PRs. A Renovate PR is never caught up with
update-branch or a local merge: a commit Renovate did not author stops it
rebasing the branch. Renovate rebases it itself (`rebaseWhen` is
`behind-base-branch`), and ticking its rebase checkbox requests that sooner;
`AGENTS.md` § "Policy invariants" also covers recovering a branch that
already took a manual catch-up.

A base catch-up merge is tried for a **carry** before the exemption. When the
change's canonical diff digest against the new base is identical to the one a
clean verdict already covered, that verdict attests the new head too: no review
runs and neither ceiling is spent, though CI still re-runs in full and the
ledger names the head as carried. The exemption covers what a carry cannot
prove. Carry takes effect only once every surface that must recognise it does —
the checker, readiness gate, integrator agent, and the `dev-flow-support`
result schemas and validator, all vendored through the skills pin at
harmon-devkit `v0.47.0` or later — and until then every head is reviewed on its
own.

It also supplies `min_rounds` and the run-wide `wall_clock_min`. A cap is a
ceiling, never a quota. Zero disables only the named heuristic activity; it
does not weaken tests, security, CI, branch protection, or human approval.

`[convergence]` is data, not prose. The composed `converged` predicate and
`diverging` predicate are evaluated from schema-bound round evidence. A rigor
profile may provide a `[rigor.<level>.convergence]` table that replaces one or
both outcomes with a full composed expression, but only where the replacement
tightens the matching catalog value. The permitted predicate names and
parameter keys are closed by the schema and reader.

## Breadth and spend

The selected `[breadth.*]` envelope bounds total agent runs and parallelism.
Both v2 and v3 check whether the strategy fits the numeric limits. For
lead-and-workers, v2 counts the lane lead while v3 excludes it from both
limits; for independent-proposals both versions count every proposer and add
one run only for synthesis. V2 also checks
council's distinct-family requirement against the configured implementation
pool, the implementer role's eligible families and tier, and the registry.
V3 does not yet check that requirement.
Confidence passes spend the rounds envelope rather
than decrementing implementation breadth, but fail-closed validation still
requires the numeric allowance to cover each configured primary finder's one
retry so no shipped rigor begins with an impossible finder contract.

Optional `[spend.*]` tables are declarative ceilings, selected by an optional
`spend` pointer on each `[rigor.*]` profile. A missing pointer or measurement
is reported as unenforced, never represented as observed compliance. Foreman
intersects resolved policy with its own operational ceilings.

## Gates

`[gates]` maps lifecycle events to bare Taskfile target slugs. Values may not
contain spaces or slashes; consumers compose `task <target>`. `docs_only_paths`
is an allowlist used to select the documentation round gate. The policy names
the pre-PR target, but a supervisor may keep a stronger composed gate until a
marker-backed prerequisite proves earlier gates ran for the current head.

## Review guidelines

`[review_guidelines]` names the one copy of the repository's reviewer
instructions — review priorities, the normative P0–P3 severity scale, and the
repository's own invariants — so the local finders and the PR-side reviewers
read the same text. All four keys are optional and every value is a string:

- `file` — a repo-relative POSIX path to the canonical file
  (`docs/review-guidelines.md` by convention). It may not start with `/` or
  `-`, contain a `..` segment, a backslash or NUL, or exceed 255 bytes.
- `text` — an inline alternative for a small repository, at most 16 KiB.
  Setting both `file` and `text` is refused.
- `challenge_focus` / `review_focus` — at most 2 KiB each, appended to the
  matching local pass only when the CLI is given no focus text of its own.

Unknown keys are refused. The table cannot be named `[review]`: a non-empty
`[review]` table is a v1 marker, and a v2 file carrying one is refused as
mixed. The reader never opens the file; it projects the table as
`review_guidelines` in its JSON (every key present, unset keys `null`; the
whole object `null` when the table is absent) and names the source on its
`review guidelines:` text line. The caller reads the table and the file from
the review's **base revision**, never the reviewed tree
(`scripts/codex-review.sh`; see `docs/guides/codex-review.md`), and a branch
that edits `.devflow.toml` is already governed by the merge-base rule above.
A reader that predates the table ignores it, and the finder then falls back
to the conventional path at that revision.

## Roles, stages, and the registry

`[role.*]` declares a baseline tier plus ordered model-family and harness
preferences for the five roles. A preference is ordered any-of: consumers use
the first configured and available entry, fall over only under the declared
policy, and disclose substitutions. An omitted harness list means no fixed
harness preference; it is not an empty allowlist.

`[stage.*]` maps stages to actors in `agent-registry.json`:

- `finders` and `finder_fallbacks` reference registry finder slugs;
- `pool` references harness slugs;
- every array is monomorphic and has the semantics documented beside it in
  `.devflow.toml`;
- `[stage.integration].review_trigger`, the one scalar, sets when the
  integration stage requests its PR-side reviews relative to CI on the head:
  `after-ci` (the value when the key is absent), `with-push`, or
  `after-ci-first`. Any other value, or the key on another stage, is refused.
  The reader reports it as `stages.integration.review_trigger` in its JSON and
  on the `stage[integration]` line of its text output. It changes timing only
  — never the readiness gate, which finders run, or the cycles the rounds
  policy requires — and its trade-off and cap note sit beside it in
  `.devflow.toml`.

The registry is authoritative for role result schemas and permitted writes,
finder surfaces and stage eligibility, harness capabilities, and each model's
tier. A configured slug that is present but ineligible for the requested
stage is an error just like an unknown slug.

## Strategy

Each `[strategy.*]` table defines topology, planning, delegation, optional
coordination/selection/synthesis behavior, minimum agents, and human gates.
Constitutional approvals such as merge, release, destructive actions, and
credential-store writes are never configurable strategy gates.

The `distinct_families` setting is meaningful for council selection: the
configured pool must be capable of supplying the requested number of distinct
families. The policy reader validates strategy shape and its compatibility
with the resolved breadth envelope.

## Session defaults

The optional `[session_defaults]` table records repository-level defaults for
the start-of-session `/orchestrate` intake answers (both schema v2 and schema
v3). Every key is optional; a policy file that omits the table or omits
individual keys — as well as the absent-policy fallback and historical
merge-base decode — resolves to the documented defaults below.

**Reader support only today.** This change makes `devflow-policy.mjs` resolve
and validate `[session_defaults]`; no shipped skill reads it yet. The
start-of-session intake (`#2514`) and the status board renderer (`#2515`) are
the planned consumers. Setting any key in `[session_defaults]` today changes no
orchestrator behavior, including post-merge teardown.

**Per-slate override contract.** When those consumers read `[session_defaults]`,
the resolved values supply the recommended intake defaults, and an operator's
per-slate answer overrides the policy default (recorded in the slate plan and
disclosed as an off-default resolution in the pull request body).

| Key | Allowed values / bounds | Default |
| --- | --- | --- |
| `dispatch_order` | `orchestrator-choice`, `highest-impact`, `largest`, `smallest`, `priority-labels`, `as-listed` | `orchestrator-choice` |
| `refill_freed_slot` | boolean | `true` |
| `mid_session_additions` | `none`, `same-milestone`, `any-ready`, `ask` | `same-milestone` |
| `end_condition` | `slate-done`, `wall-clock`, `merge-ready-count`, `usage-limit` | `slate-done` |
| `end_merge_ready_count` | integer in `1..100`; required when `end_condition = "merge-ready-count"`, refused under any other mode | `null` |
| `end_wall_clock_minutes` | integer in `1..10080`; required when `end_condition = "wall-clock"`, refused under any other mode | `null` |
| `on_usage_limit` | `pause-until-reset`, `switch-family`, `wrap-up` | `pause-until-reset` |
| `follow_up_filing` | `required-only`, `anything-useful`, `none`, `ask-each-time` | `required-only` |
| `always_ask` | array of unique strings from `scope-changes`, `cap-overrides`, `fence-expansions`, `family-fallback`, `follow-up-issues`, `off-default-rigor`; must include `scope-changes` and `cap-overrides` | `["scope-changes", "cap-overrides"]` |
| `lane_permission_prompts` | `single-approval-only`, `ask-operator` | `single-approval-only` |
| `escalation_channel` | `chat-only`, `push-notification` | `push-notification` |
| `teardown_after_merge` | table of optional booleans `branches`, `worktrees`, `tabs`; `branches = true` requires `worktrees = true` (after defaults apply) | `{ branches = true, worktrees = true, tabs = true }` |
| `run_retro` | boolean | `true` |
| `status_board_cadence_minutes` | integer in `1..1440`; status board posting cadence only (distinct from `lane-watch.sh --heartbeat-minutes`, and changes nothing about the watcher) | `30` |
| `status_board_style` | `combined`, `table-only`, `cards-only` | `combined` |

**Cross-field rules.** `end_condition = "merge-ready-count"` requires
`end_merge_ready_count`, `end_condition = "wall-clock"` requires
`end_wall_clock_minutes`, and setting either threshold under a different
`end_condition` mode is refused. In `teardown_after_merge`, setting
`worktrees = false` while `branches` is `true` (explicitly or by default) is
refused because a branch still checked out in a retained worktree cannot be
deleted.

**Session behavior only, never gates.** No key or value in `[session_defaults]`
can disable a deterministic gate, a handoff-check condition, or a mandatory
human approval. The reader refuses unknown keys (in `[session_defaults]` or in
`teardown_after_merge`), wrong types, out-of-range numbers, duplicate
`always_ask` entries, and any value that attempts to weaken gates or approvals
— including an `end_condition` that promotes or merges, removing
`scope-changes` or `cap-overrides` from `always_ask`, widening
`lane_permission_prompts` beyond `single-approval-only`, or silencing
`escalation_channel`.

**Merge-base rule and rollout limitation.** `[session_defaults]` falls under
the same merge-base rule as every other `.devflow.toml` table: the trusted
caller materializes and runs the **merge-base** reader, so a branch that adds
or edits `[session_defaults]` is validated for `[session_defaults]` only once a
reader that knows `[session_defaults]` is the merge-base reader. While the
merge-base reader predates `[session_defaults]`, it ignores the table (even on
a misspelled key) and resolves without `session_defaults`; until a
table-aware reader lands on the merge base, running the branch's own reader
directly is the only check for `[session_defaults]`. Once the merge-base reader
knows the table, it validates the branch copy (refusing malformed or
gate-bypassing edits with exit 1) while governing from the merge-base copy (or
the documented defaults when the merge base omits the table or predates v2).

The reader exposes the resolved table under `session_defaults` in its JSON
output (as plain values in v2, and as `{ value, source: "default" }` entries
in v3) and on its `session_defaults:` text line. The policy file, its JSON
Schema, and `AGENTS.md` receive the table upstream from `harmon-init`
(`evanharmon1/harmon-init#2290`).

## Result contracts

Agent results are wrapped in `ai/schemas/result.envelope.schema.json` and use
the role payload schemas. `ai/schemas/result.schema.json` is the composed
entry point. Orchestrator-owned adjudication batches and mutable run records
use `adjudication.schema.json` and `run.schema.json`; they are not agent result
envelopes. `ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs` provides the receipt and
cross-document checks JSON Schema alone cannot express.

## Consumer checklist

A v2 consumer must:

1. validate schema version and reject legacy input with a migration hint;
2. resolve from one coherent policy/registry/reader revision;
3. apply the precedence and merge-base rules above;
4. validate referenced task, role, harness, family, and finder slugs, including
   finder stage eligibility;
5. compute exits from validated evidence and the selected convergence policy;
6. disclose off-default, off-profile, fallback, and unenforced-spend outcomes;
7. leave arming, credentials, external writes, promotion, and merge to their
   separate authorization boundaries.

For the full design rationale and lifecycle model, see harmon-devkit's
`specs/dev-flow-v2.md`. For local operating mechanics, follow `AGENTS.md` and
the compatible stage skills vendored into the repository. A stage skill whose
config-shape section does not explicitly support v2 `[rounds.*]` and
`[breadth.*]` is not a v2 policy reader; `AGENTS.md` routes that case to its
fallback procedure until a compatible released skill is pinned.
