# Policy scopes, and rigor apart from tier

Date: 2026-12-04

## Status

Proposed. The maintainer agreed the model in the design session of
2026-12-04. It is implemented with schema v3 of `.devflow.toml`, specified in
[specs/dev-flow-v3.md](../../specs/dev-flow-v3.md).

## Context

Agents misread `.devflow.toml` in three recurring ways.

- **Scope.** "Run" means one issue in the code and the glossary, and the
  whole orchestration in prose. `[run.*]` profiles and "the run's wall clock"
  reinforce the second reading. `[breadth.*]` holds limits for one lane
  (`max_agent_runs`) beside limits for an orchestration (`max_in_flight`).
- **Tier.** Each `[rigor.*]` profile names five role tiers, including the
  implementer's. Choosing a rigor therefore replaces the tier the issue asked
  for. On ponderousdev/omator the implementer's tier matched the issue's Tier
  label in 45 of 86 cases, and `deep` was chosen on 157 of 171 runs.
- **Precedence.** Three documents give three orders, and the reader refuses a
  combination the file's own comment says is allowed.

The maintainer uses rigor as a quick, spoken way to say how much checking an
issue or a whole orchestration deserves, in either direction.

## Decision

### Four scopes, visible in the file

Machine, repo, orchestration and run. Every key belongs to one, and its table
shows which: `[orchestration]`, `[batch]` and `[profile.*]` are orchestration
scope; `[rigor.*]` and the tables it selects are run scope. One file per
repository.

### Rigor controls checking only

A rigor level selects the rounds table, the breadth table, the gate cadence,
the checker tiers and the checker effort. It never names the orchestrator,
and it does not change the implementer.

### The issue's Tier chooses the implementer

Tier is derived from Risk and Complexity, as before. An operator instruction
or a pin overrides it. A rigor level may raise it through
`implementer_tier_bump`, which ships as 0 on every level.

### Checker tiers are relative to the implementer

`challenger_tier` and `reviewer_tier` accept a tier name or an offset such as
`"implementer+1"`, limited below by `[tiers].checker_min` and above by the top
of the tier order.

### Rigor is derived from Risk, and an instruction is exact

Without an instruction, a run's rigor comes from the issue's Risk. An operator
instruction is used as given, whether it raises or lowers the level: per
issue first, then per orchestration. Because agents can write Risk, a derived
level below the repository default applies only when the Risk value's
provenance verifies; otherwise the default applies. Any lane placed below its derived level
is listed in the opening announcement and the exceptions report.

### Breadth means width

A breadth table holds the number of finders per round and one lane's own
sub-agent budget. Lane counts move to `[orchestration]`.

### Alternatives rejected (the explicit "not")

- **Not a minimum implementer tier per rigor level.** With `deep` chosen on
  nearly every omator run, a minimum would put every lane at the same tier
  and erase the issue's Tier again. A bump keeps the differences between
  issues, so it is the opt-in that ships.
- **Not a bump by default.** The Tier matrix already raises the builder with
  Risk, and derived rigor rises with Risk too. A default bump counts Risk
  twice. A repository whose high-rigor lanes need a stronger builder should
  say so in the matrix.
- **Not fixed checker tiers.** A fixed tier lets a standard-tier reviewer
  check an apex-built change under a low level, and spends an apex checker on
  an economy change under a high one.
- **Not several files.** Splitting orchestrator and lane settings into two
  files would move the confusion to "which file", and an implementer already
  reads only its brief.
- **Not renaming the file.** The name was not what confused agents.
- **Not removing strategies or rigor levels.** Four of six levels are in use
  across the two measured repositories, and the strategy tables may be used
  later.

## Consequences

- Saying `deep` no longer changes who builds. It changes how the result is
  checked.
- An economy issue under `deep` gets a standard checker rather than an apex
  one. The cost of checking follows the issue.
- A derived rigor lowers checking for low-Risk issues in a repository that
  has pinned one high level. The repository's `[rigor.by_risk]` map is where
  that is tuned.
- Schema v3 is a breaking change to the file. The reader's handling of a v2
  file follows the
  [compatibility contract](2026-08-25-versioned-devflow-compatibility-contract.md).
- The Tier decision record in harmon-init (2026-09-30) stays the source for
  how Tier is derived.
