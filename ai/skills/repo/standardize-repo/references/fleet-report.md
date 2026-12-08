# Fleet report contract

`assets/fleet-report.py` uses Python 3's standard library and requires GitHub CLI
2.94.0 or newer for the issue `parent` JSON field. It renders a per-run fleet
report on the epic and a per-repository report on each tracking issue.
The inventory remains cross-run state; this asset creates no dashboard, issue,
PR, configuration, secret, or readiness decision.

## Commands and ownership

From the standardize-repo skill directory:

```sh
python3 assets/fleet-report.py render --input /path/to/run-report.json
python3 assets/fleet-report.py write --input /path/to/run-report.json
```

`render` prints JSON containing `reports[]` with `issue`, `kind`, and `body`.
It reads the existing targets and, when human tasks are present, resolves their
collector without writing or reopening it. It previews the complete epic and
tracking bodies, including human follow-ups and all prose outside the marked
region. It also checks whether their proposed collector update fits and
shows pending routing when a size refusal prevents confirmation. Follow the guarded
track-work provisioning steps under [Marked regions](#marked-regions). `write` is an
explicit GitHub mutation command: run it only under the parent's authorization
for those targets. It edits existing issue bodies, without changing titles,
labels, claims, PRs, or report input. `--gh /path/to/gh` injects a single
executable path for tests; it is never shell code. GitHub.com issue identities
are explicit `repo` and `number` pairs; this version does not support other hosts.

At **each lane transition** (including planned, working, draft publication,
stage:integration, blocked, parked, merge-ready, merged, closed, and no-change), the
lane returns its updated input row to the parent. The parent refreshes the run
snapshot and runs `python3 assets/fleet-report.py write --input /path/to/run-report.json`.
The parent runs that same command again **after its reconcile writes and
re-probes**, including post-merge metadata and image results. Serialize report
writes for one run, including human collector appends, across lanes and owners;
lanes never race to publish the shared epic. This command reports lifecycle
facts supplied by the run; it never grants readiness or derives a handoff check.

Exit 0 means render succeeded, or all requested writes were confirmed (including
unchanged bodies). Exit 2 means invalid input, refused identity, an oversized
body, failed read or write, or mismatched readback. `write` measures each full
proposed body against GitHub's 65,536-character limit, counted in Unicode
code points, before its first mutation.
It skips oversized edits and reports their issue identities and sizes after
publishing the remaining eligible bodies. It also skips reopening a completed
collector when the proposed body already exceeds the limit. GitHub has no
multi-issue transaction. Retry incomplete publication from the same complete
input after fixing the cause. Fresh reads and task identities avoid duplicate
publication.

With a 25-character `owner/repo` name and 96 reconcile rows per repository,
the epic reaches the ceiling at about 170 repositories with no skills pin, or
about 114 with a full preflight skills pin including pin, minimum, latest, lag,
verdict, ruling, and planned action. With one owner heading and one human
follow-up summary per repository, the collector reaches the ceiling at about
247 repositories with the same name length.

With maximum-length owner and repository names, the estimates are about 61
repositories for the epic and 99 for the collector. Skills-pin detail, owner
headings, preserved prose, and the rebuild queue affect the actual ceilings.
Beyond the ceiling, the overflow diagnostic names the skipped issue.

## Input version 1

The parent projects its run record, lane evidence and probe results into this
JSON snapshot. Keep it outside shipped assets and omit credentials, secret
values and private inventory paths. Reconcile and devcontainer producers need
only supply the optional arrays below; they do not need a new reporting writer.
Array order is retained for answers, non-adoption and probes; repositories and
collector owners are sorted by repository/owner for a deterministic report.
There are no generated timestamps.

```json
{
  "version": 1,
  "run": {
    "release": "v9.0.0",
    "epic": {"repo": "example/fleet", "number": 10}
  },
  "rebuild_queue": [
    {"wave": 1, "workspace": "example-workspace", "command": "devcontainer up --workspace-folder /workspace"}
  ],
  "repositories": [
    {
      "repository": "example/app",
      "tracking_issue": {"repo": "example/app", "number": 20},
      "pr": 21,
      "head": "0123456789abcdef0123456789abcdef01234567",
      "state": "working",
      "answers_changed": [
        {"key": "devcontainer", "before": false, "after": true}
      ],
      "non_adoption": ["Keep the repository's custom deployment task"],
      "non_adoption_count": 1,
      "skills_pin": {
        "repository": "example/app",
        "open_sync_prs": [],
        "pin": "v1.0.0",
        "minimum": "v1.0.0",
        "latest": "v2.0.0",
        "verdict": "ok",
        "pin_lag": "behind v2.0.0",
        "ruling": "merge-first",
        "planned_action": {"sync_prs": "none", "pin": "leave", "target": null}
      },
      "reconcile": [
        {"item": "repo-settings", "probe": "matches", "action": "none", "class": "agent-apply"},
        {"item": "ci-app", "probe": "token mint failed", "action": "pending", "class": "human-only", "task": "Install the CI App"}
      ],
      "devcontainer": [
        {"item": "definition", "probe": "rendered", "action": "none", "class": "observation"},
        {"item": "image", "probe": "workflow-run conclusion: success; push: unknown: push not observable without the packages scope", "action": "none", "class": "observation"},
        {"item": "workspace", "probe": "stale", "action": "rebuild queued: run the workspace rebuild command", "class": "human-only", "task": "Rebuild the workspace after the wave merges"}
      ],
      "post_merge_metadata": "pending merge"
    }
  ]
}
```

- `version`, `run.release`, `run.epic`, and nonempty `repositories` are required.
  A run is identified by the epic's repository and number; one epic per run.
- Each row requires a unique `repository`, its same-repository `tracking_issue`,
  and `state`. References use positive issue numbers and `owner/name` strings.
  The epic and tracking targets must all differ. No repository is inferred from
  the shell's current directory or gh defaults.
- `state` is one of `planned`, `working`, `draft`, `stage:integration`, `parked`,
  `merge-ready`, `merged`, `closed`, `blocked`, `no-change`. These are report
  values, not a second set of labels. `pr` is a positive PR number or null;
  `head` is a full lowercase 40-hex commit SHA or null. Absent values mean no PR
  or head evidence, not a successful check.
- `answers_changed` defaults to an empty array. Entries require `key`, `before`
  and `after`; values can be JSON scalars or structures, escaped for Markdown.
  Exclude sensitive answers before supplying the snapshot.
- `non_adoption` defaults to an empty string array; the count is derived from
  it. If `non_adoption_count` is supplied, it must equal the list length.
- `skills_pin` accepts the repository's JSON object from
  `assets/skills-sync-preflight.sh` unchanged, or null/absent for `not run`.
  The report summarizes pin, minimum, latest, lag, verdict, ruling, planned
  action and reason. The producer owns its preflight verdict.
- `reconcile` and `devcontainer` are optional arrays. Absent or empty arrays
  render **not run**, except that an absent or empty `reconcile` array renders
  the repository's `reconcile_reason` instead when present. `reconcile_reason`
  is optional nonempty text. Every row has unique `item` text within its array and
  nonempty `probe`, `action`, `class` text. Include empirical evidence in
  `probe`, actual action or pending status in `action`, and the classified
  producer value in `class`. `human-only` also requires a nonempty `task`.
  Devcontainer rows carry definition, CI verification and required-check status,
  the devcontainer-build workflow run conclusion for the merged head, workspace
  staleness and rebuild command as available. The conclusion does not by itself
  prove an image was built. This asset performs no probes or rebuilds itself.
- `rebuild_queue` is an optional array projected by the parent from every
  workspace named by the decisions file. Each unique workspace has a positive
  `wave` and a nonempty `command`. The epic sorts by wave, then workspace,
  and shows each command verbatim in GitHub’s rendered view for the maintainer to run after that wave merges.
  A rebuild command must be a single line and cannot contain control characters.
  Commands render as code spans; the report never executes them.
- `assets/devcontainer-probe.sh --repo OWNER/NAME --checkout PATH --head SHA
  --base DEFAULT_BRANCH [--merged-head SHA] [--gh EXECUTABLE]` emits the
  `devcontainer` array. It reads head checks, effective branch rules and, after
  merge, the devcontainer-build workflow run conclusion for the exact merged head;
  missing or unreadable evidence is unknown. Push is always unknown because it is
  not observable without the packages scope. It makes no
  GitHub writes and needs no packages scope. The checkout must contain the
  named commits. The staleness row reports whether its comparison can run, not
  whether the running image is fresh.
- `post_merge_metadata` is optional nonempty text; absent renders `not run`.
  It reports pending/completed/failed metadata work without implying PR readiness.

The epic's Reconcile column contains per-repository counts for pass, fail,
manual, unknown, not run, and other outcomes when present. If there are no
items and the row has `reconcile_reason`, it shows the reason instead of counts.
The linked tracking issue carries the full set of rows and evidence.

## Reconcile probe

Run the probe in the target's trusted checkout with Python 3 and go-task.
For a standalone probe, from the standardize-repo skill directory:

```sh
assets/reconcile-probe.sh "$TARGET" > "$RECONCILE_ROWS"
```

With the applied-state verifier, pass `--reconcile-output "$RECONCILE_ROWS"`
to capture the same array and keep the advisory from the same ruleset run.
Use a scratch output file outside the target and copy its JSON array into the
repository's `reconcile` field. Retain the probe's stderr separately when the
gap report needs the full ruleset diff.

The probe calls the target's `audit:github` without task arguments and
`audit:ruleset` when available. It reads `checklist-classes.json` in that
checkout. A checklist row preserves its catalog class and the audit outcome
and reason. A failed item with a catalog write task is `pending`. Other
items use `none`. Human-only items use the catalog write task or its checklist
label as the task text. Passing human-only rows stay in the report and do not
create collector tasks. The ruleset comparison reports one observation row
with the outcome and, for drift, the number of added and removed diff lines.

Manual and unknown results retain those outcomes. Audit exit 2 or an incomplete
or inconsistent result adds an unknown run observation. The probe checks for the
target catalog before running the audit task and reports a missing catalog as
unknown. A missing audit task reports `not run`. If the probe cannot produce an
array, report it as `not run`. The probe makes no GitHub write. The lane returns
rows to the parent.

## Parent reconcile writes

Only the parent invokes `assets/reconcile-apply.sh`. Keep one parent writer for
the fleet run: it processes repositories in owner/name order, one repository
and one task at a time. Do not run multiple writers against the same owner.
Lanes return probe rows and never receive the parent identity file.

Prepare a parent-owned JSON file outside the target checkouts, bound to the
report's release and epic. `checkouts` names exactly the report repositories
and their trusted, clean default-branch checkout paths:

```json
{
  "role": "parent",
  "run_id": "fleet-v9",
  "release": "v9.0.0",
  "epic": {"repo": "example/fleet", "number": 10},
  "checkouts": {"example/app": "/path/to/app"}
}
```

The run ID is the parent's existing run identity. The file records the parent's
authority; it is not a credential or a sandbox against a caller who can forge
parent inputs. Keep it in parent-controlled run storage. Missing identity,
`role: lane`, a mismatched run ID, release or epic refuses before any GitHub
call. The helper supports github.com only and refuses a different `GH_HOST`.

From this skill directory:

```sh
assets/reconcile-apply.sh --parent-run /path/to/parent.json --run-id fleet-v9 \
  --input /path/to/run-report.json --decisions /path/to/fleet/decisions.yaml \
  --output /path/to/reconciled-report.json
```

Use an output path outside every target checkout. The decisions file is the
existing configurable fleet-home file, not shipped data. The writer uses
`fleet-decisions.py` to validate it and select the release's active
`reconcile_classes` ruling, including supersession; missing or conflicting
approval refuses. No decisions or target catalog is changed.
After the writer completes, the parent continues from the writer's `--output`
snapshot so subsequent reports retain its observed outcomes. Targets need at
least harmon-init v5.20.0 for `task audit:github -- --issue`.

For each eligible repository, the writer requires the checkout's `origin` to
match the target, its current branch and HEAD to match the live default branch,
a clean tree and `_commit` equal to the selected release. When `_commit` records
an immutable template SHA, supply `template_commit` in the parent file only
after the parent has verified that SHA against the selected template release.
For a merged lane PR it also reads the live merged state, default base branch
and merge commit ancestry. A repository with `pr: null` must have
`state: no-change`; a no-change repository may instead name a PR merged into
the default branch, subject to the same PR proof. Blocked, open-PR, closed-unmerged, dirty, unproven-release
and unavailable checkouts leave unapplied rows `pending: <reason>` and preserve
previously recorded `applied:` actions. They hold no other repository back and
run no target task, including status publication.
If the repository has no reconcile items, the writer instead records the
failure as `pending: <reason>` in the repository row's `reconcile_reason`;
the fleet summary and repository report render that field. A later attempt
replaces or clears the reason according to its current release proof.

Executable commands come from the proven checkout's `checklist-classes.json`,
never the returned lane row. An item/class mismatch, unapproved class, null
task or task with shell syntax/arguments is `refused: <reason>`. Only a single
`task NAME` from an approved agent-apply class can run. Human-only and
unknown-when-unprivileged classes never run a write task. Passing items need
no write; a passing unapproved or never-writable row records `none` unless it
already records an `applied:` action. Manual/unknown observations do not authorize one.

After the repository proof and class approval succeed, a fleet-approval row
runs its task with `-- --repo <proven-repository> --yes`. Its child environment
contains only PATH, HOME, GitHub credentials/configuration, TLS certificate
settings and the writer's `HTTPS_PROXY`, `https_proxy`, `NO_PROXY` and `no_proxy`
settings, plus the pinned GitHub host and repository; inherited target selectors
are excluded. Its re-probes use the same environment. The row records the approved
class set and decision ID, approver and date, and retains earlier approval evidence
when a resumed snapshot changes its action, including a refusal or unexpected failure.
Ordinary agent-apply tasks receive neither argument. Go-task silently
drops both arguments if a task definition does not forward `{{.CLI_ARGS}}`; the
writer cannot detect that. The shipped `setup-ruleset.sh` then refuses the
non-interactive change without `--yes`, and the row is recorded failed. A
diverged task that writes without `--yes` would not receive the explicit target.
The parent must route a failed fleet-approval row to the human collector.

Immediately before an eligible write the writer re-probes the item and skips a
write that already passes. The write, each probe and the status audit have a
300-second bound (override with `--timeout` in seconds); a timeout records a
failure and later repositories continue. The writer uses the target's own
Taskfile and refuses targets without one. It refuses an output inside any
target checkout before creating the output. A missing Taskfile records a failed
status row. On SIGINT, SIGTERM, SIGHUP or SIGQUIT, the writer terminates the
running child process group and saves known outcomes in the snapshot when
possible; completed rows are retained, the interrupted operation is marked
failed, and later work remains pending. An interruption during report
publication saves the snapshot without retrying an already-written report.

After every attempted task, including a failed task, the writer invokes
`reconcile-probe.sh` and records the same item's new probe evidence. Only a
zero task exit followed by a passing same-class probe records `applied`.
Contradictory, missing or unavailable re-probes record `failed`, with unknown
evidence when the item cannot be observed. Each eligible repository then runs
`task audit:github -- --issue` once. Its `audit:github:status` observation records
the exit; 0 means the status issue was published. Exit 1 records `applied` only
when every nonempty output line is a JSON row, at least one row reports `fail`,
and stderr has no Python traceback. The audit has no completion marker, so an
exit 1 after complete drift rows without a traceback can still read as published.
Exits 2 (unavailable), 4 (refused target) and every other
nonzero exit, including 127 when execution is unavailable, record failure.

The output destination is checked before any write task; a missing or unwritable
parent refuses with exit 2. Each snapshot is written to a sibling candidate,
flushed and synced before atomic replacement, preserving the previous snapshot
if the write fails. Atomic replacement replaces a destination symlink rather
than its target, uses the candidate's mode (normally 0600), detaches hard links,
and can leave a candidate behind if the process is killed before cleanup. The
snapshot is saved after each repository completes, before `fleet-report.py`
publishes it. A repository-local error is recorded as
failed and later repositories still run. The existing
report path routes human-only gaps and unknown-when-unprivileged access gaps
to the epic's collector with probe evidence on the tracking issue. Provision
that collector lazily through track-work before invoking the writer. An unknown
item keeps its class; an unknown outcome asks to restore probe access, while a
fail or manual outcome asks `Verify <item>`. Probe evidence stays on the tracking
issue without changing the collector task's identity or a human's tick.
Runtime repository administration and issue-write
permissions remain the parent's responsibility; missing access is reported.

Exit 0 means the batch and report publication completed (including explicit
pending/refused rows); exit 1 means a write, re-probe or status publication
failed; exit 2 means invalid parent/approval input or failed report publication.
Keep the saved output after a publication failure and inspect/re-probe before
retrying writes. The writer neither grants PR readiness nor changes lane state.

### Renovate health probe

Run the read-only Renovate health probe unconditionally (even when reusing
`--reconcile-output` instead of running standalone `reconcile-probe.sh`) with
`RENOVATE_ROW` set to an output path in the run scratch directory, and append
its single-element `reconcile` array to the repository's `reconcile` rows:

```sh
assets/renovate-health.sh --repo OWNER/NAME --checkout "$TARGET" > "$RENOVATE_ROW"
```

It makes no GitHub write and combines two signals into one `renovate-health`
row:

- **Dashboard**: reads all open non-PR issues via `gh api --method GET` for
  Renovate authors (`renovate[bot]`, `renovate-bot`, or `app/renovate`). One
  exact `Dependency Dashboard` issue is present; multiple open dashboards or an
  exact title paired with a retitled one (`Dependency Dashboard` substring) fail
  with all issue numbers listed while preserving presence; retitled-only issues
  read as absent with their numbers listed. Any failed read reports `unknown`.
- **Config**: runs `assets/verify-applied.sh --renovate-only "$TARGET"` to reuse
  `verify_renovate` and its symlink/missing-file gating without running the rest
  of the verifier. Drift (differing keys, symlink, invalid JSON object, or
  missing config when a recorded baseline expects it) fails; unavailable tool,
  missing/unreadable `.copier-answers.yml` or `_commit`, unapproved tag
  baseline, non-canonical `_src_path`, or clone/render errors report `unknown`.
  An invalid `renovate.json` reads as drift only when the comparison can run;
  otherwise it reports `unknown`.

`probe` starts with `unknown:` when either half is unknown, else `fail:` when
either half fails, else `pass:` (saying `healthy` with action `none`). `class`
is `human-only` (with `task: Install and activate Renovate`) only when the
dashboard is known to be absent (winning over config drift), else `agent-apply`
when the config is known to drift, else `observation`. When both
`renovate-health` and the catalog dashboard rows
(`template-install-and-activate-renovate-instal-016` or
`root-install-and-activate-renovate-instal-015`) appear in `reconcile`,
`fleet-report.py` folds the catalog row into `renovate-health` so one Renovate
row renders (carrying a non-passing folded `human-only` task into
`renovate-health` only when the dashboard half itself is `unknown`).

## Marked regions

Each delimiter occupies its own line and follows
`<!-- fleet-report:<owner>/<repo>#<N>:<section>:begin|end -->`, with lowercase
owner and repository names (letters, digits, underscores, periods, and hyphens),
a positive decimal issue number without leading zeros, and section
`fleet` or `repository`.

1. Create the epic through track-work with its normal authoring check and
   receipt verification. Use GitHub's returned issue number in the epic's
   marker pair.
2. Add that pair to the epic body. Run track-work's authoring check on the
   full proposed body with the epic's current title and metadata, then verify
   the receipt against `gh issue edit <epic-number> --repo <owner/repo> --body-file <draft>`.
   Run that edit with the same body file after receipt verification passes.
3. Include the repository marker pair in each tracking issue draft before
   running its track-work authoring check and receipt-backed create. Use
   the epic's repository and number even when the tracking issue lives in
   a different repository.

The epic body must contain exactly one pair of standalone marker lines:

```markdown
<!-- fleet-report:example/fleet#10:fleet:begin -->
<!-- fleet-report:example/fleet#10:fleet:end -->
```

Every tracking issue uses that same epic identity with `repository` as kind:

```markdown
<!-- fleet-report:example/fleet#10:repository:begin -->
<!-- fleet-report:example/fleet#10:repository:end -->
```

`write` checks all report marker pairs and complete proposed bodies before any
mutation. It re-reads each epic or tracking body immediately before its edit
and refuses a body that changed since preflight. Missing, repeated, reversed
or inline delimiters refuse publication. The regenerated region includes only
its own delimiters and content, preserving prose, criteria and trailing
newlines outside it. A byte-identical result makes no edit. Each edit is read
back and compared exactly. Serialize publishers because GitHub body replacement
is last-write-wins.

## Human-only routing

The parent follows track-work's **Human tasks go to a collector** procedure.
Before publication, lazily provision the epic's `(HUMAN):` collector through
that procedure if one does not yet exist, including full metadata, `human` and
`umbrella`, the scope's milestone and epic sub-issue relationship. This
reporter updates an existing collector. A missing collector fails with that
provisioning instruction before any report writes.

Discovery lists both states in the epic's repository and matches the
`Collector scope: milestone N` line when the epic has a milestone; otherwise
`Collector scope: owner/repo#N` (repository identity is case-insensitive).
Open matches take precedence. With no open match, select the most recently
completed closed match. Reopen a completed collector when the proposed body
contains a pending criterion. Otherwise preserve its state. Multiple open
matches refuse publication for track-work to reconcile. A saturated listing is
indeterminate. A collector
must retain its title prefix, scope, labels and milestone (or epic parent URL)
on the fresh read. It cannot be the epic or a tracking issue.

The collector has one reporter-managed criterion per repository with human
follow-ups, grouped under `### owner` headings within `## Acceptance criteria`.
The entry is rewritten in place with the current count and tracking issue
link, including a zero count after all tasks pass. Its hidden `fleet-human`
marker binds a stable repository key and the current task-set digest. Keep
the marker when editing the collector. A tick survives only when the rendered
line is identical apart from the checkbox value. Growth and shrink both make
the existing entry pending, so a task beginning to pass can reopen a completed
collector for the human to confirm the new set.

Existing per-task collector rows, including human ticks, stay in place. Their
tasks are recognized by the original marker or the normalized task text and
trailing `(from <source>)`, including the older `(from owner/repo#N; item: X)`
form. Embedded `(from …)` text is part of the task. Matching removes Markdown
escapes, collapses whitespace, and resolves local `#N` sources against the
collector repository. Repository identities compare case-insensitively.
A missing or repeated `## Acceptance criteria` section refuses publication.
The collector body must use a restricted line format: blank lines, plain prose
outside the section, `##` headings, simple `### owner` headings, and task lines.
Ambiguous syntax, including fences, HTML, indented or tabbed headings, setext
underlines and thematic breaks, refuses with a line number before any write.
Move such content out of the collector or simplify it before retrying; the
reporter does not attempt to interpret arbitrary Markdown boundaries. Appends
preserve consistent LF or CRLF line endings; mixed line endings are refused.
Only the human completes a task. The input producer retains reported human
rows for the run and updates their probe and action to describe repaired
state. The tracking issue still shows passing rows as probe evidence.

The tracker publishes the task details before the collector changes its line
to name that set. While its line is pending publication, the tracker uses
**publication pending** under `### Out of scope`. The reporter switches this
to **Human follow-up (tracked in owner/repo#N)** after it confirms the
collector line. An unchanged, confirmed line allows the tracker to keep its
routed wording. An oversized or failed initial tracking edit leaves that
repository's collector line intact. If a collector edit exceeds the limit,
affected trackers keep their pending routing. A reopen triggers a fresh read
and size check before the collector body edit. A retry uses current issue
bodies and changes only what still needs publication. Missing collectors,
permission failures, ambiguous scope and readback failures are reported.
