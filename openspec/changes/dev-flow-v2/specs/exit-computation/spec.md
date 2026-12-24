## Purpose

Defines deterministic receipt validation and confidence-stage exit computation
from policy, role results, adjudications, repository history, and current-head
state, and the integration stage's convergence exit from its adjudication
record.

## ADDED Requirements

### Requirement: Results are validated before interpretation

Every role result SHALL use the version 2 envelope, bind to the active run's
identity and initiating actor, and agree with its payload on any named head.
The orchestrator's trusted receipt sequence SHALL order passes and transitions,
cross-checked against GitHub event order where cross-checkable. A result's
trusted receipt SHALL fall after run start and its producing-stage entry and
before promotion. Producer-supplied `produced_at` SHALL be only a bounded sanity
check under a declared clock-skew tolerance, never an ordering or authentication
boundary. A result SHALL belong to its producing stage; a pass from an earlier
stage SHALL NOT count in a later stage even when both name the same head.
Finding IDs SHALL be unique across the run. The orchestrator SHALL validate
identity, chronology, stage, and payload agreement before reading a result's
recommendation or evidence. The chronology-attack fixtures enumerated in
`tasks.md` SHALL exercise these boundaries. A confidence-stage adjudication
document whose round no pass or slot-failure record names SHALL make the
trajectory indeterminate. An integration adjudication document is not a
confidence-stage orphan: integration findings are PR review comments with no
pass record by design, so it SHALL NOT block confidence-stage computation.

#### Scenario: A stale retry returns into a newer run

- **WHEN** a schema-valid result names a `run_id` or `initiated_by` different from the active branch pointer's run
- **THEN** receipt validation rejects the result and it contributes no pass or finding

#### Scenario: A producer clock disagrees with receipt order

- **WHEN** a result's `produced_at` conflicts with receipt order but remains within the declared skew tolerance
- **THEN** validation orders the pass by trusted receipt sequence and does not let the producer timestamp move it across a stage boundary

#### Scenario: An earlier-stage pass names the same head

- **WHEN** a challenge pass and the active review stage name the same commit
- **THEN** the challenge pass cannot satisfy a review finder slot or contribute to the review round

#### Scenario: A completed run also holds integration adjudications

- **WHEN** the run directory holds an integration adjudication document beside the challenge and review records
- **THEN** challenge and review exits compute from their own passes and adjudications and do not return `indeterminate` for the integration document

#### Scenario: Stage transitions are out of order

- **WHEN** receipt sequence or cross-checkable GitHub event order does not form one strict lifecycle order
- **THEN** trajectory validation fails before any result contributes to exit computation

### Requirement: Logical rounds require every configured finder

A confidence-stage logical round SHALL contain one completed pass from every
configured primary finder slot at one `reviewed_head`. A blocked primary SHALL
receive its single retry before the configured `finder_fallbacks` chain for that
slot is attempted in order. Every substitution SHALL be recorded and disclosed,
and the round SHALL retain exactly one completed pass for each configured primary
slot. Each retained pass SHALL have exactly one adjudication document and each
adjudication SHALL refer to one retained pass. At policy resolution, cross-file
validation SHALL prove that every confidence stage's breadth allowance can cover
the primary attempt, its retry, and the complete fallback chain for every finder
slot; an allowance that cannot cover that worst-case chain SHALL be rejected as
incompatible before dispatch. At runtime, exhausting the remaining breadth while
such a chain is in progress SHALL deterministically yield `capped` with reason
`breadth_exhausted`, never a shortened chain or partial logical round. Only a
fully attempted primary retry and complete fallback chain whose finders remain
unavailable SHALL yield `capped` with reason `finder_unavailable`; a round SHALL
NOT silently proceed with fewer slots.

#### Scenario: Breadth cannot cover a configured fallback chain

- **WHEN** a stage's breadth allowance is smaller than the primary, retry, and full fallback attempts required for every finder slot
- **THEN** policy resolution rejects the stage as incompatible before any finder is dispatched

#### Scenario: Remaining breadth is exhausted during a fallback chain

- **WHEN** runtime breadth is exhausted after a primary attempt but before its retry and configured fallbacks can all be attempted
- **THEN** no logical round is counted and the stage returns `capped` with reason `breadth_exhausted` and the unattempted chain entries named

#### Scenario: One of two review finders is unavailable

- **WHEN** one primary slot completes and the other remains blocked after its primary retry and every configured fallback attempt
- **THEN** no logical round is counted and the stage returns `capped` with the exhausted primary slot and attempted substitutions named

#### Scenario: A fallback substitutes for a blocked primary

- **WHEN** a primary remains blocked after its retry and the next configured fallback completes at the shared head
- **THEN** the run records and discloses the substitution and counts its pass exactly once for that primary slot

