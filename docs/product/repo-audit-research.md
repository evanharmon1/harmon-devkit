# What should a whole-repository audit check?

Research for [harmon-devkit #4](https://github.com/evanharmon1/harmon-devkit/issues/4). The proposed skill is `/repo-audit`. Its unit of review is a repository snapshot, including unchanged code. “Deep review” keeps its existing meaning of reviewing a sealed batch of PRs.

## What other audits actually do

These are first-party descriptions of audit methods. They establish what the authors ask their reviewers to inspect. Finding rates and accuracy would need independent evaluation.

| Source | Checks and transferable ideas |
| --- | --- |
| [Oren Segal’s codebase-audit](https://github.com/OrenSegal/codebase-audit#fundamentals-the-audit-checks) | Checks competing sources of truth, late or duplicate updates, partial writes, older data, resource growth, restoration, and whether CI exercises the tests that should detect regressions. Separates plausible concerns from observed failures. |
| [Trail of Bits’ audit-context-building](https://github.com/trailofbits/skills/blob/main/plugins/audit-context-building/skills/audit-context-building/SKILL.md) | Follows a function’s assumptions into callers and dependencies to locate the actual enforcement point. Unresolved questions remain visible for the later reviewer. This is a model for the mapping step. |
| [Bhargavtz’s application audit](https://github.com/bhargavtz/audit-skill#codebase-audit) | Maps routes and exercises critical user journeys, viewport sizes and accessibility. Records blocked runtime checks. This is a useful extension for an application with a runnable UI. |
| [dividedby’s repo-audit](https://github.com/dividedby/skills/blob/main/skills/engineering/repo-audit/SKILL.md) | Classifies the repo, runs a stack-specific baseline, examines code, security, docs and design, and verifies serious findings at their source. It also includes fleet standards and market positioning. Its report identifies what reviewers could verify and where evidence was unavailable. |
| [pietz’s code-audit](https://github.com/pietz/skills/blob/main/skills/code-audit/SKILL.md) | Builds a code map before sending reviewers through conventions, cross-module coherence, refactoring, and security/performance. Findings need a location and an impact. Correctness is opt-in here. For Harmon it deserves a default pass because mismatches between individually plausible components are precisely what a PR review can miss. |
| [Matt Pocock’s improve-codebase-architecture](https://github.com/mattpocock/skills/blob/main/skills/engineering/improve-codebase-architecture/SKILL.md) | Uses change history to locate friction, then follows a concept across modules. Asks whether an interface hides meaningful complexity, callers have to know implementation details, or tests can exercise the real behavior through the interface. |
| [OpenSSF Scorecard checks](https://github.com/ossf/scorecard/blob/main/docs/checks.md) | Inspects the delivery system as a separate surface, including workflow permissions, dependency pinning, code review and release practices. Local workflow files can establish some of these facts. Effective server-side settings require their own evidence. |
| [Stryker’s mutation-testing guide](https://stryker-mutator.io/docs/) | Checks whether a test detects a change such as an inverted condition. This supplies a concrete question to ask about a well-covered critical path. Mutation testing can provide evidence when the repo already supports it. |
| [Google SRE’s monitoring guidance](https://sre.google/sre-book/monitoring-distributed-systems/) | Examines latency, traffic, errors and saturation. For a service, these signals help test both a performance hypothesis and whether an operator can detect user impact. |

## Proposed checks

| Area | Evidence to seek |
| --- | --- |
| Correctness, contracts and data integrity | Follow a critical operation through its callers and consumers. Check defaults, units, exit codes, schema compatibility, legacy records, concurrent writers, duplicate delivery and partial writes. |
| Security and privacy | Trace identities, permissions and sensitive data through each entry point. Check that alternate paths enforce the same ownership rules and that logs and artifacts handle sensitive values appropriately. |
| Architecture and composability | Compare real callers. Look for policy copied between modules, dependency cycles, leaked storage details, interfaces that force callers to coordinate steps, and components that only work in one hidden order. |
| Maintainability and code smells | Look for diverging copies, obsolete paths, scattered configuration and unusually costly changes. Trace the consequence of each smell. A large file alone says little about the cost of maintaining it. |
| Tests and coverage | Map critical contracts to assertions. Check failure, retry and compatibility paths, fixtures that can drift from production, mocks that hide integration errors, and suites omitted from CI. Name the scope of any coverage measurement. |
| Performance, scalability and cost | Follow work as input, history or concurrency grows. Inspect repeated queries, unbounded scans, retained memory, external calls and CI fan-out. State input assumptions. Distinguish demonstrated growth in work from measured runtime impact. |
| Dependencies, build and delivery | Trace source through build to the exact artifact consumers receive. Check lockfiles and pins, dependency advisories, CI permissions, reproducible installation, and differences between local verification, CI and release gates. |
| Reliability, operations and recovery | Follow failure through detection, retry, cleanup and recovery. Check timeouts, restartability, actionable diagnostics, rollback or restore, and whether the documented recovery actually fits the stored state. |

Apply documented standards and ecosystem conventions within each area. Check documentation wherever it promises behavior, especially defaults, setup, deployment and recovery. For a UI, add accessibility and critical user journeys. For a library or CLI, add public compatibility and packaging. For templates or agent skills, add portability, provenance, synchronized copies, and a consumer-install walkthrough. These are proposed decisions for Harmon.

## How to get value beyond a PR review

1. Record the revision and inventory the shipped surfaces, including scripts, templates, jobs, CI and release artifacts. Identify the repo type and documented invariants.
2. Select high-consequence workflows alongside frequently changed areas. Include a stable, high-consequence path that recent PR reviews would be unlikely to revisit. Mark each surface examined, sampled, unverified or inapplicable with a reason.
3. Follow each selected workflow across boundaries. In harmon-devkit, one productive first trace would follow a canonical skill through packaging or sync into a consumer, then inspect which test would detect an omitted support file.
4. For each finding, give the affected path, trigger, consequence, supporting evidence, severity under the repo’s P0–P3 scale, and a way to verify a fix. Keep leads needing measurement separate. Group symptoms with one root cause.
5. Return a read-only report ordered by consequence. A short coverage table and prioritized findings let the maintainer decide what to investigate or fix without an aggregate health score hiding a serious defect.

## Tracking findings after the audit

The skills draw the line at different places. Oren Segal's audit produces a ticketed remediation plan and retains findings rejected on review. Dividedby's repo-audit produces one private report and delegates issue creation to a later, explicit step. Pietz's code-audit consolidates findings from different reviewers that describe the same underlying problem. [Oren Segal](https://github.com/OrenSegal/codebase-audit) · [dividedby](https://github.com/dividedby/skills/blob/main/skills/engineering/repo-audit/SKILL.md) · [pietz](https://github.com/pietz/skills/blob/main/skills/code-audit/SKILL.md)

Google SRE gives accepted actions a tracking number, owner, priority, and verifiable end state. GitHub code scanning retains a dismissal reason and supports reopening an alert. For Harmon, a dated report preserves evidence and coverage at a commit. The issue or PR linked to each finding tracks delivery. [Google SRE Workbook](https://sre.google/workbook/postmortem-culture/) · [GitHub alert resolution](https://docs.github.com/en/code-security/how-tos/manage-security-alerts/manage-code-scanning-alerts/resolve-alerts)
