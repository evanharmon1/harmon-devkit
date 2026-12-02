# Inventory-driven fleet run

A bare `/standardize-repo` starts here. Explicit
`/standardize-repo <repo-or-path> <new-repo|adopt-existing|update>` and
`/standardize-repo <repo-or-path> audit` retain the single-repository procedures.

The design is [fleet standardization runs](https://github.com/evanharmon1/harmon-devkit/blob/main/docs/decisions/2026-10-26-fleet-standardization-runs.md)
and [the fleet spec](https://github.com/evanharmon1/harmon-devkit/blob/main/specs/standardize-repo-fleet.md): its
“Units and orchestration” section requires an epic, tracking sub-issues and
inventory-ordered waves; “re-invocation is idempotent” requires finding and
reusing existing issues. Neither an owner map nor the operational inventory
belongs in this skill. The parent owns approval, writes and dispatch.

## Inputs and preparation

Resolve the fleet-home checkout and GitHub repository from operator configuration;
ask when missing. Read `fleet/inventory.yaml` and `fleet/decisions.yaml` there.
Perform SKILL.md's fleet container/tool-floor preflight **before publishing**.
The builder never rebuilds a container, renders a template or applies a release.

`assets/fleet-run.py` requires Python 3.9+, Mike Farah yq v4, git and authenticated
gh, plus the existing track-work and triage assets and their dependencies
(bash, jq and node). No Python package installation is needed. Resolve
`--skills-root` to the installed skills directory; the source tree's grouped
`universal/` layout and consumers' flat layout are both supported.

The inventory has a `repositories` list. Each row supplies `owner`, `repo`,
boolean `managed` and `runner_routing_audited`. A managed row also supplies
`project_type`, positive integer `wave`, `template_commit` and `skills_pin`.
Unmanaged rows carry `reason`; routing-only, deprecated, relic and template
rows are excluded by `managed: false`, never by name. Null observations may be
read for question preparation but must be refreshed before planning publication.
Duplicates are rejected case-insensitively. Waves are ascending inventory
integers, with repository names sorted inside each wave; owners can share waves.

Serialize one parent publisher per fleet release/output directory. Keep that
excluded output directory across retries and sessions. Do not run concurrent
publishers: GitHub offers no atomic issue-marker create operation.

## Collect the existing questions once

From the installed standardize-repo skill directory, using operator-resolved
paths and an exact remote-verified release tag:

```bash
python3 assets/fleet-run.py inventory --inventory /path/to/fleet/inventory.yaml \
  > /path/to/run/inventory-projection.json
python3 assets/fleet-decisions.py /path/to/fleet/decisions.yaml \
  --questions --release v3.0.0 --inventory /path/to/run/inventory-projection.json
```

Present and record answers through [fleet-decisions](fleet-decisions.md), including
the parent-owned Copier batch confirmation. Keep decisions schema v1 unchanged.
The builder requires one active structured ruling for every existing question
key, plus each selected repository's `copier_answers`; it does not turn proposal
defaults or opaque free-form rulings into approval. The approved scope selects
fleet, one inventory wave, or one managed repository. Pin the decisions snapshot
and retain its commit alongside the builder's semantic content digest.

## Review metadata and drafts

Refresh each target's fetched default branch and remote HEAD cache. The metadata
input is a YAML/JSON map keyed by normalized `owner/repo`, including a separate `epic` entry for the fleet
epic. For example, these **fictional** entries illustrate personal and organization
repositories; repeat for every selected target and supply its own vocabulary:

```yaml
epic:
  checkout: /path/to/home
  owner_type: personal
  work_type: task
  labels: [ai-generated, epic, umbrella, area:tooling, layer:integration, domain:delivery]
  impact: medium
  risk: low
  complexity: s
example/web:
  checkout: /path/to/web
  snapshot_ref: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  owner_type: organization
  issue_type: Task
  labels: [ai-generated, area:tooling, layer:integration, domain:delivery]
  impact: medium
  risk: low
  complexity: s
```

Resolve authored labels with track-work's `discover-label-guidance.sh` and
required-axis discovery, not from this example. `required_axes` may explicitly
list the target manifest's classification axes when they differ from
`[area, layer, domain]`. Include its explicit `none` values when appropriate.
The reserved `epic` entry is never reused as a tracking entry. If the fleet
home is also a target, give its `owner/repo` key separate normal metadata
without `epic` or `umbrella`; the builder refuses such labels on tracking issues.
Every issue carries `ai-generated`. Personal targets use one work-type and
rating labels; organization targets use native Issue Type and rating fields.
The existing triage helper derives Tier; the builder never chooses policy or
ownership labels. Provision missing vocabulary through the parent workflow.

Each target's `snapshot_ref` is the full fetched default SHA. The builder checks
it against `refs/remotes/origin/HEAD` and reads `.copier-answers.yml` and
`.skills-sync.yaml` at that immutable revision. Current `_commit` and skills
pin must equal the inventory observations; mismatch stops for refresh. These
reads use git objects, not potentially edited working files. The parent's fetch
and remote-identity checks remain mandatory; a cached ref alone proves no freshness.

```bash
python3 assets/fleet-run.py plan --inventory /path/to/fleet/inventory.yaml \
  --decisions /path/to/fleet/decisions.yaml --metadata /path/to/reviewed-metadata.yaml \
  --fleet-repo example/home --release v3.0.0 --output /path/to/run
```

`plan.json` records exact inputs, targets, ruling IDs, identity keys and waves.
The builder's body recipe is canonical Problem / Surface / Acceptance criteria /
Verify / Out of scope / Provenance. Each tracking draft includes release, current
`_commit`, skills pin, project type, inventory wave, decision IDs/digest and epic
link. Review that recipe and the plan with the maintainer before publication;
classification completeness never supplies write approval. The plan output prints
`plan_digest`. The operator reviews the content, then supplies that exact digest
as `--approve-plan` to publish. The builder never supplies its own approval; a
model must not approve its own plan. Missing approval, a mismatched digest or
changed inputs refuse publication before any issue operation.

## Publish and resume

Only `publish` writes GitHub. The parent invokes it after explicit plan approval.
It never calls the triage writer, sets `TRIAGE_EXECUTE`, or changes `TRIAGE_REPO`.
The complete metadata input is
required even when issues already exist. Use the same arguments as `plan`:

```bash
python3 assets/fleet-run.py publish --inventory /path/to/fleet/inventory.yaml \
  --decisions /path/to/fleet/decisions.yaml --metadata /path/to/reviewed-metadata.yaml \
  --fleet-repo example/home --release v3.0.0 --output /path/to/run \
  --approve-plan '<operator-approved-digest>'
```

The newly calculated plan must equal the reviewed `plan.json`. Missing inputs,
stale observations or incomplete metadata refuse publication. New issue bodies
pass track-work's authoring check and exact-argv receipt verification before
`gh issue create`. For personal owners the ordinary axes and rating labels
travel at creation; organization owners receive the ordinary axes and native
Issue Type, while their ratings still need the supervised field-writing step.
Publication journals `classification: pending` for each issue in the existing
run-state file and emits `dispatch_ready: false`. It prints one shell-quoted
supervised `task --dir <checkout> triage -- --execute <issue-specific note>`
command per repository. Only the operator runs those commands in their own
interactive, repository-bound wrappers; a publisher must not attempt to reuse
one repository's supervised environment for the fleet. Personal derived Tier
also remains pending until verified, since authoring cannot select that label.
A failure is incomplete publication, never a clean slate.

The epic has the standalone line `Fleet run key: standardize-repo/v1/<digest>`;
each child has `Fleet target key: standardize-repo/v1/<digest>`. The SHA-256
identity hashes canonical JSON containing normalized fleet repository and exact
release, plus target repository for children. It excludes mutable titles, wave
order and status. All-state, all-page repository issue lists are matched locally
by the whole line; the search API is never used. PR results are excluded;
duplicate markers refuse. Closed matching issues are reused without reopening.

`run-state.json` journals pending creates, confirmed issue numbers and links.
A successful create is saved before the next list read. On resumption, saved
numbers are fetched directly and their marker checked, then reconciled against
the live list. Thus even a lagging list cannot create duplicates. A failed create
leaves a pending reservation: if the matching issue is not visible, stop for
parent reconciliation rather than guessing the write failed. Keep the file;
resolve any ambiguous reservation with live evidence before retrying. The state
file grants no ownership and never overrides a conflicting live marker.

Seed [the existing report marker pairs](fleet-report.md#marked-regions), using
the returned epic number. The epic's marker-initialization edit is separately
receipt-checked and verified; child drafts include their report pair at creation.
An existing issue's notes, criteria and report contents survive reinvocation.
Missing links are attached once and re-read. Permission, parent-conflict and
unknown linking failures stop publication. Only an explicit unsupported
cross-organization capability response uses the spec's fallback: append tracked
links to the epic, retain each child's epic backlink, and emit an explicit-list
handoff. Do not interpret a generic 422 or 403 as this capability refusal.

## Verify classification without writes

After supervised classification, run `status` with the same inventory, decisions,
metadata, release, fleet repository, output and skills-root arguments as `plan`.
It needs no approval digest because it makes no GitHub writes. It reads each
recorded issue live and calls the existing `triage-scan.sh --repo <repo> --all`
from the matching checkout, once per repository. All recorded issues must have
one scan row: a missing row, including an issue no longer in the open-issue
scan, is indeterminate and refuses with non-zero exit, never guessed complete.

The shared scanner must attest ordinary axes, the owner-specific ratings and
native Type, and one valid derived Tier with no outstanding Tier repair flag.
Organization rating labels never substitute for fields. Unknown or conflicting
facts keep the issue pending. Status changes only that issue's
`classification` marker to `completed` or `pending` in the existing run state,
and refreshes the existing handoff's `dispatch_ready` and remaining operator
commands. Re-running publish keeps the same issues but requires fresh status
verification. Only a current `dispatch_ready: true` result authorizes handoff;
a pending result is not a dispatch instruction. No second classification state
file, new schema, retry framework or classification writer is introduced.

## Hand off to orchestrate

Once status verifies completion, `handoff.json` carries profile `standardize-repo`, epic input (or explicit list
for the documented fallback or a narrowed scope on an existing epic),
repository-qualified issues and source wave
membership. Feed its input to existing `orchestrate/assets/slate-input.mjs`.
The orchestrator resolves the named run profile and uses its existing locked
`plan-revise.mjs genesis` flow to write the complete validated plan. It supplies
lane fences, resolutions and capacity decisions; this builder never invents
those fields or dispatches lanes. Translate source waves into contiguous plan
wave positions when needed while retaining inventory wave values as provenance.

The existing wave-release rule waits for handoff pass, and real dependency
edges still wait for merge. No orchestrate code changes are needed. Re-running
the builder for the same release resumes the same epic and children; a new
release creates a separate identity. Live fleet rollout and cross-organization
permission verification happen only during an authorized pilot, not offline tests.
