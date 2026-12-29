# Glossary

Term → one-line definition for the cross-cutting vocabulary of Harmon DevKit.
This is the **dictionary projection** of [the domain model](product/domain.md): it
points at the model for the real relationships and reasoning — it never restates
them. A flat lookup: scan for a term, don't read top-to-bottom.

Terms below are part of the harmon-init toolchain this repo is built on; add
project-specific (domain) terms as the model firms up.

| Term | Meaning |
|---|---|
| `verify` | The aggregate CI job in `build.yml` that rolls up the other jobs into one required status check (the merge gate). See [architecture/ci-cd.md](architecture/ci-cd.md). |
| `security` (check) | The required CI job running gitleaks + dependency audit, plus Semgrep CE when this job owns the SAST route. |
| `task` / Taskfile | go-task is the single source of truth for commands; lefthook hooks and CI both delegate to `task` targets so local and CI runs are identical. |
| release-please | Bot that maintains a rolling "release" PR from Conventional Commits; merging it cuts the tag, GitHub release, and CHANGELOG. Releases are intentional, never automatic on merge. |
| `evanharmon1-ci` (GitHub App) | The CI automation app that mints short-lived tokens for CI workflows (not a PAT). See [architecture/security.md](architecture/security.md). |
| bot / dev / agent posture | The three devcontainer postures, told apart by the `FOREMAN_DEVCONTAINER` marker (`bot`, unset, `agent`): `bot` (`.devcontainer/`, AI agents on controlled infrastructure, no Tailscale), `dev` (`.devcontainer/dev/`, human, with Tailscale), and `agent` (`.devcontainer/agent/`, unattended agents, never looser than bot: its own PAT, Claude Code and Codex only, allowlisted egress, no Docker by default). See [guides/devcontainers.md](guides/devcontainers.md). |
| 1Password Environments | How devcontainer/local secrets are supplied — a virtual `.env` mounted over a pipe, never written to disk or git. |
| bot vs operator | Two identities: the AI **bot** account (scoped; `main` needs code-owner approval and green checks, and though its `pull_requests: write` PAT can perform a merge a human has approved, merging stays the maintainer's decision) and the human **operator** (full access). See [architecture/security.md](architecture/security.md). |
| orchestrator | The session that runs the dev flow — an interactive Claude Code session or a Foreman-dispatched headless agent, same procedure either way. Owns dispositions, promotion, and the only permitted override of a computed exit (upward: more rounds, never fewer), recorded with a reason. |
| role | A named job an agent performs in the dev flow (`implementer`, `challenger`, `reviewer`, `integrator`), declared in `agent-registry.json`. A role is the contract an agent fills — its result schema and the external writes it may make; an agent file is one implementation of a role. A role's brief is free-form; its result is schema-bound. |
| result / envelope | The schema-validated JSON an agent returns to the orchestrator: a common envelope (`schema`, `role`, `status`, `head`, `produced_at`, `producer`, `run`) plus a per-role payload. |
| run | One execution of the dev flow for an issue, from kickoff until ready-for-review or until it ends earlier (capped, abandoned, escalated); identified by `run_id` and `initiated_by` (`human` or `foreman`). Its run record lives on the issue from kickoff and carries the `interventions[]` the success metric counts. An issue may have several runs; a retry is a new run. |
| intervention | A recorded touchpoint between kickoff and `gh pr ready`: `asked` answers an implementer's `blocked_question`, `other` records another human action, and `prompt` records a harness approval answered by the orchestrator or a human (decision, command, and answer time). Answered prompts are recorded in `interventions[]` as kind `prompt` but never count against the success metric, which is unchanged; `asked` is reported separately, and prompt counts are reported beside them by stage. Post-ready human fixes are a gate failure, tracked as a second number. |
| finding | One challenger or reviewer observation on one head: `class`, `provenance`, `fingerprint`, producer priority, and a recommended `disposition`. Immutable once returned. Both roles share this core even though their evidence contracts differ. |
| adjudication record | The orchestrator's overlay on a round's findings, keyed by finding id: adjudicated priority and final disposition. The exit script reads this view, never the raw challenger/reviewer output. |
| round | The aggregate of exactly one pass per configured primary-finder slot from one confidence role (`challenger` for challenge, `reviewer` for review) at one `reviewed_head`; each slot is filled by its primary or exactly one substitute, and the unit exit is computed over the aggregate. |
| exit outcome | What the exit script computes from the adjudicated rounds: `continue`, `converged`, `diverging`, or `capped`. `min_rounds` constrains only the `empty_round` exit — two consecutive zero-P0/P1 rounds converge regardless of the floor; `capped` with adjudicated P0/P1 remaining escalates to a human (counted as an intervention) rather than opening the PR. |
| provenance | Whether a finding is about the original change (`original`) or about an earlier round's fix (`round:N`). Asserted by its challenger or reviewer, verified by the exit script against the diff. |
| finder | A registry entry with a kind and a set of stages it can serve. The `cli` and `pr` kinds (including the existing `codex-*`, `coderabbit-*` and `copilot-*` slugs) carry a raw output shape and a severity map onto P0-P3. A `cli` finder runs a Taskfile target and names a normalizer. A `pr` finder names a trusted GitHub actor, a trigger and the signals that mark its review complete. An `agent` finder names a role, a harness, a family and a prompt file. Agent-finder dispatch is not yet implemented. Across all three kinds, a finder is anything registered against a stage that produces findings. |
| gate | The Taskfile target a push or PR-open must pass, resolved from `.devflow.toml` `[gates]`. The shipped defaults are `round_docs = "check"` for a docs-only diff and `round_code = "verify"` otherwise; consumers run the resolved target rather than hardcoding either command. Secret scanning is unconditional. |
| stage | One named phase of the dev flow lifecycle (kickoff … wrap; the full table is in [product/domain.md](product/domain.md) § Lifecycles). The orchestrator-driven span is implement → verify → challenge → review → security → integration. |
| check vs. confidence stage | `verify` and `security` are **checks**: deterministic, authoritative, gating. `challenge` and `review` are **confidence** stages: a second model poking at the change; they raise confidence and produce findings to adjudicate, but are never a determinative test. |
| gauntlet | Retired name for the challenge + review stages together. Do not use in new text. |
| orchestrate skill | `/orchestrate`: the standing operating mode of the originating session — its preferred tools and practices for dispatching roles (worktrees, dev environments, Herdr panes, subagents), validating results, adjudicating, and acting on computed exits. Loaded once and kept for the session; not a stage and never dispatched to an agent. |
| challenger | The role that works the challenge stage: returns attack scenarios, design-level findings, and de-scaffolding recommendations in `result.challenger`. It writes nothing outside its result and never fixes, disposes, or decides an exit. |
| integrator | The role (and agent) that works the integration stage (skill: `/integrate`): polls CI and reviewers, posts given text, returns evidence JSON. Never disposes findings or promotes the PR — the orchestrator does. |
| integration cap | (`integration` in the resolved `.devflow.toml` `[rounds.*]` policy; formerly `shepherd`.) Bounds Codex re-review cycles only. Answering every human and CI finding is unconditional — never skipped — but the fix pushes it takes are bounded by the policy's `remediation` cap, whose terminal action is escalation with the findings listed. `integration = 0` means "no Codex cycle required", never "abandon reviews". |
| current-head Codex cycle | One `@codex review` request against one captured `headRefOid`, driven by `check-codex-cloud-review.sh` through `reserve` → trigger → `attach` → `check`. Terminal only for the head it was reserved against; earlier activity never counts for a newer head. `AGENTS.md` § "Who decides, and what is delegated" is the contract. |
| terminal-clean form | One of the shapes that make a current-head cycle clean: a clean review or top-level comment whose `Reviewed commit:` names the head, a fresh 👍 on the exact trigger, or adjudicated findings naming the head. A fourth form — the **Completed row** in the connector's rolling "Codex Review Summary" comment — is *proposed only* (harmon-devkit#718): an implementation was split back out for deriving a head by parsing markdown, and is carried in harmon-devkit#1117. Anything else is pending, findings, or one of the two non-results below. |
| terminal non-result | A definitive answer that is neither clean nor findings. `quota-exhausted` (exit 15) is the one shape: the reviewer replied that its code-review usage limit is spent, so there is nothing to wait for. Terminal for the **head**, not just the cycle — both the bounded re-trigger and a fresh same-head attempt 1 are refused, so no further reservation reviews that commit. Any reset time in the reply is context, never an action: recovery is a new commit, or an operator removing the cycle state file (`git rev-parse --git-path integrate-codex/<owner>/<repo>/<n>.json`). A safe route is carried in harmon-devkit#1115. |
| transient read | A failed GitHub **read** inside `check` (exit 16) — distinct from an elapsed reviewer window (12/13), which is a statement about the reviewer. The remedy is to repeat the read; the readiness gate reports `codex-transient-read` (indeterminate with the reason), never `codex-not-clean`. |
| self-fix summary | An unbadged report from the Codex connector describing a fix **it** made, posted after a session replies "Fixed in `<sha>`". Informational only when the body states **nothing but** the bot's own work — a recognized self-work marker, and every non-blank line a heading, a bold-only label, or a list item. Anything else is `findings`, and a badged follow-up always blocks. |
| extended attempt window | While the finder's 👀 is still on the current attempt's trigger, the review is in progress and the attempt window extends to a hard ceiling of 30 minutes from the trigger instead of returning `retry`. The window bounds a reviewer that is **not** working; a 👀 that vanished, or one past the ceiling, ends the attempt as usual. |
| settle domain | What `settle` may record a disposition against: everything `check` **blocks on** (`verdict_class == "findings"`), not everything carrying a severity badge. The wider domain is what lets the informational classifier fail closed — a body misread as a finding costs one recorded disposition rather than stranding the head with no adjudication route. |
| unbound badged comment | A badged comment from the trusted actor whose **comment id exceeds the head's first trigger id**, carrying no `Reviewed commit` line of its own. It **blocks** (`findings`, exit 10) until settled by comment id — the cycle is pinned to its reserved head, so no head has to be derived from the body. Every undisposed one blocks, oldest cited first, and a badge is never silently dropped: a badge whose id is unusable is reported as `indeterminate` rather than skipped. The ordering is **clock-free** — ids are monotonic, and the first trigger id is written once per head and never rebased by a later attempt or a reconstruction — because five consecutive review rounds each closed one leak in a timestamp bound and each left another. **Documented boundary:** a comment that pre-existed the first trigger and is later edited to add a badge is *not* covered; its id is below the boundary and no id ordering can see the edit. |

The [label transition table](dev-loop/label-lifecycle.md) is the single source for lifecycle label events, writers, object scope and coexistence. These terms define the [adopted PR lifecycle model](decisions/2026-10-23-pr-lifecycle-handoff-check-and-merge-queue.md); [#1601’s child issues](https://github.com/evanharmon1/harmon-devkit/issues/1601) implement it, and until each lands the current `label-registry.json` and `AGENTS.md` wording applies.

| Term | Meaning |
|---|---|
| Draft | Open PR with `isDraft = true`. See [PR lifecycle ADR](decisions/2026-10-23-pr-lifecycle-handoff-check-and-merge-queue.md). |
| Promoted | Open PR with `isDraft = false`; an agent promotes only out of a passing handoff check and may demote. See [PR lifecycle ADR](decisions/2026-10-23-pr-lifecycle-handoff-check-and-merge-queue.md). |
| Merged | PR merged by a human. See [PR lifecycle ADR](decisions/2026-10-23-pr-lifecycle-handoff-check-and-merge-queue.md). |
| Closed | PR closed by a human. See [PR lifecycle ADR](decisions/2026-10-23-pr-lifecycle-handoff-check-and-merge-queue.md). |
| Working | See the [Working transition](dev-loop/label-lifecycle.md#transition-table) in the canonical label table. |
| Needs review | See the [Needs review transition](dev-loop/label-lifecycle.md#transition-table) in the canonical label table. The issue marker may stay while another discoverable delivery still owes review. |
| Parked | See the [Parked transition](dev-loop/label-lifecycle.md#transition-table) in the canonical label table. |
| Blocked | See the [Blocked transition](dev-loop/label-lifecycle.md#transition-table) in the canonical label table. |
| Merge-ready | See the [Merge-ready transition](dev-loop/label-lifecycle.md#transition-table) in the canonical label table. |
| handoff | Act of promoting out of a passing handoff check, then applying `merge-ready`; not a separate state. See [PR lifecycle ADR](decisions/2026-10-23-pr-lifecycle-handoff-check-and-merge-queue.md). |
| handoff check | One live predicate re-run before promotion, applying `merge-ready`, or reporting readiness: base currency (`behind_by`, not `mergeStateStatus`), required CI, required reviews with no outstanding `CHANGES_REQUESTED` (`reviewDecision != CHANGES_REQUESTED`), settled threads, complete body/run record, and unchanged head/review activity; an earlier result is never reused. See [PR lifecycle ADR](decisions/2026-10-23-pr-lifecycle-handoff-check-and-merge-queue.md). |

## Runner routing

| Term | Meaning |
|---|---|
| Routing class | A group of jobs defined by the reason it needs different runner placement: default, browser, image-build, multicore or isolated. |
| Routing variable | A GitHub Actions variable naming a routing class whose JSON value selects a runner label set; the name never names a provider. |
| Disposable host | A runner whose host is destroyed with the job. |
| Homelab runner | A runner on hardware the maintainer owns; its jobs may run in ephemeral containers, but the host persists between jobs. |

GitHub's `self-hosted` label is not a domain term: it covers both
hosted-ephemeral and homelab runners and does not establish host lifetime.

## Issue classification

Inherent attributes of an issue itself, distinct from the **execution policy**
(`.devflow.toml`: rigor, strategy, role tiers, budgets), which decides how the
factory runs an issue and may override any default the classification implies.
Impact, Risk, Complexity, Priority, Priority (AI), and Effort are issue fields on
organization repos and labels on personal-account repos; the Tier is a label on
every owner type; Type, `area:*`, `layer:*`, and `domain:*` keep their existing
storage.

| Term | Meaning |
|---|---|
| Impact | The expected significance of completing the issue for the product's users or the business, given current goals — core benefit versus marginal benefit, not common path versus uncommon path; a rarely triggered bug with severe consequences can be high impact. Scale: minimal, low, medium, high, massive. Avoid: value, importance, severity. |
| Risk | How consequential a failure could be if the change is implemented incorrectly. For a bug fix, the danger of the fix belongs here; the harm it prevents belongs in Impact. Scale: trivial, low, medium, high, critical. Avoid: severity, blast radius. |
| Complexity | How difficult the work is to understand, design, implement, and verify correctly, including how likely it is to grow during implementation. On every issue; AI-settable. Scale: xs, s, m, l, xl. Avoid: size, effort, difficulty. |
| Tier | The model stratum the issue is suggested to run at — `micro`, `economy`, `standard`, `frontier`, `apex` — derived by a pure function from Risk × Complexity (a risk-dominant matrix in `.devflow.toml`) and written by whoever writes the inputs; a materialized cache that readers recompute when absent. Each rung is a capability, independent of where the model runs: `micro` is work the smallest qualified model can do, hosted or self-hosted. `local` is a deprecated alias for `micro` (ADR 2026-12-20). Avoid: suggest, model, family. |
| Tier pin | A human choosing the Tier from the GitHub UI: the Tier value plus the `tier:pinned` label. Nothing automated writes over a pinned Tier. In execution-policy resolution a pin sits below an operator tier instruction and above `tier:implementer:*` and the derived Tier, sets the implementer tier only, and any resolved role-tier invariant it breaks is disclosed in the PR body rather than corrected. |
| Effort | The human time estimate for work a human will do, on the modified Fibonacci ladder (1, 2, 3, 5, 8, 13, 20). Human tasks only, never agent work. Avoid: size, story points. |
| Priority | The human's ranking of when the issue should be worked: urgent, high, medium, low. Human-only and never required; unset means an agent does not start it without asking. It overrides the AI's suggested Priority (AI). Avoid: P0–P3 (review-finding severities). |
| Priority (AI) | The AI's suggested priority — `p0`, `p1`, `p2`, `p3`, `p4` — written by an agent or a human from what it knows at the time: an issue field on organization repos, a `priority-ai:<value>` label on personal-account repos. The human Priority overrides it, so the **effective priority** is Priority when set, else Priority (AI). Advisory and never required; it arms nothing. For a bug it reads as severity — how bad the defect is and how important it is to fix before merging or deploying: `p0` blocks a merge or deploy, `p1` is a real defect to fix next, `p2` is worth fixing but not blocking, `p3` is cosmetic or informational, `p4` is negligible. A review finding filed as an issue carries its adjudicated badge (P0→`p0`, P1→`p1`, P2→`p2`, P3→`p3`); nothing from a review maps to `p4`. Avoid: urgency, P0–P3 (the review-finding badges it is set from). |
| Family | A model lineage: claude, gpt, gemini, qwen… Distinct from a **harness** (the executable that runs it). |
| Claim | The marker recording which model family took the work: `claim:<family>[:<model>]`. A signal, not a lock; the harness and runtime are in the claim comment. |
| triaged | Every required classification is present: Type (or work-type label), one label from each of the `area:*`, `layer:*`, and `domain:*` families (or that family's explicit `none` value), Risk, Complexity, Impact. `needs-triage` is added at filing by whoever files an issue that is not fully classified, then derived from this and never cleared by hand. |
| Size | Retired: superseded by Effort (human tasks) and Complexity (every issue). |
| `suggest:*` | Retired: the family suggestion, superseded by Tier; its namespace is removed from the agent registry. |
| `tier:adaptive` | Retired 2026-10-01: no rung on the Tier scale. The label is removed and the issue resolves through its derived Tier. |
| `tier:local` | Retired 2026-12-20: renamed to `tier:micro`, as is each `tier:<role>:local` to `tier:<role>:micro`. Readers still resolve `local` as the bottom rung, with a warning, until the alias is removed (harmon-init#2299). |
| `needs-review` | An agent still owes review work on the issue's delivery PR (triggers, responses, fixes, adjudications); keeps the issue out of the agent queue. Removed when the agent owes none, including handoff to a human; a PR waiting on a human uses `merge-ready` or `parked`. Also clears when the PR ends (merged into any branch or closed unmerged) or the issue closes. Until the vendored `integrate` skill picks up harmon-devkit#1608, it still adds the label at handoff; leave it in place until the PR ends, as the Views section of [project-management.md](project-management.md#views) describes. |

### Retained lanes and Working capacity

Handoff releases the lane's Working slot and removes its `claim:*`, while its
session, tab, panes, worktree and branch remain idle. An open delivery PR still
counts toward `max_in_flight`. Every code-change round returns to the existing
session, after admission under `max_parallel_agents`; a held open-PR fix takes
the next free Working slot before a new dispatch. The claim returns for that
round, and another passing handoff check releases the slot again. Only lane
teardown after merge closes the session or removes its worktree. Closing a PR
without merging still needs maintainer approval for teardown. A fresh run
record does not require a fresh session; replace a session only if it is gone.

## Stage and activity labels

`stage:implement`, `stage:challenge`, `stage:review`, `stage:security` and
`stage:integration` show the furthest recorded stage of an active run. Fix
rounds retain that stage. `fixing` means a recorded fix implement transition;
`verifying` means a recorded verify transition. These activity labels are
mutually exclusive. All seven mirror onto open same-repository delivery PRs
and clear at passed handoff. They never coexist with `parked` or `merge-ready`.
`stage:integration` remains present during remediation and claim pull-back.
See [Label lifecycle](dev-loop/label-lifecycle.md) for writers and recovery.

## Planned: dev flow v3

Vocabulary for the flow that [specs/dev-flow-v3.md](../specs/dev-flow-v3.md)
specifies. **None of it is in force yet.** Every term above keeps its current
meaning until the implementing milestone lands; at that point these rows move
into the tables above and the retired terms are marked there.
[Diagrams](dev-loop/dev-flow-v3.md) show how the terms fit together.

| Term | Planned meaning |
|---|---|
| machine | One host, shared by every clone, container and orchestration on it. The widest policy scope. |
| orchestration | One orchestrator session working a slate. The scope that holds lane counts and batch limits. Avoid: run (a run is one issue). |
| lane | The worktree, branch and session that execute one run. |
| batch | A short-lived branch that collects finished issues and reaches the default branch as one PR. Avoid: merge queue (the ordered list of PRs waiting to merge), milestone branch. |
| lane PR | The PR that takes one issue's lane branch into a batch. The orchestrator merges it. |
| batch PR | The PR that takes a batch into the default branch. Only a human merges it. |
| fix PR | A small PR into a batch that fixes a finding raised on the batch. |
| filling / sealed | A batch's two working states: still accepting lane PRs, or closed to new issues and on its way to the default branch. |
| rebuild | Re-creating a batch on a fresh branch from the current default branch by replaying its commits. No pushed branch is rewritten. |
| `batched` | Label on an open issue whose lane PR has merged into a batch that has not reached the default branch. The issue is complete only when its commit lands. |
| ready set | The issues that may be dispatched now: every prerequisite is landed, or batched in the batch the issue will join or in one ahead of it, and no live lane holds its files. An issue that lands alone needs every prerequisite landed. Replaces numbered waves. |
| checker | The challenger and reviewer roles together. Rigor sets their tiers relative to the implementer. |
| governing input | Anything that decides how a change is checked: policy, registry, reader, review guidelines, finder prompts, gate and scanner configuration. Read from the batch's governing commit, never from a commit only agents have merged. |
| governing commit | The default-branch commit a batch's governing inputs are read from. A batch stacked on another inherits that batch's. |
| merge broker | The only path by which an agent merges, and only into a batch. Runs only under an identity the server refuses on the default branch. |
| fix round | One correction made before the lane PR exists. |
| fix push | One correction pushed after the lane PR exists. Replaces "remediation push". |
| cycle | One review request to a PR-side finder on one head. Used for nothing else. |
| gate runner | The single entry point that runs a gate under machine admission, sets its worker count and leases its ports and sandboxes. |
| admission | The gate runner's decision that the machine has room for a gate now. |
| lease | A port range or sandbox the gate runner hands to one lane and takes back at teardown. |
| collector | A standing issue that holds one checklist line per P3 finding for an area. |
| profile | A named bundle of orchestration settings (`[profile.*]`). Replaces `[run.*]`. |
| exceptions report | The opening section of a batch PR body: what the system could not verify, findings declined or downgraded, gate-guard flags, sensitive paths touched, and lanes run below their derived rigor. |

To be retired when v3 lands: **remediation** (it names both a fix push and the
cap on fix pushes), **readiness gate** (use handoff check), **wave** (use
ready set), and `[run.*]` as a table name.