### Requirement: Exit computation is deterministic and ordered

For the same validated trajectory, resolved policy, and current head, every
implementation SHALL return the same outcome and reason. The evaluator SHALL
apply precedence in this order: `capped`, `diverging`, `converged`, then
`continue`. Reviewer or challenger recommendations SHALL NOT determine the
outcome.

#### Scenario: The final permitted round is also diverging

- **WHEN** the cap is reached on a trajectory that satisfies a divergence predicate
- **THEN** the outcome is `capped`, because the cap forbids the extra remediation round divergence would otherwise require

### Requirement: Convergence is gated by current-head cleanliness

`converged` SHALL require zero adjudicated P0 or P1 findings of every class on
a logical round that reviewed the current head and a configured convergence
predicate; the effective minimum rounds constrains only the `empty_round`
exit, never the two-consecutive exit below. The predicate catalog, its
parameters, evaluation domains, and the `any`/`all` composition grammar defined
by `specs/dev-flow-v2.md` section **Convergence model v0** are normatively
incorporated by reference. Every implementation SHALL implement and evaluate
that catalog verbatim; a local subset, renamed parameter, altered predicate
meaning, or different composition rule is nonconforming unless a later contract
version replaces the imported catalog. Below the cap, a zero-finding
current-head round that meets the effective `min_rounds` and for which every
configured converged predicate evaluates true MUST end the stage with outcome
`converged` and reason `empty_round`; this dedicated empty-round exit is
mandatory when those conditions hold and does not depend on a consumer's
preference. Below the cap, any other current-head round with zero adjudicated
P0/P1 findings, empty or not, whose immediately preceding round by number is retained,
complete, and also zero P0/P1 MUST end the stage with outcome `converged` and
reason `predicates_satisfied` when every configured converged predicate
evaluates true; the second clean round is itself the confirmation, so no
further pass is owed, empty and P2-only rounds count as clean for this exit,
and `min_rounds` does not apply to it. Below
the cap, if any configured converged predicate evaluates
false, the outcome SHALL be `continue` even after the floor is met. A final
clean round at the cap SHALL instead return outcome `capped`, reason `clean`,
exit 25, and an advance action without
requiring a forbidden confirmation round.

#### Scenario: A policy composes predicates from the anchor catalog

- **WHEN** a valid convergence policy uses an imported predicate, its defined parameters, and nested `any` or `all` composition
- **THEN** every implementation accepts and evaluates the expression with exactly the catalog semantics in `specs/dev-flow-v2.md` section **Convergence model v0**

#### Scenario: Reviewer reports clean below the floor

- **WHEN** a lone clean logical round completes before the effective `min_rounds`, with no immediately preceding zero-P0/P1 round to satisfy the two-consecutive exit
- **THEN** the evaluator returns `continue` and does not consult the reviewer's exit recommendation; the shared conformance corpus pins this as `floor-single-empty-round-continues`

#### Scenario: An empty round satisfies convergence at the floor below the cap

- **WHEN** a zero-finding logical round reviewed the current head, meets the effective `min_rounds`, satisfies every configured converged predicate, and leaves at least one permitted round unspent
- **THEN** the evaluator returns outcome `converged` with reason `empty_round` and directs the orchestrator to advance

#### Scenario: An empty round fails a configured convergence predicate

- **WHEN** a zero-finding logical round reviewed the current head and meets the effective `min_rounds`, but at least one configured converged predicate evaluates false
- **THEN** the evaluator returns `continue` and does not take the `empty_round` exit

#### Scenario: A P2-only round follows a P2-only round

- **WHEN** round N adjudicates to P2 findings only, its fixes move the head, and round N+1 reviews the moved head and also adjudicates to zero P0/P1
- **THEN** the evaluator returns outcome `converged` with reason `predicates_satisfied` and two rounds counted, and owes no round N+2

#### Scenario: The capped final round is clean

- **WHEN** the last permitted round reviewed the current head and has zero adjudicated P0/P1 findings
- **THEN** the evaluator returns outcome `capped`, reason `clean`, no next round, exit 25, and an advance action. The shared conformance corpus SHALL pin this complete verdict.

### Requirement: Provenance and fingerprint assertions are verified

The evaluator SHALL verify `original`, `round:N`, `repeat-of`, and `supersedes`
assertions against repository and run evidence, recording any correction and
its evidence. When history is intact and readable, every finding SHALL get an
origin: proven, or decided as the latest round whose fix could have introduced
it. The evaluator SHALL mark a decided origin with a `provenance_reason` that a
proven origin never carries. The change ledger and the evaluator SHALL take what
a fix changed from the same diffs, without settings that hide a moved submodule
and, with Git 2.41 or newer, without the marks of a `.gitattributes` file; with
an older Git those marks still count. An assertion SHALL remain
`unverified` only when history is missing, grafted, in conflict with the change
ledger or with itself, or not completely reported by Git; it then retains its
adjudicated priority for gating and is excluded from predicates that require
verified provenance without disappearing from total counts.

