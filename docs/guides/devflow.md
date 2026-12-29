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
at an interpretation. The corpus for v2 readers is
`ai/skills/universal/dev-flow-support/assets/.devflow-conformance-v2.json`,
which ships with the reader. harmon-init keeps its own copy and the frozen v1
corpus, `.devflow-conformance-v1.json`, at its root.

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
harmon-init's own tests check both dogfood copies and exercise the
reader. Generated repositories receive the declarative policy and schema; the
reader is distributed separately at a pinned harmon-devkit release.

### Policy check in verify

Where `use_skills_sync` is on, `task verify` and CI run
`task test:devflow-policy`. It calls the vendored reader once with the defaults
and once per rigor level, because one call checks only the profile it resolves.
The per-level calls keep the default breadth, so a `default_strategy` that does
not fit a smaller level's breadth is not an error. The task fails when the
reader does not accept the file, and prints the reader's own message: a missing,
non-integer, or negative cap, a dangling `[rounds.*]` pointer, an unknown
`default_rigor`, a gate that names no Taskfile target, or a file the reader
cannot parse. A resolution the reader reports as indeterminate (exit 3) fails
too. A gate must name a Taskfile target that has a `desc`, because the reader
lists targets the way `task --list` does.

- **Cost.** The check needs `use_skills_sync` and the vendored `universal`
  category. It adds no tool: it runs on Node, `jq`, and `yq`, which other checks
  in `task verify` already need where the skills sync is on, with or without
  `use_node`. It takes a few seconds.
- **When it skips.** Before the first `task sync:skills` has vendored the reader,
  or without a `.devflow.toml`, it prints one line saying so and passes. A reader
  missing from an installed package fails. A repository without `use_skills_sync`
  has no such task.
- **What it does not catch.** It does not catch a fault in a strategy other than
  `default_strategy`, or a `[run.*]` table whose gates name no Taskfile target or
  whose strategy does not fit its breadth. Otherwise it is only as strict as the
  pinned reader: `v0.84.0`, for example, accepts a `min_rounds` above its cap and
  an unknown or mistyped optional key. The check reads the reader's schema v2
  result, so a schema v3 policy needs an update of this check first.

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

Operator selections, label `rigor`/`strategy` selections, and a profile's
`rigor` record the replaced `{ "value": …, "source": … }` under `overrides`
when the value differs (`--lanes <auto|n>`, `--max-in-flight <n>`,
`--orchestration-rigor`, `--rigor`, `--strategy`, `--breadth`,
`--full-gate-runs`, and `--max-concurrent-full-gates`). A profile that replaces
an orchestration value or a label `strategy` records no `overrides` entry. An
operator
lane count above `max_lanes` raises `max_lanes` with it, so eight lanes under
`max_lanes = 5` means eight. An operator value wins over the profile. A profile
replaces a different label value with a `profile-override` warning.
`--profile`, `--orchestration-rigor`, `--risk-at-start`,
`--risk-decrease-confirmed`, `--risk-accepted`, and `--finder-evidence` are
refused against a governing policy that is not v3. So are `--lanes` and
`--max-in-flight` before the harmon-devkit release that carries
evanharmon1/harmon-devkit#2659.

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

