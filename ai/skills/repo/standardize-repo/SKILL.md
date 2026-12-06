---
name: standardize-repo
description: >-
  Apply the harmon-init Copier template's conventions (DevOps tooling, CI/CD, lint,
  security, git hooks, Taskfile) to a repo. Use whenever the user wants to "apply
  harmon-init", "scaffold a new repo with my conventions", "set up a new project",
  "adopt the template", "bring this repo up to my standards", "standardize this repo",
  or "audit this repo against my standards / check what's missing". A bare invocation
  starts an inventory-driven fleet run with operator-reviewed plan approval.
  A request that names one repository selects the single-repository form, never
  the bare fleet run. Covers three modes: new-repo, adopt-existing and update,
  plus a read-only audit. Trigger it even if the user doesn't say the word "skill".
allowed-tools: Bash, Read, Write, Edit, Grep, Glob, Task, WebFetch
---

# Standardize Repo (apply harmon-init conventions)

Bring a repo in line with the **harmon-init** Copier template — the shared baseline
of DevOps tooling, CI/CD, linting, secrets scanning, lefthook git hooks, and a
`Taskfile.yml` task runner. harmon-init is the **template** repo of harmon-platform
(siblings: harmon-devkit, harmon-infra); this skill is
how an agent *consumes* that template to scaffold new repos or standardize existing
ones. harmon-init is NOT an application — it is used via
[Copier](https://copier.readthedocs.io/en/stable/), so the heavy lifting is
`copier copy` / `copier update`, not hand-copying files.

## Credential boundary

Keep secret and credential-store writes human-only. Use read-only checks to confirm
that a credential is configured without revealing its value. If CI is blocked by a
missing credential, report the exact maintainer action; never create, rotate, delete,
or widen access to credentials, or weaken a workflow merely to make CI green.

## Preconditions

Verify these before doing anything; stop and tell the user if one is unmet.

- **copier** installed — `copier --version` (needs `>= 9.4.0`, per `_min_copier_version`).
- **harmon-init** cloned locally at `~/git/harmon-init` — required by **every**
  mode. If missing:
  `git clone https://github.com/evanharmon1/harmon-init ~/git/harmon-init`.
  The one exemption is narrow: audit mode's guarded drift helper
  (`assets/diff-template.sh`) snapshots the canonical remote itself and needs no
  checkout. The rest of audit mode — the catalog comparison, which is the bulk of
  the work — reads the checkout directly as `$TEMPLATE`, and it is the *only*
  source of truth for a never-templated repo, where the drift helper cannot run
  at all.
- **task** (go-task) on PATH — `task --version` — for the verification gate.
- **yq** on PATH — reads and freezes the `.copier-answers.yml` lineage tuple.
- **gh** authenticated (`gh auth status`) — `gh api` requires a credential even on
  public repositories, so this is needed for:
  - the GitHub side-effect steps (remote create, release init);
  - **update mode's legacy-baseline branch**, taken whenever the recorded
    `_commit` is tag-valued — it reads the GitHub release record;
  - the **Code Security capability check** before selecting CodeQL on a
    private/internal repo (`mode-update.md` §3, `mode-audit.md` drift class G) —
    this one applies regardless of lineage, including full-hash baselines.

  Plain local scaffolding does not need it, and neither does **audit mode's**
  legacy-baseline recovery — that path is `git`-only (`assets/diff-template.sh`
  resolves via `git ls-remote`, never `gh api`).

## Fleet decisions and lane briefs

Before dispatching any lane, the parent asks this fixed set once, in order.
Defaults are proposals to present for approval, never inferred consent. Keys
refer to the versioned start-of-run payloads under `releases.<release>` in the
existing v1 decisions file; per-repository answers have repository scope.

| Order | Question | Default | Decisions key | Later stop removed |
| --- | --- | --- | --- | --- |
| 1 | Target harmon-init release? | Latest published harmon-init tag, resolved and remote-verified by the parent | `target_release` | Repeated release selection in lanes |
| 2 | Fleet, one wave, or one repository? | Fleet from the supplied inventory | `scope` | Per-lane target/wave selection |
| 3 | Per-repo Copier answer changes? | Carry recorded answers forward; present the release's new questions/defaults for each repo | `copier_answers` (repository scope) | Repeated answer collection and confirmation in lanes |
| 4 | Which agent-apply reconcile classes may run? | None (`[]`); probes still run | `reconcile_classes` | Repeated requests for configuration-write approval |
| 5 | Disposition of open skills-sync PRs for the whole run? | `merge-first`; alternative `absorb` | `skills_sync` | Each lane asking whether its sync PR goes first or is superseded |
| 6 | Approve parent-owned creation of missing labels before draft PRs for this release? | `withheld` | `label_provisioning` | Pre-draft stop for additive label provisioning approval |
| 7 | Accept legacy baselines? | No (`false`) | `legacy_baseline` | Repeated legacy-baseline acceptance questions |
| 8 | Approve guarded rollback? | No (`false`) | `guarded_rollback` | Repeated rollback permission questions |
| 9 | Model rulings for lanes? | No overrides (`{}`); use resolved execution policy | `model_rulings` | Per-lane model-choice questions |
| 10 | Additional review exclusions? | None (`[]`); existing review invariants still apply | `review_exclusions` | Per-lane exclusion requests |

A negative approval is a ruling to withhold that action, not a missing answer.
No answer permits merging, credential writes, self-confirmation, bypassing a
gate, or choosing how a branch reviews itself. Missing rulings stop the lane
with the exact key it needs in its question file; the lane never asks the human.
Only the parent obtains an answer, records it once, and supplies an updated
pinned snapshot. See the reference for render/record/require commands and the
parent's batch Copier presentation. Recording a `copier_answers` delta alone
does not satisfy the content-bound Copier confirmation gate.

For a fleet dispatch, read [the fleet decisions contract](references/fleet-decisions.md)
and render `assets/fleet-lane-brief.md` alongside the current orchestrate brief.
The parent supplies a versioned `fleet/decisions.yaml` from the configurable fleet
home, pinned by commit and digest. Validate it with `assets/fleet-decisions.py`
against `assets/fleet-decisions.schema.json`, including every required entry ID
for the selected release and repository. Lanes cite those IDs beside actions;
missing or conflicting rulings stop the affected action with the exact key in
the lane question file, never an interactive prompt. The parent records answers,
confirms Copier answers and runs GitHub-side configuration writes; lanes probe
and report. Brief release-approved security surfaces up front, and give each CI
job only the setup its own tasks need. The fictional example is a format aid,
not approval. The fleet-run routing composes this contract; explicit
single-repository modes below remain available.

### Fleet container preflight

Before creating the epic, check the orchestrator workspace's own running container.
Run its `.devcontainer/scripts/check-image-staleness.sh` with both the baked
config directory and checkout config directory present and readable; the script
is warn-only and exits zero even when it cannot compare. Treat missing inputs,
any stale or indeterminate output, or a failed invocation as a stop. Check each
installed tool against the selected release's actual tool floors, including its
container pins; a missing, unparseable or below-floor version also stops the run.
If either check cannot pass, report the workspace's rebuild command and stop
before creating the epic or dispatching lanes. A fleet run never rebuilds a
container; the maintainer runs the queued command after the wave's merges.

### Fleet reports

Read [the report input and marker contract](references/fleet-report.md). The parent
projects the run record and probe results into `run-report.json`, with optional
reconcile (including `assets/renovate-health.sh` alongside
`assets/reconcile-probe.sh`) and devcontainer arrays; absent probes render `not run`. Use
`assets/devcontainer-probe.sh --repo OWNER/NAME --checkout PATH --head FULL_SHA
--base DEFAULT_BRANCH` to obtain the per-repository rows; add `--merged-head
FULL_SHA` after merge. The image row reports the devcontainer-build workflow-run
conclusion for that head; push is unknown because it is not observable without
the packages scope. Project the decisions file's workspaces and their rebuild
commands into the report's wave-ordered rebuild queue. Seed the marked
regions when creating the epic/tracking issues through track-work. Provision the
epic's `(HUMAN):` collector lazily through track-work before publishing human gaps.

At **each lane transition**, the lane returns its current report row to the parent.
The parent updates the complete snapshot and, from this skill directory, runs:

```sh
python3 assets/fleet-report.py write --input /path/to/run-report.json
```

For reconcile writes, the parent uses `assets/reconcile-apply.sh` with its
run identity, trusted default-branch checkouts and release decisions as described
in [Parent reconcile writes](references/fleet-report.md#parent-reconcile-writes).
The helper runs approved catalog tasks serially, re-probes each affected item,
updates each eligible repository's standing status issue and publishes the
result through `assets/fleet-report.py`. Lanes never invoke the writer.

The parent runs that same reporting command **after its reconcile writes and re-probes**,
including post-merge metadata and image results. Serialize publication for the
run; lanes return evidence rather than editing the shared epic. Preview with
`python3 assets/fleet-report.py render --input /path/to/run-report.json`. Render
reads live issue bodies from GitHub and writes nothing; it needs GitHub read access.
An unchanged report makes no edit; missing markers or a failed write stop the
affected publication. Human follow-ups have source lines on tracking issues, and
the epic's collector keeps one reporter-managed line per repository for
follow-ups not covered by existing per-task rows (which stay in place), grouped
by owner and rewritten in place with the uncovered count and tracking-issue link
(a tick survives only when the rendered line is otherwise identical); the
reporter never ticks items.

## Mode routing

Bare `/standardize-repo` starts a fleet run through
[the fleet-run procedure](references/fleet-run.md): read the configured fleet
home's inventory, collect the existing questions once, and present the plan.
The approval digest must come from the user's reply after they have seen that
plan; the agent never supplies it from its own plan output. Use that reply's
`--approve-plan` digest to publish the epic and tracking sub-issues. The tool
prints advisory classification steps, including vendored read-only scans and
supervised commands where the checkout provides them, plus an informational
explicit issue list with `dispatch_ready: false`; classification is completed
and verified by the operator's supervised steps, not by the builder. The parent
uses those approved tracking issues with `/orchestrate` under its
`standardize-repo` profile after those steps. Resolve the fleet home from
operator configuration; if absent, ask for its checkout and repository.
No operational inventory is bundled with this skill.

A request that names one repository (including a trigger phrase such as
“standardize this repo” with a target) routes to the single-repository form,
never to the bare fleet run.

Explicit `/standardize-repo <repo-or-path> <new-repo|adopt-existing|update>`
selects one repository and the named mode below.
`/standardize-repo <repo-or-path> audit` (or `audit <repo-or-path>`) requests
only that repository's audit. Ambiguous explicit arguments ask for clarification;
they never imply permission for fleet writes.

For explicit single-repository invocations, follow the matching reference below.
For **update** mode,
read the short [update runbook](references/mode-update.md) first. Read each
linked step reference only when reaching that step or its recovery case; keep
the same shell and guarded state across steps. The runbook orders the gates;
the linked procedures preserve their full rules and commands. Update mode's
guarded procedure runs as `assets/guarded-update.sh` (`prepare`, `discover`,
`rehearse`, `present`, `apply --pretend`, `apply`, `reconcile` and `promote`,
with `rollback` for recovery only);
sourcing its `load` restores the frozen values the later steps use. Other modes
follow their matching reference file end to end.

| Situation | Mode | Reference |
| --- | --- | --- |
| Target dir is empty / does not exist yet (new project) | **new-repo** | `references/mode-new-repo.md` |
| Target is an existing repo **with git history** (retrofit) | **adopt-existing** | `references/mode-adopt-existing.md` |
| Repo already generated from harmon-init (**v3+**, has `.copier-answers.yml`) and user wants the **latest template changes** ("update", "keep in sync", "pull latest harmon-init") | **update** | `references/mode-update.md` |
| User says "audit" / "check" / "what's missing" / "bring up to standard" / drift report | **audit** | `references/mode-audit.md` |

If it is ambiguous (e.g. a non-empty dir that is not a git repo), ask the user which
mode they want rather than guessing — `copier copy` vs `copier update` behave very
differently.

## Cardinal copier rules (read before running any copier command)

These are load-bearing. Full rationale and edge cases in `references/copier-gotchas.md`.

- **Report skills pin lag at single-repo update handoff** using the shared
  `task skills:status` source, with one informational line and a separate
  follow-up offer when behind; see `references/mode-update-handoff.md` §5.
  Unknown reads stay unknown, and the update does not silently advance the pin.
- **Run the skills-sync preflight in each fleet lane** using `assets/skills-sync-preflight.sh`; report its JSON and pin-lag row for the tracking issue and follow the run-wide ruling in `assets/fleet-lane-brief.md`.
- **Check the target release minimum skills pin before Copier** in update and
  adopt-existing modes; follow their preflight for below-minimum and unknown results.

- **Production scaffolds use the canonical GitHub URL at a remote-verified
  release ref.** Select `HARMON_INIT_REF`, verify that exact tag against
  `origin`, peel it once to `HARMON_INIT_COMMIT`, and pass that immutable commit
  to Copier using the guarded commands in the applicable mode reference. **Then
  freeze the tuple: `--vcs-ref` does not survive into the answers file.** Copier
  derives `_commit` from `git describe --tags --always`, so a released tag lands
  in `.copier-answers.yml` instead of the peeled hash — discarding the immutable
  evidence the guard just established. Every mode that renders must promote
  `_src_path`/`_commit` to the canonical URL and `HARMON_INIT_COMMIT` afterward.
  Update
  mode must also resolve the recorded `_commit` once, require maintainer-approved
  recovery when legacy tag-only lineage lacks immutable evidence, and run every
  trusted render from a read-only offline clone through process-scoped Git URL
  rewrites.
  Prove the target descends from the resolved baseline before rendering. This
  records durable lineage that another machine can resolve without allowing a
  retag between validation and trusted template execution. A local-path
  `--vcs-ref=HEAD` render is only for a disposable
  preview/test of unreleased template work. Copier may represent dirty local work
  with a throwaway commit that does not exist on GitHub; never promote that render
  by rewriting only `_src_path`. The recorded `_src_path` and `_commit` are one
  lineage tuple: before changing a local path to the canonical URL, prove the
  recorded commit is reachable from that remote, or re-render/re-adopt from a
  released remote ref. An update must reject a non-canonical recorded source and
  pass the immutable commit derived from the remote-verified `HARMON_INIT_REF`
  so preview and apply cannot select different releases. See
  `copier-gotchas.md` gotchas 1 and 8.
- **Side-effectful answers default to `no`** in `copier.yml` (`github_remote_create`,
  `github_release_init`, `bunch_add`, `obsidian_project_add`, `run_task_install`).
  Leave them off unless the user explicitly asks; only flip them on with confirmation.
- **Run non-interactively** with `--data key=value` for known answers and
  `--defaults` for the rest, so runs are reproducible and CI-safe. Use `--trust`
  (the template has `_tasks`). Example shape:

  ```bash
  copier copy https://github.com/evanharmon1/harmon-init.git ./new-project \
    --vcs-ref="$HARMON_INIT_COMMIT" --trust \
    --data project_name="My Project" --data project_type=general --defaults
  ```

  This is only the command shape; run the release-tag validation and derive
  `HARMON_INIT_COMMIT` in `references/mode-new-repo.md` before executing it.

- **Confirm the resolved answers before any `--trust` run.** `--trust` executes
  the template's `_tasks`, so every non-interactive mode (update,
  adopt-existing, new-repo) first prints the complete resolved question →
  answer set with `assets/confirm-answers.sh` — `CHANGED` against the recorded
  `.copier-answers.yml`, `NEW` where nothing is recorded, `SENSITIVE` where the
  answer grants trust, names a principal, or fires a side effect — waits for
  explicit human approval, records it with `--confirm`, and gates the trusted
  run on `--check`. When the state directory has a prior confirmation marker,
  the output leads with whether the active questions, their choices, and the
  data file are unchanged, naming the earlier template commit; the full table
  still follows. The asset never runs copier. In the interactive new-repo
  form copier's own prompts are that checkpoint. The trusted run the human
  approves at the prompt depends on the mode. In update mode it is
  `guarded-update.sh apply` (after `apply --pretend`): the asset starts Copier
  itself and runs the template's `_tasks`, `guarded-update.sh present` prints
  the table, `present --confirm` records the approval, and `apply` runs
  `--check` immediately before each Copier run. In adopt-existing and new-repo
  it is `guarded-update.sh copy`. Claude Code auto-mode's classifier may deny that
  run outright (it also denies the `--skip-tasks` discovery renders): this
  checkpoint is where the user settles that, preferably by approving the
  single run at the prompt. An allowlist such as `Bash(assets/guarded-update.sh copy:*)`, or one
  covering `guarded-update.sh apply`, is a standing grant that authorizes
  every later trusted run. **Agents never self-grant permissions**, and a
  parallel worker prints the set, stops, and returns it to the parent/human
  instead of confirming. Questions whose default is a Jinja expression
  (`code_owner`, `claude_authorized_members`) show as `UNRESOLVED` — the gate
  never renders — and a sensitive one must be stated explicitly before
  `--confirm` accepts.

- **Validate after every apply.** Re-running `copier` or changing answers can churn
  files — confirm the result with the verification step below before committing.
- **Optimize for regular rolling updates, not every historical migration path.**
  harmon-init-managed repositories are expected to stay near the current release.
  Review new answers against the target repository and pass the decisions
  explicitly. Do not add or expect permanent version-pair migrations for unusual
  gaps or customizations; reconcile those case by case in the downstream PR.

The asked questions live in `~/git/harmon-init/copier.yml` (e.g. `project_name`,
`project_slug`, `project_description`, `github_org`, `project_type`
[general / web-astro / web-app / iac / docs], `snyk_scan_schedule`
[off / weekly / daily], `include_terraform`, `include_ansible`, `ci_runner`,
`license`, `use_codeql`, `codeql_languages`, `use_release_please`, `devcontainer`,
`use_codex_review`, `use_codex_cloud_review`, `use_coderabbit`, `git_init`).
Read that file to
confirm names/choices/defaults before scaffolding — do not invent answers.

## Standards catalog

The authoritative, itemized list of what "standardized" means — every tool, config
file, Taskfile target, hook, and CI workflow the template provides, and how to check
each — is **`references/standards-catalog.md`**. The audit mode and any manual
retrofit work off that catalog. Treat the generated template output (and that
catalog) as the source of truth, not memory.

## Vendored skills

After **every** template apply or update — in new-repo, adopt-existing, update, or
audit remediation — complete this step before the repository gate. Follow the
**"Vendor shared agent skills"** item in harmon-init's `docs/CHECKLIST.md` for the
setup context; do not replace it with hand-copied skills, agents, or consumer-side
helpers. For state classification use the existing `task skills:status` command;
for vendoring and its checks use `task sync:skills`, `task verify:skills`, and
`task verify:skills:offline`. Do not add a second classifier. For the informational
lag report, use the bundled `assets/skills-sync-preflight.sh --lag-only` adapter,
which reads `task skills:status` without propagating its state exit codes.

**If `.skills-sync.yaml` is absent** — the repo opted out of skills sync (e.g.
`use_skills_sync=false`, as general and IaC scaffolds and skills-source repos
may) — there is nothing to vendor: record `Vendored skills: not configured` in
the summary and skip the rest of this step.

Otherwise read `.skills-sync.yaml` and run `task skills:status`. Select the action
below from its `state`, `pinned`, `vendored`, and `latest` fields. The underlying
status command returns nonzero for `never-vendored`, `pin-moved`, and
`upstream-newer`; these are state results. An error without a state result is
indeterminate: report it and stop this step.

1. **Never vendored.** `task skills:status` reports `never-vendored`. **Ask for an
   explicit yes before doing anything.** Explain that vendoring makes the skills
   drift check live and enforcing: locally via `task ci`, and in CI in the job selected by the
   [template CI gate placement
   rule](references/standards-catalog.md#template-ci-gate-placement), which the
   consent message must name. If that job does not already run `verify:skills`,
   say that you will graft `task verify:skills` into it. Derive the rest of the
   consent message from the manifest's requested `categories`: only when
   `universal` is requested, explain that the vendored stage skills become the Dev Loop procedure under `AGENTS.md`. For other
   categories, name only the requested skills and do not claim that Dev Loop
   stage skills will be installed. Only after an explicit yes, run:

   ```bash
   task sync:skills
   task verify:skills
   task verify:skills:offline
   ```

   If the selected job does not already run `verify:skills`, graft a
   `run: task verify:skills` step into that CI job.

   Commit the materialized result in the same standardize PR as
   `chore(skills): vendor harmon-devkit REF (CATEGORIES)`.

2. **Pin moved.** `task skills:status` reports `pin-moved` (normally a Renovate
   pin bump).
   Do not change the pin again; materialize the existing requested pin and run:

   ```bash
   task sync:skills
   task verify:skills
   task verify:skills:offline
   ```

   Commit that refresh in the same standardize PR as
   `chore(skills): refresh harmon-devkit OLD to NEW`.

3. **In sync.** `task skills:status` reports `in-sync` or `upstream-newer`.
   Matching refs alone do not prove that the managed files match the pin. Run:

   ```bash
   task verify:skills
   task verify:skills:offline
   ```

   Only report in sync after both checks succeed. If either fails, report the
   failure and remediate the drift before repeating both checks; a network
   failure is indeterminate, never evidence of in-sync bytes.

   Read the source repository explicitly with
   `yq -r '.source.repo' .skills-sync.yaml` and include it in the report. Use the
   `latest` field from `task skills:status` for release availability; if it is
   `unknown`, report that the latest release could not be assessed. From the
   target repository, run the guarded adapter (resolve `assets/` from this
   skill's installed directory), also used by the update handoff in §5:

   ```bash
   assets/skills-sync-preflight.sh --lag-only
   ```

   Use its `pin`, `latest`, and `pin_lag` fields to report a newer release when
   `pin_lag` is `behind <tag>`; an unknown or failed read never establishes that
   the pin is current. For a single-repo **update**, follow
   `references/mode-update-handoff.md` §5: report one pin-lag line and offer a
   separate bump/sync follow-up or the next scheduled sync PR. Keep the pin
   unchanged in the update PR except for its required below-minimum bump. For
   other modes, when the state is `upstream-newer`, report the newer release and
   offer to bump the pin, sync, and commit the refresh with explicit consent.
   Default to **no**: Renovate owns the bump, and a version pin must never move
   silently.

Vendored skills and agents produced by this step **ride in the standardize PR**.
They are part of its deliverable, not scratch output to discard or split into a
separate PR. In the final summary, state `Vendored skills: <never vendored | pin
moved | in sync> — <what you did>`.

## Verification

Complete the **Vendored skills** step above before running the repository gate.

After applying any mode, run the bundled check:

```bash
assets/verify-applied.sh <target-repo-dir>
```

It confirms the expected files/tooling landed and then runs the repo's own gate
(`task verify` = the repo's fast check/build/validate/guard set; `task check` for lint only;
`task install:hooks` to wire lefthook). Report what passed and surface any gaps
against `references/standards-catalog.md`. Never bypass hooks (`--no-verify` is
prohibited); commit on a feature branch — no direct commits to `main`.

**Gate the staged rollout against the target policy.** Before publication, read
the generated target's `AGENTS.md`. Use the draft-workbench lifecycle only when
that authoritative file defines draft publication and ready-for-review as the
human handoff. If it still defines an ordinary PR or stop-at-green handoff, the
selected harmon-init release predates this lifecycle. Do not let a newer
vendored `integrate` (or `shepherd`, in a target that has not yet migrated)
override it: select a compatible harmon-init release, or
follow the target policy and report that lifecycle adoption remains blocked.
When `.coderabbit.yaml` is present, also require
`reviews.auto_review.drafts: true` before relying on CodeRabbit as a gate; an
older generated `false` value is the same upgrade blocker, not permission to
promote early.

On a compatible target, open a draft PR. When the target has a vendored
`integrate` (or `shepherd`, in a target that has not yet migrated) skill,
follow that procedure through its complete
draft-time checks/review gate and final promotion.

If the target has no vendored `integrate`/`shepherd` skill, use this fallback instead: keep the PR
draft while work is active; after each push, bounded-poll every required check
to a terminal result and inspect reviews, top-level comments, and every inline
thread. Settle every finding and deferred PR-body checkbox, run the target's
full local gate on the exact clean commit before each fix push, and repeat until
the unchanged head is clean. Use the shepherd-round cap in the target's policy,
or four rounds when it states none: one fix push or one no-change adjudication
cycle is a round. Stop early when the sole blocker survives two consecutive
rounds unchanged, or immediately for a permission, secret, external-service, or
maintainer-decision blocker; every non-success stop remains draft.

Before promotion, establish that every required workflow and review app runs on
drafts or was explicitly dispatched and settled on the exact head. Treat
automation available only through `pull_request.ready_for_review` as a
configuration blocker: ready can notify human reviewers immediately and is not
a reversible automation probe. Freeze one final snapshot of the head, draft
state, checks, reviews, mergeability, deferred findings, and unanswered threads.
For the content half of that snapshot, use the `integrate` skill's readiness-gate
script (`integrate/assets/readiness-gate.sh`, per `integrate/SKILL.md` §6 — or
the equivalent `shepherd/assets/readiness-gate.sh` per `shepherd/SKILL.md` §6
in a target that has not yet migrated —
`check` prints the fingerprint on a pass, `fingerprint` recomputes it after
promotion) whenever that skill
is installed alongside this one — one implementation, not a re-derivation. When it is
not (this fallback exists precisely for targets without a vendored
`integrate`/`shepherd` skill,
and this skill can be installed without it), construct the fingerprint to the
same contract, which is stated here in full because the file may be absent:
fetch each component (PR title/body, reviews, top-level comments, inline
comments, GraphQL thread resolution) into a checked capture and abort on any
non-zero exit — never pipe unchecked `gh` calls into a hash, which turns a
failed fetch into a stable hash of the components that survived; pipe
`--slurp` output to a standalone `jq` (`gh api` refuses `--slurp` with
`--jq`, and `--slurp` is what makes `--paginate` page-safe); hash
content-bearing fields only (IDs, authors, bodies, comment `updated_at`,
review states and `submitted_at`, thread `isResolved`), in stable order
(`sort_by(.id)`), excluding the PR's own `updated_at` and the draft flag,
which promotion itself mutates. A locally constructed fingerprint is only
ever compared against itself within this session — pre-promotion against
post-promotion — so satisfying the contract, not byte-identity with the
integrate skill's own recipe's hash, is what correctness requires. A failed component
means the fingerprint is unknown, and unknown cannot promote: the PR stays
draft.
Promote that head with `gh pr ready`, confirm it is still the same open head and
is no longer draft, then stop. Reconcile the remote state even if promotion or
confirmation fails; if an open PR is ready on an unverified head, run
`gh pr ready --undo` and confirm it is draft before resuming or stopping. Never
merge, and never report the human handoff from a failed or indeterminate gate.

At both stages, watch every required check to a terminal green result and inspect
every review thread.
Apply feedback you agree with and reply with a concrete repository-specific
rationale when you disagree. Never merge; promote only the unchanged clean draft.
Report the human handoff only after the final ready promotion is confirmed.