#### Scenario: A finding claims original provenance on round-one code

- **WHEN** evidence proves the implicated behavior was introduced by round 1's fix
- **THEN** computation uses `round:1` for provenance predicates and records the disagreement

#### Scenario: Intact history leaves several origins possible

- **WHEN** a fix swapped or duplicated the implicated line, or renamed or copied its file ambiguously
- **THEN** computation uses the round of that fix, records that it could have introduced the finding, and counts the origin like a proven one

#### Scenario: A changed file cannot be compared line by line

- **WHEN** a fix changed the implicated file and the file is binary, was not a regular file before, or exceeds a comparison budget
- **THEN** computation uses the round of that fix and records why the comparison could not prove more

#### Scenario: A finding names a path and no line

- **WHEN** the path is a file, or a directory without symbolic links, in the reviewed tree
- **THEN** computation uses the latest round whose fix touched the path, or a proven `original` when none did

#### Scenario: A finding cites a link or a place that does not exist

- **WHEN** a finding names a path that is or contains a symbolic link, a path that is not in the reviewed tree, or a line the path does not have
- **THEN** computation uses the latest round whose fix changed anything, and the citation alone never proves `original`

#### Scenario: A finding claims to repeat a fixed finding

- **WHEN** a finding claims `repeat-of` a finding whose disposition changed code, or claims `supersedes`
- **THEN** the claim is verified only if the origin of its line, mapped back through the later rounds, is proven to be, in the same file, the fix of any finding that verified `repeat-of` links join to the named one, and is otherwise corrected to `new` with the reason recorded
- **AND** a `repeat-of` a finding that was left open is tried first against such a fix from that finding's round or later, and then as an unresolved repeat of an unchanged line

#### Scenario: A finding claims to repeat a finding of the other stage

- **WHEN** a finding claims `repeat-of` or `supersedes` a finding held by a pass of the run's other confidence stage that was receipted before the claim's own pass
- **THEN** the claim is corrected to `new`, never counts as a repeat after a fix, and the recorded reason holds the claim and that finding's stage and round
- **AND** a claim on an id that neither an earlier round of its own stage nor such a pass of the other one holds is marked unverified

#### Scenario: Unreadable or incomplete history prevents mechanical attribution

- **WHEN** history is missing, grafted or in conflict with the change ledger, or Git fails or answers incompletely
- **THEN** the finding is marked unverified, still blocks if adjudicated P1, and cannot alone satisfy a provenance-share predicate

### Requirement: Divergence detects self-feeding remediation

Divergence predicates SHALL evaluate only adjudicated P0/P1 findings and SHALL
detect verified provenance share, strictly rising gating-finding counts with a
verified round-provenance guard, and repeats after a code-changing disposition.
A repeat after `decline` SHALL NOT count as a repeat after fix, unless the fix
of another finding of the same defect proves the claim. A diverging
stage SHALL permit only `delete` or `restructure` dispositions on the
round-provenance findings; otherwise it SHALL stop with a blocker.

#### Scenario: A fixed finding repeats

- **WHEN** a current finding is verified as a repeat by the fix of the finding it names, or of any other finding of the same defect
- **THEN** the repeat-after-fix predicate is true even if the fix rewrote or renamed the implicated line

#### Scenario: Divergence is answered with another hardening fix

- **WHEN** a diverging outcome has only `fix` dispositions for its round-provenance findings
- **THEN** the stage refuses another fix round and reports the required delete-or-restructure decision

### Requirement: Head ancestry controls usable evidence

Only a logical round that reviewed the current head SHALL satisfy convergence
or capped-clean. Ancestor-head rounds MAY inform trajectory predicates and
minimum-round counts, and a retained ancestor round is the preceding round of
the two-consecutive exit. A round is retained only on proven ancestry: the
trusted head map, which defaults to the run directory's `heads.json` when the
caller names none, or the repository when the head map's walk leaves the map
without reaching the round's head. A head map walk that ends at a recorded root
is a definitive non-ancestor; an ancestry no evidence decides SHALL be treated
as unknown and the round SHALL NOT be retained. Rounds on incomparable heads SHALL be excluded and yield
`continue` with reason `invalidated` when no valid current-head exit remains and
the cap still permits another round. If every retained round is head-invalidated
and the cap is already spent, the `capped` precedence SHALL win: the evaluator
MUST return outcome `capped` with reason `invalidated`, no next round, and an
escalation action. It SHALL NOT return `continue` for work the cap forbids; an
attributable human grant of another round is the only way forward.