Omitting the file leaves availability unknown when the stage lists finders (an
enabled stage with no configured finders fails). An empty `"available": {}`
means no finder is usable. For each enabled stage, the reader selects from its
configured list, preferring distinct families first (other families ahead of the
implementer's own, with the first own-family finder ahead of repeated other
families). List order breaks ties within each group. A `finder-list-short`
warning identifies each breadth level that requests more finders than the stage
lists, even if the run selected another level. When a registry is supplied,
eligibility at that stage is checked before family preference. Only primaries
count toward availability. A `finder_fallbacks` entry can substitute for one
primary after its runtime retry fails, so a usable fallback alone still leaves
the stage unavailable at resolution.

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
([#2263](https://github.com/evanharmon1/harmon-devkit/issues/2263))
and gate semantics
([#2265](https://github.com/evanharmon1/harmon-devkit/issues/2265))
are still pending. The reader applies `--risk` to rigor (below) and reports
`--complexity`, `--stored-tier`, `--pinned-tier`, `--tier-overrides` and
`--tier-labels` as unapplied. V3 refuses per-run finder selection and
overrides (`--add-finder`, `--select-finder`, `--finder-overrides`, and
`--run-id`, exit 2).

The merge-base rule below applies to v3 unchanged. The merge base governs with
every operator selection, whichever shape each document is. A candidate policy
omits `--finder-evidence` (machine availability applies only to the governing
policy). A candidate of the other shape also omits the selection options
(`SELECTION_OPTIONS`, removed by `candidateOptions` in the vendored
`devflow-policy.mjs`); every other input reaches it unchanged.
A branch that moves the policy to v3 therefore resolves the merge base's v2
values, and `--run` or `--breadth` reaches that v2 base. A v3 candidate's
`finder-list-short` warnings and registry finder validation errors appear under
`branch_cross_validation` and are advisory. Candidate availability failures
(such as an empty finder list for an enabled stage, or a configured shortfall
under `on_shortfall = "refuse"`) still refuse with exit 1 and emit no
`branch_cross_validation`. Only the governing registry can constrain the run's
selection or supply its prompt paths.

That holds only when the merge base contains a reader with v3 support; a reader
without v3 support resolves or refuses a v3 candidate by its own rules. Land the
reader upgrade first and update the migration branch to a base that contains it. The operator-pinned
reader in "First adoption" (dev-flow-support skill) applies only when the
merge base predates the reader altogether, not to a base whose reader merely
lacks v3 support.

The trust boundary is launching the materialized merge-base reader directly.
`--closure <dir>` on a reader the branch launched is only a hand-off: that
module and its imports have already run, so passing it a closure path cannot
create the boundary. It moves the work to the trusted copy before this reader
resolves anything. `--profile`, `--lanes` and `--max-in-flight` cross into a
`--closure` reader only when it carries the `devflow-schema-v3-scopes-v1`
marker, and `--finder-evidence` only when it carries
`devflow-finder-evidence-v1`; an older reader is refused rather than left to
drop them.

The `orchestration`/`run` output comes only from the command line. A library
caller of `resolvePolicy` receives it only with `acceptSchemaV3: true`;
without that option, `resolvePolicy` refuses a v3 file as a non-v2 shape
(`PolicyError`). Stage entry points go through `resolveStagePolicy`, which
accepts a v3 file and stops on its resolution as indeterminate (see above).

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
- `--risk` is the current Risk (omit `--risk` for an unset Risk; `--risk none`
  is read as unknown, not as removal).

A raise, by Risk rank alone, applies at once. A fall below the higher of the
start Risk and the accepted Risk is a decrease. It is ignored until
`--risk-decrease-confirmed <risk|none>` names the current value; because the
reader keeps no confirmed baseline, keep passing it on every resolution while
the current Risk still equals the confirmed value and drop it when Risk
changes. An issue with
no Risk at the start ran at `default_rigor`. A first Risk that derives a lower
level therefore holds the rigor at `default_rigor` until the maintainer
confirms that Risk with `--risk-decrease-confirmed` naming that Risk (when Risk
or default selects the rigor; an operator, profile, or label level overrides
the hold), while the effective Risk itself still rises.

The output carries `run.risk`: `current`, `start`, `accepted`,
`effective { value, source }`, `ignored_decrease`, `confirmed_decrease`,
`held_at_default` and `governs`. A top-level `exceptions` list carries what the
opening announcement and the exceptions report must show:

- `rigor-off-default`: a rigor other than the derived level, with its
  direction, source, and (when `source` is `operator`) scope;
- `rigor-below-default`: a run below `default_rigor`;
- `rigor-held-at-default`: a first Risk held at `default_rigor`;
- `risk-decrease-ignored`: a decrease that has not been confirmed;
- `risk-start-missing`: no start Risk was supplied, so a decrease cannot be
  detected. This one is also reported as indeterminate.

The six v3 rigor inputs (`--orchestration-rigor`, `--risk-at-start`,
`--risk-at-start-actor`, `--risk-at-start-trusted`, `--risk-accepted`, and
`--risk-decrease-confirmed`) are refused against a policy that is not v3, and
`--closure` passes them only to a reader carrying the
`devflow-rigor-by-risk-v1` marker (`--rigor`, `--rigor-source`, and `--risk`
also resolve against v2 and do not use that marker).
`tier-inputs.mjs` translates `risk_at_start`, `risk_accepted`,
`risk_decrease_confirmed` and `operator.orchestration_rigor` into these flags.

## Resolution

Under schema v2 (for v3 see "Schema v3 (in progress)" above), resolve rigor and
strategy in this order:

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

The **implementer** tier has two more rungs (ADR 2026-12-26). Strongest
first:

1. an operator tier instruction;
2. the pinned Tier;
3. a `tier:implementer:*` label;
4. the derived Tier (see "Issue Tier" below);
5. the resolved rigor's profile.

Choosing a rigor, by an operator instruction, a `rigor:*` label or a run
profile, selects the profile but never displaces a pin or the derived Tier. So a
high rigor does not raise the implementer of an issue with a low Tier; to set
that tier, give an operator tier instruction. Pass a rigor to the reader only
when somebody chose it: if an issue's classification yields no Tier (it is
partial or invalid, or the policy has no matrix), a chosen rigor's profile
decides, while the default leaves the result indeterminate. An issue without any
Risk or Complexity takes the profile either way. The other four roles resolve
operator tier > label tier > profile.

The vendored reader follows this order from the harmon-devkit release that
carries harmon-devkit#2054. With an older skills pin, a chosen rigor's profile
still outranks the derived Tier.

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

Under schema v2, each `[rigor.<level>]` profile points to:

- one `[rounds.*]` policy;
- one `[breadth.*]` envelope;
- concrete tiers for orchestrator, implementer, challenger, reviewer, and
  integrator;
- whether tier escalation is permitted.

`rigor_order` is the only ranking of rigor names. The five `*_tier` fields use
`tier_order`; role floors and other cross-field invariants are enforced by the
reader. An unqualified operator tier instruction targets the implementer. Among
labels, only a role-scoped `tier:<role>:<value>` label and the pin are
overrides; a role-scoped label targets exactly one of the five roles. An
unqualified `tier:<value>` label is not a role override: on every owner type it
is the issue's stored Tier (maintainer decision 2026-10-01 — Tier is a label, not
an organization issue field), which a consumer passes as `--stored-tier` — the
cache the derived Tier is compared against — or, beside `tier:pinned`, as the
pinned value. Every off-profile role choice is visible in the PR body.

The ladder is `micro` → `economy` → `standard` → `frontier` → `apex`. Each rung
is a capability, independent of where the model runs: `micro` is the smallest
qualified model, hosted or self-hosted. `local` is a deprecated alias for the
bottom rung (ADR 2026-12-20; removal tracked by harmon-init#2299). A policy's declared
`tier_order` names the bottom rung — the canonical ladder, or the previous one
with `local` at the bottom, which resolves exactly as before. The other
spelling, wherever it appears (a role or profile tier, a matrix cell, a registry
model tier, a stored `tier:local`, a `tier:<role>:local` label, a pin, or an
operator instruction), resolves as the declared rung with a `tier-alias`
warning, never as unknown. A `tier_order` naming both spellings, or either one
above the bottom, is refused, naming the canonical ladder.

`adaptive` is retired as a tier value (ADR 2026-09-30 D8). A leftover
`tier:adaptive` label — a stored-Tier value that names no rung — resolves as if
absent, with a `tier-retired` warning;
`adaptive` as a configured role tier, a matrix cell, or an operator tier
instruction is rejected.

## Issue Tier

`[tier.matrix]` derives an issue's Tier from its Risk and Complexity
(ADR 2026-09-30 D4). Rows are Complexity (`xs` … `xl`), columns Risk
(`trivial` … `critical`), and every cell is a `tier_order` rung. The table is
optional; when present the reader validates all 25 cells whether or not a run
classifies an issue. `deriveTier(matrix, { risk, complexity })` is exported
for consumers that need the Tier alone.

- **Derive on read.** An unpinned issue's Tier is recomputed from Risk ×
  Complexity on every read. A Tier stored on the issue is a cache the reader
  compares against (`tier-cache-stale` when it disagrees), never an input — so
  a write that updated Risk or Complexity but failed to update Tier cannot be
  read as current, with or without a reconciler.
- **Indeterminate, never guessed.** A partial classification, an off-scale
  value, or a classified issue under a policy file that has no matrix leaves
  the derived rung indeterminate: the reader exits 3 when no stronger rung and
  no chosen rigor decides the implementer tier. With no governing policy, including an
  explicitly absent merge base, the built-in fallback keeps tiers inert:
  the classification is recorded as `inert`
  (`tier-inert-absent-policy`) and never applied.
- **The pin.** A human pins a Tier by setting it and adding `tier:pinned`. The
  pin is two independently mutable values, so it is honored only when the
  consumer verified the provenance of both the marker and the current value;
  otherwise the issue resolves as unpinned, with a `pin-untrusted` warning.
- **Implementer only.** The derived or pinned Tier sets the implementer tier;
  the other roles keep the resolved profile's tiers.
- **Disclosed, never corrected.** The reader reports `disclosures`: every role
  tier that differs from its profile (`off-profile-tier`), and every
  orchestrator, challenger, or reviewer tier left below the implementer
  (`role-tier-floor`). Both go in the PR body. An input-driven tier that no
  declared family has a model for is a `tier-unachievable` warning rather than
  a cross-validation error: the authored profile is still validated hard.

## Rounds and convergence

Under schema v2, the selected `[rounds.*]` table supplies separate ceilings for:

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

It also supplies `min_rounds`, the run-wide `wall_clock_min`, and an optional
`full_gate_runs` ceiling (integer in `1..100`; absent = unbounded, matching the
shipped default). `full_gate_runs` caps how many full definition-of-done gate
runs (`[gates].round_code`) one issue may spend. A red full gate stays red.
See `[gates].after_red_full_gate` for what a fix requires. A cap
is a ceiling, never a quota. Zero disables only the named heuristic activity; it
does not weaken tests, security, CI, branch protection, or human approval.

`[convergence]` is data, not prose. The composed `converged` predicate and
`diverging` predicate are evaluated from schema-bound round evidence. A rigor
profile may provide a `[rigor.<level>.convergence]` table that replaces one or
both outcomes with a full composed expression, but only where the replacement
tightens the matching catalog value. The permitted predicate names and
parameter keys are closed by the schema and reader.

## Breadth and spend

Breadth profiles (`[breadth.*]`) are named defaults. Starting with the
harmon-devkit release that carries evanharmon1/harmon-devkit#2659, the
vendored `dev-flow-support` reader lets you override each v2 limit with a
positive whole number. Use `--lanes` for
`max_parallel_agents` (lanes working at once), `--max-in-flight` for
`max_in_flight` (issues in flight), and `--max-agent-runs` for
`max_agent_runs` (agent runs per issue). With the shipped v2 defaults,
`--breadth standard --max-in-flight 6` raises the limit on issues in flight
from three to six and keeps three lanes and six runs per issue. That reader
rejects an issue limit below the lane count, so increasing `--lanes` may
also require increasing `--max-in-flight`. From that release on, the
`orchestrate` skill asks for these numbers when you customize a session and
passes them to that reader each time it resolves policy for the session.

In v3, `--lanes` and `--max-in-flight` control the orchestration, and only v3
accepts `--lanes auto`. The same release adds `--max-agent-runs` in v3 to
limit sub-agent runs within each lane.

Both v2 and v3 check whether the strategy fits the numeric limits; consumers
report the incompatibility rather than substitute another topology or widen the
envelope. For `lead-and-workers`, v2 counts the lane lead while v3 excludes it
from both limits; for `independent-proposals`, both versions count every
proposer and add one run only for synthesis. V2 also checks council's
distinct-family requirement against the implement-stage pool, counting only
fixed-family harnesses, because a broker harness's family is chosen at runtime.
V3 does not yet check that requirement. Confidence passes spend the rounds
envelope; they never consume implementation breadth.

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

`[gates]` also accepts an optional `max_concurrent_full_gates` ceiling (integer
in `1..100`; absent = unbounded, matching the shipped default). It caps how many
lanes of a slate may run the full gate (`[gates].round_code`) at once. Together
with `[rounds.<policy>].full_gate_runs`, it limits the work the orchestrator
and agents can start. The pre-push hook does not enforce the full-gate budget.
Required CI checks on the pull request remain authoritative.
Once the budget is spent, an agent pushing its own fix may use the lighter
gate if the last full gate was green. On a clean tree run `[gates].round_docs`,
targeted tests for the touched files, then `[gates].secret_scan`. This requires
different `round_docs` and `round_code` targets, no base merge, and required
PR CI that will run the full gate on that exact head. Name the last full
gate's commit and what changed since in the PR body. Other code pushes
require the full gate or must stop and ask the operator.

After a red full gate with no budget left, `[gates].after_red_full_gate`
defaults to `ask` (stop and ask the operator). With `lighter-gate`, the agent
may use the lighter gate under the same conditions only after identifying
and fixing the cause and naming the red run, its commit and what changed
since in the PR body. The lane then continues to the draft pull request.
The schema accepts only these two values. Where nothing checks the file,
any other value counts as `ask`.
Once the budget is spent, an indeterminate full gate (a hang, a killed run
or a run with no exit line) stops the lane under either setting.
With budget left, the lane may run the full gate again.
The merge-base copy of the setting governs unless the operator instructs
otherwise for one run. Disclose that instruction in the PR body as an
off-default resolution. The policy reader vendored from harmon-devkit does
not read this key yet. It prints no `after_red_full_gate` field, does not
check the value and has no option for it, so read the key from the merge-base
copy of `.devflow.toml`. The harmon-devkit push tool and stage skills still
stop after a red full gate until a release reads this key.

`[run.<name>.gates]` accepts only target slugs and `docs_only_paths`.
`scripts/ci-changes-classify.sh` accepts a bare numeric
`max_concurrent_full_gates` token under `[gates]` while keeping every other
`[gates]` key a quoted string, so a docs-only diff still classifies as docs-only
once the key is set.

**Reader output, overrides, and compatibility.** The reader resolves
`rounds.full_gate_runs` and `gates.max_concurrent_full_gates` to the configured
integer or `null` when absent (including in the absent-policy fallback and
historical merge-base decodes), and prints `full_gate_runs=<n|unbounded>` and
`max_concurrent_full_gates=<n|unbounded>` in its text output. Explicit operator
CLI overrides (`--full-gate-runs`, `--max-concurrent-full-gates`) override the
policy baseline for the run and emit `gate-budget-override` disclosures for the
pull request body. Under the merge-base rule, a branch editing either key is
governed by the merge-base copy. Repositories that vendor `harmon-devkit` skills
and set either key require a `harmon-devkit` skills pin of `v0.84.0` or later.

## Batch branches in CI

In dev flow v3, agent lanes land together. Each lane opens a pull request into a
`batch/**` branch, and one batch pull request carries that branch into the
default branch. The Build workflow (`.github/workflows/build.yml`) runs for both:

| Event | Build, test and security jobs | Browser jobs | Aggregate check |
| --- | --- | --- | --- |
| Pull request into `batch/**` | Run | Skipped | `verify-batch` |
| Push to `batch/**` (a lane merged) | Run | Skipped | `verify-batch` |
| Pull request into the default branch, push to it, merge queue, manual run | Run | Run | `verify` |

A pull request from a fork skips every repository-controlled job, and a
docs-only one skips the jobs it may skip on the default branch, exactly as they
do there.

The browser jobs are `e2e`, `lighthouse`, `render-parity` and `a11y`, where the
repository has them. They run on the batch pull request instead of on each lane,
and so does the Preview deploy, whose workflow only targets the default branch.
Other workflows that filter on the default branch, such as Terraform and the
devcontainer build, also wait for the batch pull request. The optional CodeQL
workflow runs for every pull request, lanes included.

The push run tests the lanes combined after each merge, so a broken batch is
found at the merge that broke it. That is the `build` default of the v3 policy's
`tip_ci`. The workflow does not read the key, so `none` and `full` change
nothing here.

Only the event decides what a batch run is: `github.base_ref` for a pull request
and `github.ref` for a push, never a title, a label or branch content. A manual
run on a batch branch is a full run. `scripts/verify-ci-results.sh` accepts a
skipped browser job in a batch run only when the workflow lists it in
`BATCH_SKIP_JOBS`; apart from the fork and docs-only skips above, any other
skipped or failed job the aggregate needs still fails it.

What a required check can rely on:

- A batch run reports `verify-batch`, never `verify`, because a check result
  belongs to a commit and a batch tip is also the head of its batch pull request.
- A green `verify-batch` says nothing about a check outside the aggregate, and
  `security` can be one.
- A workflow that waits for the batch pull request never reports on a lane.
- A batch push reports the browser jobs as skipped, and GitHub counts a skipped
  job as passed, so only the aggregate that needs such a job can be required.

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
mixed. harmon-init's own reference reader validates
this table, never opens the file, projects it as `review_guidelines` in its
JSON (every key present, unset keys `null`; the whole object `null` when the
table is absent), and names the source on its `review guidelines:` text line.
The vendored `dev-flow-support` reader at `v0.84.0` does not validate or
project this table. The caller reads the table and the file from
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

### Expected activity on promotion

Before enabling the v2 table below, land the skills pin for evanharmon1/harmon-devkit#1532
on the default branch. The merge base's reader judges the branch and older readers
reject the file (`unsupported_key`). V3 uses `[stage.lane_pr.expected_activity]`
for both lane and batch PR promotions. The root reader still rejects v3.

```toml
[stage.integration.expected_activity]
notices = [{ actor_id = 424242, surface = "review", body = "[Demo] *paused*\nTry later." }]
workflows = [".github/workflows/ready.yml"]
```

Supply one or both lists, each with up to 16 unique entries. V2 JSON returns both in
`stages.integration.expected_activity`, filling a missing list with `[]`. By default
the table and output member are absent and no activity is excused.

- Use the bot user ID from `gh api "users/<name>[bot]" --jq .id` for `actor_id`
  (1 to 9007199254740991), never the GitHub App ID. Choose `review` or top-level `comment`.
  The body needs visible text within 2048 Unicode code points. Only LF (`\n`) and tab
  (`\t`) are allowed as controls. Direction marks are forbidden. Only an exact match counts.
  Brackets and stars are literal. No trimming, pattern keys or extra fields are allowed.
- Give an exact path of up to 255 characters directly under `.github/workflows/`.
  Start the filename with an ASCII letter or digit, continue with those or `.`, `_`, `-`
  and end in `.yml` or `.yaml`. New runs must succeed or be skipped within the allowed time.

The reader rejects a finder's completion actor unless the finder sets `gates = false`.
The handoff check in harmon-devkit#1532 verifies actual gating reviewers, bot type
and live trigger. Only new notices qualify. Reviews must be `COMMENTED` without inline
comments. Never excuse a finding, a verdict, human activity or a change of the head.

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

**Consumers.** `devflow-policy.mjs` resolves and validates the table (from
`v0.83.1`), and the `/orchestrate` session intake reads it for the defaults of
its questions (`assets/intake.mjs`). The `/orchestrate` skill also reads
`status_board_cadence_minutes` for the cadence of its status board.

**Per-slate override contract.** Resolved `[session_defaults]` values supply
the recommended intake defaults, and an operator's per-slate answer overrides
the policy default (recorded in the slate plan and disclosed as an off-default
resolution in the pull request body). The session end condition is a per-slate
answer with slate done as the default.

| Key | Allowed values / bounds | Default |
| --- | --- | --- |
| `dispatch_order` | `orchestrator-choice`, `highest-impact`, `largest`, `smallest`, `priority-labels`, `as-listed` | `orchestrator-choice` |
| `refill_freed_slot` | boolean | `true` |
| `mid_session_additions` | `none`, `same-milestone`, `any-ready`, `ask` | `same-milestone` |
| `on_usage_limit` | `pause-until-reset`, `switch-family`, `wrap-up` | `pause-until-reset` |
| `follow_up_filing` | `required-only`, `anything-useful`, `ask-each-time` (discretionary follow-up filings only; no value suppresses a policy-required filing such as a flake's second sighting or a deferred finding settled by filing) | `required-only` |
| `always_ask` | array of unique strings from `scope-changes`, `cap-overrides`, `fence-expansions`, `family-fallback`, `follow-up-issues`, `off-default-rigor`; must include `scope-changes` and `cap-overrides` | `["scope-changes", "cap-overrides"]` |
| `lane_permission_prompts` | `single-approval-only`, `ask-operator` | `single-approval-only` |
| `escalation_channel` | `chat-only`, `push-notification` | `push-notification` |
| `teardown_after_merge` | table of optional booleans `branches`, `worktrees`, `tabs`; `branches = true` requires `worktrees = true` (after defaults apply) | `{ branches = true, worktrees = true, tabs = true }` |
| `run_retro` | boolean | `true` |
| `status_board_cadence_minutes` | integer in `1..1440`; status board posting cadence only (distinct from `lane-watch.sh --heartbeat-minutes`, and changes nothing about the watcher) | `30` |
| `status_board_style` | `combined`, `table-only`, `cards-only` | `combined` |

For `status_board_cadence_minutes`, the TOML parser reads an integral float
(such as `1.0`) as its integer value and refuses fractional numbers (such as
`1.5`).

**Cross-field rule.** In `teardown_after_merge`, setting `worktrees = false`
while `branches` is `true` (explicitly or by default) is refused because a
branch checked out in a retained worktree cannot be deleted.

**Session behavior only, never gates.** No key or value in `[session_defaults]`
can disable a deterministic gate, a handoff-check condition, a policy-required
follow-up filing, or a mandatory human approval. The reader refuses unknown
keys, wrong types, out-of-range values, duplicate `always_ask` entries, and
gate- or approval-weakening values (such as removing `scope-changes` or
`cap-overrides` from `always_ask`, widening `lane_permission_prompts`, or
silencing `escalation_channel`).

**Merge-base rule and compatibility.** `.devflow.schema.json` is closed, and
older `harmon-devkit` readers predating `v0.83.1` either do not validate
`[session_defaults]` or refuse unknown keys; repositories that vendor
`harmon-devkit` skills and render the table require a `harmon-devkit` skills
pin of `v0.83.1` or later. Under the merge-base rule, a branch editing
`[session_defaults]` is governed by the merge-base copy once a table-aware
reader is the merge-base reader.

The reader exposes the resolved table under `session_defaults` in JSON and on
its `session_defaults:` text line.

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
