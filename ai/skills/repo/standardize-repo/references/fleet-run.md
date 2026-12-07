# Inventory-driven fleet run

A bare `/standardize-repo` starts here. A request that names one repository
routes to its single-repository form, never to the bare fleet run. Explicit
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
  labels: [ai-generated, epic, area:tooling, layer:integration, domain:delivery]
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
`plan_digest`. The approval digest comes from the user's reply after they have
seen the plan; the agent never supplies it from its own plan output. Use that
reply's exact digest as `--approve-plan` to publish. Missing approval, a mismatched digest or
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
Publication does not track or verify classification completion. For every current
approved target issue and an organization-owned fleet epic, it prints an advisory
and a read-only command using that checkout's vendored triage scan. A personal
epic receives its rating labels at creation; the target steps remain separate.
When the checkout has a `triage` Taskfile task and an executable
`scripts/triage.sh`, it also prints the supervised task command. An execute run
writes labels, native Issue Types, and the rolling report in that repository.
When that entry point is absent, the issue stays unclassified until one is
adopted; no unavailable write command is printed. A missing vendored scan is
reported explicitly. Only the operator runs supervised commands in their own
interactive, repository-bound wrappers; the publisher never reuses one
repository's supervised environment for the fleet. The operator completes and
verifies ordinary axes, organization fields and derived Tier through those
supervised steps. A failure is incomplete publication, never a clean slate.

The epic has the standalone line `Fleet run key: standardize-repo/v1/<digest>`;
each child has `Fleet target key: standardize-repo/v1/<digest>`. The SHA-256
identity hashes canonical JSON containing normalized fleet repository and exact
release, plus target repository for children. It excludes mutable titles, wave
order and lifecycle state. All-state, all-page repository issue lists are matched locally
by the whole line; the search API is never used. PR results are excluded;
duplicate markers refuse. Closed matching issues are reused without reopening.
The marker identity includes the inventory's repository name. If a current plan's
repository name redirects to a renamed repository, publication refuses and names
the old and current names for reconciliation before retrying. Repositories excluded
from a narrowed plan are not queried by the rename check.

`run-state.json` journals pending creates, confirmed issue numbers and links.
A successful create is saved before the next list read. On resumption, saved
numbers are fetched directly and their marker checked, then reconciled against
the live list. Thus even a lagging list cannot create duplicates. A failed create
leaves a pending reservation: if the matching issue is not visible, stop for
parent reconciliation rather than guessing the write failed. Keep the file;
resolve any ambiguous reservation with live evidence before retrying. The state
file grants no ownership and never overrides a conflicting live marker.
Reused issues must be authored by the authenticated user or the author recorded
for that issue in the saved run; saved issue reads must still belong to the saved
repository. A reused epic must retain its `epic` label. Fleet GitHub calls refuse
`GH_HOST` values other than `github.com`. Saved sub-issue links are the union of
links read, so a child detached by hand after publish makes the next publish
refuse with "saved sub-issue link is not visible"; re-attach the child to the
epic and retry the same run.

At the start of the plan, publish and status phases, once the arguments parse, remove
`handoff.json`; write it only after the complete publish succeeds. A usage error leaves the previous file.
A refused plan or failed publish after parsing leaves no handoff file. A
successful publication records its plan digest in the existing run state;
status refuses a different plan.

Seed [the existing report marker pairs](fleet-report.md#marked-regions), using
the returned epic number. The epic's marker-initialization edit is separately
receipt-checked and verified; child drafts include their report pair at creation.
An existing issue's notes, criteria and report contents survive reinvocation.
Reused epic and child report pairs use the report tool's validation: markers
must occur exactly once, in order, on standalone lines, including when a marker
is quoted elsewhere in the body. Restore invalid markers on the named issue and
retry the run. Publication does not repair an invalid pair.
A reused epic with both markers deleted is initialized again because it cannot
be distinguished from one awaiting initialization; its other content is not rewritten.
Missing links are attached once and re-read. Permission, parent-conflict and
unknown linking failures stop publication. Only an explicit unsupported
cross-organization capability response uses the spec's fallback: append tracked
links to the epic, retain each child's epic backlink, and emit an explicit-list
handoff. Do not interpret a generic 422 or 403 as this capability refusal.

## Hand off to orchestrate

The publish phase's `handoff.json` is informational and has `dispatch_ready: false`.
It states: "classification is completed and verified by the operator's supervised steps; this tool does not verify it".
It carries profile `standardize-repo`, an explicit list of only the approved
tracking issue URLs, their repository-qualified issue identities and source
wave membership. It never uses an epic as the slate selector: later children
attached to the epic cannot enter the approved list. After the operator's
supervised steps, run `status` with the same arguments as `publish` (without
`--approve-plan`). It checks the reviewed and published plan digest, reads each
recorded issue and runs the canonical triage scan in each target checkout.
It reports missing classification and only marks the explicit-list handoff
ready when every target is complete. The operator must rerun status for current
evidence; it makes no GitHub writes. If a recorded issue is closed, reopen that
same issue and re-publish, or narrow the reviewed plan to exclude its repository
and re-publish. Status refuses a changed plan until it is published.
Status also requires the fleet epic to exist and be open, and validates the
report markers on the live epic and every tracking issue before writing a handoff.
Status refuses a target labelled `human` or `umbrella` because dispatch would drop it.

The parent feeds the ready explicit list to the existing
`orchestrate/assets/slate-input.mjs`.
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