#### Scenario: A P2 fix lands after a clean review

- **WHEN** any commit is added after the clean round, including a P2-only fix
- **THEN** the clean ancestor round cannot certify the new head and another permitted round is required

#### Scenario: Round N's fixes moved the head round N+1 reviewed

- **WHEN** the caller supplies no head map and no repository, and the run directory's `heads.json` records round N+1's head as a descendant of round N's
- **THEN** both rounds are retained and counted; without that file, or with a walk that leaves the map and no repository to decide it, round N is not retained

#### Scenario: Every retained round is invalidated at the cap

- **WHEN** every retained round names a head incomparable with the current head and the resolved stage cap is spent
- **THEN** the evaluator returns outcome `capped`, reason `invalidated`, no next round, and escalation; only a human grant may authorize another round

### Requirement: Caps constrain retained trajectory records

No confidence pass or adjudication round number SHALL exceed its resolved
stage cap, and a cap-zero confidence stage SHALL contain no rounds. Integration
cycle numbers and remediation loops SHALL remain within their separate limits;
code-changing integration dispositions past remediation SHALL be rejected.
Legal stage skipping SHALL require the corresponding cap-zero policy.

#### Scenario: A disabled challenge stage contains a pass

- **WHEN** challenge has cap zero but the trajectory includes challenge round 1
- **THEN** receipt validation rejects the trajectory as inconsistent with its resolved policy

### Requirement: Integration convergence is computed from the integration record

The exit surface SHALL compute an integration-stage exit from the integration
adjudication documents and the integrator passes they adjudicate, on a path
that cannot change any confidence-stage verdict. A completed cycle SHALL be a
round whose integrator pass reports a non-carried Codex cycle with a terminal
verdict; a carry, an incomplete attempt, and a retry SHALL add none. Any late
round folded into an existing cycle — a round with no completed cycle of its
own, or a same-ordinal re-dispatch — SHALL contribute only its adjudicated
P0/P1 entries; its P2/P3 entries SHALL NOT change whether the cycle is clean
or a tell. A cycle
SHALL be clean when it adjudicates to zero P0/P1, and a confirmed P0/P1 in any
integration round, a late human review included, SHALL break the clean streak.
Two consecutive clean cycles, counted across heads remediation pushes moved,
SHALL return `converged`. From cycle 2 every adjudication entry SHALL record
the scaffolding checkpoint, and a nonempty cycle at or after cycle 2 whose
every finding attacks an earlier remediation push SHALL return `diverging`. A
remediation push after such a cycle without a recorded delete or restructure
remedy SHALL make the trajectory indeterminate. The readiness gate SHALL read
the integration record itself, never a verdict reason, and SHALL infer nothing
about fix pushes: an integration pass with findings and no adjudication SHALL
be indeterminate, which the gate's readiness-input projection (step 6)
already enforces; the integration step SHALL fail when any integration
adjudication entry holds an adjudicated P0 or P1 whose disposition is file or
defer (filing settles P2s only), SHALL stay indeterminate on any engine
indeterminate, SHALL be indeterminate unless the record's latest integration
pass is the gated result (same integration_round, codex_cycle.cycle and head),
and SHALL otherwise pass.

#### Scenario: Two P2-only cycles

- **WHEN** cycles 1 and 2 each adjudicate to P2 findings only
- **THEN** the evaluator returns `converged`, reason `two_consecutive_clean`, and the remaining P2s are settled without a push

#### Scenario: Every finding of cycle 2 attacks the cycle-1 fix

- **WHEN** cycle 2 is nonempty and every entry records `checkpoint.attacks_remediation`
- **THEN** the evaluator returns `diverging`, reason `tell`, or `tell_with_gating_findings` when it holds a confirmed P0/P1

#### Scenario: A hardening push follows the tell

- **WHEN** a later cycle reviews a head a remediation push moved after a tell cycle that recorded no delete or restructure remedy
- **THEN** the evaluator is indeterminate and the readiness gate reports `integration-exit-indeterminate`

### Requirement: Exit tools expose a stable machine contract

The exit surface SHALL return a structured verdict containing outcome, reason,
rounds counted, and next round, with distinct terminal codes for continue,
converged, diverging, capped advance (25), capped escalation (22), and
indeterminate. A disabled stage advances with exit 25. DevKit and Foreman SHALL accept
and reject the same conformance fixtures at a pinned contract version.

#### Scenario: Two consumers replay the same fixture

- **WHEN** DevKit's tool and Foreman's implementation evaluate the pinned trajectory and policy fixture
- **THEN** both produce the same outcome and reason or the conformance test fails
