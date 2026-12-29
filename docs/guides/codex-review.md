# Second-model review (Codex, CodeRabbit, Copilot)

A second AI model reviews changes in this repo: manual review/challenge tasks,
plus an optional automatic Claude Code → Codex stop-gate. Those tasks are local
and advisory: nothing runs in CI, no PR check depends on them, and `verify`/`ci`
never invoke them. Repositories can separately opt into a required current-head
result from a **cloud** reviewer during PR integration. Findings are hypotheses
for the primary agent to adjudicate — the protocol and the loop caps live in
AGENTS.md ("Second-Model Review").

The filename stays `codex-review.md`: AGENTS.md links it by that path and
AGENTS.md is template-owned, so renaming the guide here would break the link
without fixing anything.

Never commit secret-shaped fixture strings: build them at runtime in throwaway
repositories, or mark an intentional fixture line with `# gitleaks:allow`.
Round-push scans only the pinned merge-base-to-head commit range plus the working
tree; `task security:secrets` and CI retain the full-history scan, including other
branches in the shared Git directory.

## Which reviewer runs — the finder catalog

A **finder** is one registered review product. `agent-registry.json`'s
`finders[]` is the catalog, and `.devflow.toml`'s `[stage.<stage>].finders` is
which of them a stage actually runs (all-of: every listed finder runs in the
same logical round, and the round spends one unit of the stage's cap however
many finders it names).

| Finder | Surface | Stage | Needs |
|---|---|---|---|
| `codex-adversarial` | local CLI (`task challenge`) | challenge | Codex CLI, authenticated |
| `codex-verification` | local CLI (`task review`) | review | Codex CLI, authenticated |
| `codex-cloud` | PR review | integration | Codex connected to the repo through ChatGPT |
| `coderabbit-adversarial` | local CLI (`task challenge:coderabbit`) | challenge‡ | CodeRabbit CLI, authenticated |
| `coderabbit-verification` | local CLI (`task review:coderabbit`) | review‡ | CodeRabbit CLI, authenticated |
| `coderabbit-cloud` | PR review | integration† | the CodeRabbit GitHub app installed on the repo |
| `copilot-adversarial` | local CLI (`task challenge:copilot`) | challenge | GitHub Copilot CLI, authenticated |
| `copilot-verification` | local CLI (`task review:copilot`) | review | GitHub Copilot CLI, authenticated |
| `copilot-cloud` | PR review | integration† | GitHub Copilot code review enabled for the repo |

† **Driven per-finder (#804).** The integration stage drives one cloud-review
cycle per configured PR-side finder — `codex-cloud`, `coderabbit-cloud`, and
`copilot-cloud` — through the same checker (`check-codex-cloud-review.sh
--finder SLUG`), trigger broker (`gh-write-broker.sh trigger --finder SLUG` or
`request-review --finder SLUG`), and readiness gate (per-finder exit_code 0
condition). For Codex, the integrator reserves and re-reads the PR in one Bash
call, then calls `<project-dir>/<skills-dir>/integrate/assets/gh-write-broker.sh
trigger --repo <owner/repo> --pr <n>` as one literal command. The broker
requires a matching reserved cycle, re-reads the open draft PR and reserved
head, posts, and attaches; callers do not attach again. It prints a bare
integer id. On exit 3, report the existing trigger's id; a re-run adopts it
only while the reservation and PR state still match. `<project-dir>` is
Claude Code's
`CLAUDE_PROJECT_DIR`; `<skills-dir>` is the skills sync install location. The
hook approves only the unresolved `<project-dir>/.claude/skills/integrate/assets/gh-write-broker.sh`
path; other locations or a symlink at `.claude/skills` still work but prompt.
Each finder's trusted actor, trigger mechanism, surfaces, and verdict mode
are resolved from the merge-base copy of `agent-registry.json` via `trusted-registry.sh` — never from the branch under review.

**Codex is the shipped default and the only finder anything here assumes.**
Nothing installs a CodeRabbit or Copilot CLI, nothing enables either app, and
no default configuration names them — so the shipped defaults add no account,
no trial and no paid dependency. Enabling one is a maintainer decision with a
cost attached: CodeRabbit is a paid product beyond its free tier, and Copilot
code review needs a Copilot subscription that covers the repository.

‡ **Bound to the scope by what it is given.** CodeRabbit's CLI decides itself what
it compares, so the runner hands it a scratch repository of two commits: the
scope's base tree and its result tree. Its answer counts only when the review
finished, compared with that base and names exactly the scope's files; anything
else, a rate limit included, is a refusal with nothing on stdout. The limits:
the file list is the vendor's word, so a clean pass is weak evidence. Both
finders run the identical review, so the second is another sample and not an
adversarial view. There is no envelope mode, so the role agent builds the pass,
and the standardize profile is refused. A scope that changes a CodeRabbit
configuration file is refused, and so is a configuration with `path_filters`:
the tool names a filtered file as reviewed.
A version that a later change in the same scope replaced is named and not
reviewed. Every pass spends the free allowance of reviews per hour, whatever the
plan, because the scratch repository has no remote. `~/.coderabbit` is read-only
under bubblewrap, so a sign-in may have to be renewed outside.

**Enabling one is two steps, and both are yours.**

1. *Provision the tool.* For a local-CLI finder, install and authenticate its
   binary — `coderabbit` for CodeRabbit, `copilot` for the GitHub Copilot CLI.
   `ai/skills/universal/dev-flow-support/assets/finder-review.sh` exits nonzero when the binary is absent
   rather than exiting 0, because a skipped finder that exits 0 reads as the
   clean pass a capped stage exits on. For a PR-side finder, install the app
   on the repository (the CodeRabbit GitHub app; Copilot code review through
   the repository's Copilot settings).
2. *Name it in `.devflow.toml`.* Add the slug to the stage you want it on:

   ```toml
   [stage.review]
   finders = ["codex-verification", "copilot-verification"]

   [stage.integration]
   finders = ["codex-cloud", "coderabbit-cloud"]
   ```

   A stage may not name a finder outside its registry-declared affinity: a
   `pr-cloud` finder on `challenge` or `review` is refused at resolution time,
   because those stages run before a PR exists.

**Per-run selection.** A maintainer can add a finder for one run without
editing the config, and the resolver will not let a request take one away:

```bash
node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy .devflow.toml \
  --registry agent-registry.json \
  --add-finder review:copilot-verification --json
```

> **Prerequisite: a schema_version 2 `.devflow.toml`.** `devflow-policy.mjs
> resolve` reads the v2 operating policy only, and **this repository's
> `.devflow.toml` is still legacy-shaped**, so the command above exits non-zero
> here with a migration message rather than resolving anything. Adding the
> `[stage.*]` snippet above is *not* that migration — a v2 policy also needs
> `[rounds.*]`, `[breadth.*]`, `[gates]`, `[convergence]`, `[role.*]` and
> `[strategy.*]`, and the template is harmon-init's
> ([harmon-init#1081](https://github.com/evanharmon1/harmon-init/issues/1081),
> tracked here as
> [#711](https://github.com/evanharmon1/harmon-devkit/issues/711)). Until that
> lands, per-run selection is available to repositories already on v2; on a
> legacy policy, run a second finder directly with its own task target
> (`task challenge:copilot` / `task review:copilot`), which needs no policy
> resolution at all.

The effective set is the union of the configured finders and the requested
ones, `--select-finder` included: a selection narrower than the config keeps
the omitted finders and says so. Disclose the effective set in the PR body
beside the rigor line, so a later round can see which reviewers the change was
actually reviewed by.

**Recommended combinations.** One finder per stage is the right default, and
Codex is the one this repo has evidence for. Reach for a second when the extra
round is cheaper than the defect it might catch:

- *Ordinary change* — Codex alone, on all three stages. Two reviewers on a
  small change mostly produces two versions of the same finding to adjudicate.
- *Security, migrations, data paths* — Codex plus Copilot on `review`. They
  disagree usefully: Codex attacks the design, Copilot is stronger on
  line-level correctness and test gaps, and the round still costs one cap
  unit.
- *The PR-side pairings* — Codex plus CodeRabbit or Copilot on `integration`.
  Each finder runs its own cycle against the current head; a clean verdict
  requires every configured finder to reach exit_code 0.
- *Never* more than one finder from the same family on one stage: the registry
  refuses two finders sharing one actor identity, and two passes from the same
  product mostly repeat each other.

**How each finder's severity reaches the P0-P3 scale.** The scale is this
repo’s (`scripts/lib/review-instructions/severity.txt` and its byte-identical copy in `dev-flow-support/assets/lib/review-instructions/`), never the vendor’s.
A local-CLI finder driven with our own prompt answers in it directly. A
PR-side finder answers in its own vendor vocabulary, and its registry
`severity_map` maps that onto ours — for CodeRabbit: `⚠️ Potential issue` → P1,
`🛠️ Refactor suggestion` → P2, `🧹 Nitpick` → P3, anything unrecognized → P2,
because AGENTS.md adjudicates an unlabelled finding as at least a P2. Copilot
code review states no severity at all, so every finding of its enters
adjudication at P2. **Every one of those is a hypothesis**: the adjudicated
priority is the verdict, whichever finder produced it.

`ai/skills/universal/review/assets/normalize-finder-findings.mjs` applies the map to a **cloud** finder's
output — a GitHub review, its inline comments, and the top-level comments bound
by their `Reviewed commit:` line — decoding it into the shared finding core so
that adjudication, the exit computation and the record renderer never learn
which product produced a finding.
`ai/skills/universal/review/assets/test-finder-normalization.sh` holds a conformance fixture per
registered cloud finder, and asserts those three consumers name no finder slug.

A **local-CLI** finder's free text is deliberately not decoded there. Reading
it is the dispatched role's job — `/review`'s contract says the registry
invocation "is the role's evidence source, not itself a result envelope", and
the role applies the same `severity_map`. That is a boundary, not a gap, and
it is drawn from experience: an earlier revision parsed the text and could not
converge. Loosening the rule turned narration into findings; tightening it
dropped real ones. The same conclusion is recorded at length above
`verdict_class` in `check-codex-cloud-review.sh` — free text "is not a channel
that can be parsed reliably".

**What is not verified here.** No CodeRabbit or Copilot account is configured
in this repository, so their cloud contracts — the exact trigger, the exact
terminal-result shape — are implemented against the vendors' documented
behaviour and tested against fixtures, not against a live account. The
registry's `terminal_signals` is where those assumptions live, deliberately, so
correcting one is a config edit rather than a code change. Greptile is the
worked example: a clean run answers with one top-level summary comment and no
review, so its profile lists the `comment` surface under the `commit-link` head
binding, with `metadata_line` naming the summary's marker line and
`carrier_sentence` the `Last reviewed commit:` text its commit link follows.
That comment completes the cycle only when the only commit-page link after its
one carrier line is this repository's commit page for the cycle's head and it was created or
last edited after the trigger; any other link in the body binds nothing. Every classification
path fails **closed**: a body the checker cannot classify is indeterminate and
blocks promotion rather than passing it.

## Setup

1. **Install the Codex CLI**: `brew install --cask codex` (macOS) or
   `npm install -g @openai/codex` (anywhere Node ≥ 18 runs).
2. **Authenticate**: `codex login` (browser OAuth against a ChatGPT account —
   the free tier has tight usage limits) or
   `printenv OPENAI_API_KEY | codex login --with-api-key` (billed API usage).
   Confirm with `codex login status`.
3. **Trust the repo in Codex** when prompted on first run. The committed
   `.codex/config.toml` raises the project-instruction budget to 128 KiB. Review
   tasks (`task challenge` / `task review`) run Codex at the model and effort
   the policy resolves for its finder (see "Which finders run, and at which
   model and effort" below); `scripts/codex-review.sh` on its own takes them from
   `--policy <projection.json>`, and falls back to `gpt-6.2-sol` at high
   reasoning only where neither a flag nor a projection names one. Explicit
   `--model <model>` and `--reasoning <level>` arguments always win.
   The requested effort is checked against Codex's startup banner after every
   run. Administrator-managed config can override `--config`; the request
   alone does not prove what ran. The runner emits a stderr record naming
   `requested`, `effective`, `source` and `matched`. A missing or conflicting
   readout records `effective=unknown`, `source=unknown`, `matched=false`.
   Mismatched or unknown effort warns by default and preserves the CLI exit
   status. Opt into a strict check with `--require-effort` before the target:

   ```sh
   task challenge -- --reasoning high --require-effort --base main
   ```

   Strict mode exits 1 on mismatched or unknown effort when Codex otherwise
   succeeds; a failed CLI retains its original non-zero status. It publishes
   no envelope pass on a strict refusal. Successful envelope runs also publish
   `<record-dir>/finder-effort/<pass-stem>.json` with the four fields above,
   independently of the envelope schema. Metadata is outside `passes/` and
   `adjudications/`, so pass readers cannot mistake it for another result.
   Only the invocation that publishes the immutable pass publishes its
   metadata; a late retry loser cannot overwrite either artifact. Metadata is
   advisory: if its link fails, a loud stderr warning names the metadata path,
   and the published pass, stdout path and successful exit are retained. Failed runs
   retain the stderr record and publish no effort sidecar. No user or managed
   Codex config is modified by the guard.

4. **For the automatic stop-gate only — the Claude Code codex plugin.** This
   repo's `.claude/settings.json` declares the `openai-codex` marketplace and
   enables `codex@openai-codex`, so Claude Code installs/offers the plugin
   when you trust the folder. Manual install, inside Claude Code:

   ```text
   /plugin marketplace add openai/codex-plugin-cc
   /plugin install codex@openai-codex
   /codex:setup
   ```

5. **If `use_codex_cloud_review` is enabled, connect this repository to Codex
   cloud review for PR integration.** The Copier opt-in adds the policy but
   cannot grant GitHub access: a maintainer must connect Codex through ChatGPT
   and allow the repository in the GitHub connector. Availability and quotas
   depend on the maintainer's ChatGPT plan, and private repositories require
   explicit connector access. Cloud review is a required integration signal,
   not a required GitHub status check; if it stays unavailable for both
   bounded attempts, the agent stops and escalates. Where Foreman is also
   enabled, `.foreman.toml`'s `[reviewer]` table holds the same contract for
   PRs foreman integrates: foreman posts the configured `@codex review`
   request itself and promotes a draft only on a current-head result from the
   configured login — fail-closed, with bounded attempts.

6. **Then disable Codex Automatic reviews** — personal Auto review off, the
   repository's Auto code review preference set to **Follow personal**, and its
   review **Trigger** set to Follow personal too (an "On every push" trigger
   sits dormant while Auto review is off and arms the moment the personal
   toggle changes). Codex triggers a cloud review on three events: opening a
   PR for review, marking a draft ready, and an explicit `@codex review`. Only
   the third is usable before handoff: promotion would start a new asynchronous
   review after the handoff check. The orchestrator continues to own and watch
   the PR after promotion. This is settled: the maintainer confirmed all three
   knobs on 2026-08-13, recorded under docs/CHECKLIST.md's [human-only]
   *Disable Codex Automatic reviews* item. Nothing in the lifecycle gates on it
   and no agent asks about it; the one thing worth reporting later is an
   unsolicited Codex review that no `@codex review` comment triggered, the
   signature of the knobs drifting back on.

### Remote lanes

Do this setup on the machine that drives the lanes, never inside an ephemeral
remote environment (Claude Code on the web, Codex cloud): those never hold a
Codex login, so no device login, copied auth file, or API key is part of a
lane's setup. The orchestrator runs `task challenge` and `task review` against
the lane's pushed branch from its own local pane, and the lane's PR body records
that review in its stage ledger as `reviewed from <host> at <head>`. A
persistent environment (the agent devcontainer, Sprites) gets one login of its
own, made once by the maintainer when provisioning it (never by an agent), and
runs Codex locally. The rule and its reasons are in AGENTS.md
("Remote environments").

## Manual reviews

| Command | What it does |
|---|---|
| `task challenge` | Adversarial review by the challenge stage's finders — tries to break the change: architecture, authz bypasses, data-loss paths, unsafe rollback, races, hidden coupling, operational failure modes, needless complexity |
| `task review` | Verification checkpoint by the review stage's finders — double-checks implementation, consistency with repo conventions, error handling, and test coverage |
| `task challenge:codex` / `task review:codex` | The Codex finder alone (`scripts/codex-review.sh`), with no policy resolution unless given `--policy` |

### Which finders run, and at which model and effort

`task challenge` and `task review` run `ai/skills/universal/dev-flow-support/assets/stage-review.sh`, which runs
**the stage's resolved finder list** — `[stage.challenge].finders` /
`[stage.review].finders` in `.devflow.toml` (`codex-adversarial` /
`codex-verification` by default) — one after the other, each through the
runner its `agent-registry.json` invocation names (`<stage>:codex` is
`scripts/codex-review.sh`; any other `<stage>:<tool>` is
`finder-review.sh` beside the stage runner). Each finder runs at **the model and reasoning
effort the policy resolves for it** (harmon-devkit#942), first match wins:

1. an explicit `--model` / `--reasoning` on the command line;
2. a `[finder.<slug>]` block in `.devflow.toml` (`model`, a registry model
   slug of the finder's own family, and/or `effort`);
3. the registry finder's own `model` / `tier` / `effort` (agent finders);
4. the role's tier through the rigor level (`[rigor.*].challenger_tier` /
   `reviewer_tier` → the finder family's registry model at that tier, and its
   `cli_ids` entry for the harness) and the level's `effort`;
5. the runner's script default (`gpt-6.2-sol`, `high` for Codex; the vendor
   default for Copilot) — reached only where nothing above names a value.

```bash
task challenge                                       # the stage's finders, at the policy's model and effort
task challenge -- --rigor deep                       # resolved at deep rigor (Codex: gpt-6.3-astra, high)
task challenge -- --finder copilot-adversarial       # one registered finder, listed or not
task review -- --focus "the migration path" --base main
task challenge -- --policy run-dir/policy.json       # a projection the caller already resolved
task challenge -- --finder codex-adversarial --model gpt-6.3-astra --reasoning xhigh
```

**The policy is read at the review's base revision**, never from the working
tree: the merge base with the default branch (or with `--base`; for
`--commit`, the reviewed commit's merge base, never its parent, so an earlier
commit on the branch cannot govern a later one's review) supplies
`.devflow.toml`, `agent-registry.json` **and** the
policy reader, so a change cannot choose the finders, models or effort that
review it. Where that revision has no policy, no registry, or a reader that
predates per-finder resolution, the runners keep their script defaults and
the dispatcher says so. With no registry there, only the stage's built-in
Codex finder (`codex-adversarial` / `codex-verification`) can run; a
`--finder`, or a configured finder other than that one, is refused rather than
validated against the working tree. In a checkout with no default branch to
take a merge base with, an explicit `--commit` or `--uncommitted` scope still
runs on script defaults when nothing reviewed carries a `.devflow.toml`; one
that does is refused, never trusted. A `--policy <projection.json>` is the caller's own
resolution (`devflow-policy.mjs resolve --registry … --json`) and is used as
given — including for its finder list, so a `--finder` it does not list is
refused rather than added.

`--finder <slug>` (repeatable) runs only the named finders. One the policy
does not list is added for this run the way the reader's `--add-finder` adds
one, so the same registry checks refuse an unknown slug, a PR-side finder, or
a finder of the other stage. `--focus <text>` and any trailing text reach
every runner as its focus. Every other flag passes through to the runner;
`--model` and `--envelope` bind one finder and are refused when more than one
runs. An `agent` finder has no local runner yet — the `/review` stage skill
dispatches it as the challenger/reviewer role agent — so it is refused before
anything runs; so is a `pr` finder. Each runner is handed the selected slug
and the registry it was validated against (`--finder`, `--finder-registry`),
so a registry alias of a runner is filled, reported and bound as itself. When
more than one finder runs, the dispatcher fingerprints the review subject —
`HEAD`, the base refs and the working tree — before the first and after each,
and stops if it moved, so every finder of one run reviews the same change.
The task exits with the first failing finder's status, after every selected
finder has run. `FINDER_REVIEW_DRY_RUN=1` is refused: a preview is not a
review, so preview one finder through its own task instead.

**Every runner says what ran.** Before the CLI starts, each prints its
finder, the model and the effort it is using, and where each came from:

```text
==> codex-adversarial: model gpt-6.3-astra [policy: role-tier → astra (apex)]; reasoning effort high [policy: rigor]
==> codex-adversarial: model gpt-6.2-sol [default (gpt-6.2-sol) — no --policy given]; reasoning effort high [default — no --policy given]
==> codex-adversarial: model gpt-6-luna [explicit --model; overrides policy-resolved gpt-6.3-astra (role-tier)]; reasoning effort high [policy: rigor]
```

The effort Codex actually ran at is still checked against its banner after
the run (`Codex reasoning effort: requested=… effective=…`, below), because
the request alone does not prove what ran. In envelope mode the pass records
the model as `producer.model`, and the `finder-effort/` sidecar adds `model`,
`model_source` and `requested_source` beside the requested and effective
effort. The vendored `finder-review.sh` passes no effort to its CLI, so a requested
one is shown as `NOT APPLIED` rather than claimed.

What the reader resolved is also in the projection the runners read —
`finder_models.<stage>[]`, one `(finder → model, effort, source)` entry per
primary and fallback finder — and in the PR body's policy block, where
`render-dev-flow.sh policy-disclosure` renders each entry under the rigor
line. A model whose tier differs from the role's resolved tier is an
**off-profile** choice (`off-profile-finder-model` in `disclosures[]`), and an
effort the finder's harness has no level for is ignored with a
`finder-effort-ignored` disclosure. A model outside the finder's family fails
resolution.

The same two stages for the opt-in local finder, once its CLI is installed and
authenticated (nothing here installs one; a missing binary refuses non-zero):

| Command | Finder |
|---|---|
| `task challenge:copilot` / `task review:copilot` | `copilot-adversarial` / `copilot-verification` |

It resolves **the same scope** as Codex (the twin copies of `lib/review-scope.sh`) and
accepts the same target flags, so the second finder always reviews exactly what
Codex would have. Copilot is a general agent, so it is driven with this repo's
own mode and severity prompt and handed the resolved diff, which is why an
assembled prompt past `FINDER_REVIEW_MAX_PROMPT_BYTES` (60,000 by default;
`FINDER_REVIEW_MAX_DIFF_BYTES` is the older name and still works) is
**refused** rather than truncated: the pass could not fetch what was cut, and
a partial review that exits 0 reads as a clean one. The bound is on the whole
prompt — diff, manifest, prose and focus text together — because they all ride
in one argv element.

**The finder runner adds protections around the CLI, not inside it.** These
finder-specific protections are optional to the review workflow and do not
determine role eligibility. `dev-flow-support/assets/lib/readonly-sandbox.sh` builds them.

- **bubblewrap where available**, resolved from `PATH` and then from Codex's
  bundled `codex-resources/bwrap`. Where it is not, the pass **degrades rather
  than refusing**: every other protection still applies, and the run discloses
  `sandbox: degraded (no bubblewrap)` so a reviewer can see which boundary it
  ran under. The residual that mode accepts, stated plainly: file-mode
  protection alone stops nothing outside the checkout, and a linked worktree's
  `.git` points at the real repository, so `git update-ref` could alter shared
  refs while the scratch tree stayed byte-identical.
- a per-run scratch checkout **at the scope being reviewed** — the target
  commit for `--commit`, HEAD plus the working-tree patch and untracked files
  for scopes that include uncommitted work — made unwritable, inside a
  filesystem **allowlist** — only `/usr`, the standard library and certificate
  paths, the finder's own binary directory, the real `.git` (read-only, by
  name) and the checkout itself. Nothing else is bound, so a credential
  outside your home directory (`/run/secrets`, a mounted token) is simply not
  there. `FINDER_REVIEW_SANDBOX_EXTRA_RO` adds a path deliberately;
- **HOME replaced by a tmpfs**, with only that finder's own credential path
  bound back in (`FINDER_REVIEW_COPILOT_CONFIG_DIR`, default `~/.copilot`).
  `~/.config/gh`, `~/.aws`, npm credentials and your `~/.gitconfig` are simply
  not there, so a finder with shell capability has nothing to authenticate a
  remote write with;
- a clean environment: the pass starts from `env -i` and is handed back only
  `PATH`, `HOME`, `USER`, `LOGNAME`, `TERM`, `LANG` and `TMPDIR`, so a token in
  a variable nobody thought to name is not passed either.
  `FINDER_REVIEW_SANDBOX_ENV` names one deliberately;
- and afterwards the scratch tree **proven** unchanged — same files, modes,
  sizes, symlink targets, **content hashes** and `git status` — so a pass that
  modified it is refused whatever it returned. Content, not just shape: a
  same-length rewrite that restored the file mode passed a metadata-only
  comparison. The same state, not an empty one: a scope carrying uncommitted
  work makes the tree legitimately dirty, and what must not change is the
  dirtiness rather than its absence.

- the PID, IPC and UTS namespaces unshared and the controlling terminal
  dropped, so the pass cannot see or signal host processes, reach host IPC
  endpoints, or inject input into your terminal.

Nothing here depends on the vendor's own capability model or on your
configuration being what you think it is. **The one capability deliberately
left open is network egress**: the CLI has to reach its model, which is the
entire reason for dispatching it. So the boundary denies writes, credentials,
processes and IPC — not the model call, and not what the finder chooses to
send it. The finder is handed the diff either way, and that is the residual
this design accepts knowingly rather than one it overlooks. The vendor invocation is overridable without editing the runner,
so a vendor flag change is a config edit: `FINDER_REVIEW_COPILOT_ARGS` and
`FINDER_REVIEW_COPILOT_BIN` (`FINDER_REVIEW_DRY_RUN=1` prints the resolved
command and prompt without invoking anything).

Both accept an explicit target and free-text focus after `--`:

```bash
task challenge                                     # auto: commits beyond the base AND uncommitted work — whatever exists
task challenge -- --base main                      # committed history only, vs main explicitly
task review -- --uncommitted                       # staged + unstaged + untracked only
task challenge -- --base main focus on the update/migration path
```

With no target flag, **both halves of the change are in scope**: the commits
beyond the auto-detected base (`origin/HEAD`, else a local `main`/`master`)
*and* the working tree. When both exist the prompt carries one manifest split
into a `Committed changes` and an `Uncommitted changes` section, and the
[embedded diff](#the-embedded-diff) is labelled the same way; when only one
exists it is reviewed on its own. If the base cannot be resolved at all, the run refuses
(exit 2) rather than falling back to the worktree half — a partial review that
exits 0 is indistinguishable from a clean pass. The explicit flags stay narrow
deliberately — `--base` is committed history only and `--uncommitted` is the
worktree only — so they remain escapes you opt into rather than a default that
quietly drops half the change.

Whichever target you pick, an empty one is refused before Codex is invoked,
with a non-zero exit. An empty scope has no correct outcome — the model either
invents one or declines, and a decline reads exactly like a clean pass, so a
capped challenge/review round would be spent banking a review that never
happened. `--base` on a dirty tree also says so on stderr: it reviews
committed history only, and the uncommitted work it excludes is often the very
change you meant to review.

`--base` also warns when the ref you named lags its own upstream and your
branch already carries some of the difference — `--base main` on a checkout
whose local `main` trails `origin/main` puts those already-merged commits
inside `main...HEAD`, so the review spends a round on findings against files
your branch never touched. The warning counts the already-merged commits caught
in the scope and names the remote-qualified alternative (`--base origin/main`),
and it is advisory: an intentionally older base still runs. Partly-updated
branches count too — rebasing onto a mid-point of the gap still leaves those
commits in scope. It stays quiet when the base has no upstream (a tag, a sha,
`origin/main` itself), when your branch carries none of the upstream commits,
when the base has run *ahead* of its upstream rather than behind, and when the
gap changes no files at all (a change and its revert) — the two scopes are
byte-identical there, so there is nothing to warn about.

### Read-only reviews

A review is meant to read the change, not to run the project. The script asks for
that in two ways, and no option or focus text removes either of them:

- It starts `codex exec --sandbox read-only review`, unless your own Codex
  configuration selects a [permission profile](#permission-profiles). The flag
  sets the sandbox for the commands that Codex runs under it. Codex can still
  read files and run commands that only read, but a command in this sandbox that
  writes a file, in the repository or in the temporary directory, fails. During a
  review Codex also refuses requests to run a command outside the sandbox. Allow
  rules are an exception, described below.
- The prompt ends with a rule not to run tests, builds or any other project
  task. It comes after the focus text, the guidelines and the diff. If only a
  test run could settle a finding, Codex says so in the finding.

The rule in the prompt is an instruction to a model, so it lowers the chance of
a test run but cannot exclude one. The read-only sandbox keeps such a run from
leaving files behind, unless a Codex allow rule matches the command.

An allow rule is a rule with `decision = "allow"`. Codex loads such rules from
the `rules` folder of your Codex home directory, from the system's folder
`/etc/codex/rules`, and from the repository itself if you have marked the
repository as trusted. A command that matches an allow rule runs outside the
sandbox, without a question, and can write files. The header still says
`sandbox: read-only`. This was seen on 2026-12-26 with Codex 0.178.0 and
0.180.0: with an allow rule for `touch`, that command created files in the
repository and in the temporary directory, and a shell script with an allow rule
wrote a file too. Writing commands that matched no rule still failed. This
script does not change these rules, so an allow rule for a test or build command
also applies during a review.

A branch under review can therefore bring its own allow rule into a trusted
repository, and a command that matches it can write files although the flag is
set. This was also seen on 2026-12-26 with Codex 0.178.0 and 0.180.0. So check
the repository's Codex rules before you review a branch that you do not trust.

`--config sandbox_mode="read-only"` would not be enough. Where
`/etc/codex/managed_config.toml` sets `sandbox_mode`, as the devcontainer image
does, Codex ignores that override without saying so. The `--sandbox` flag works
there and also wins over the user's own `config.toml`. It belongs to
`codex exec` and must stand before `review`. Codex 0.178.0 and 0.180.0 were
checked with real write attempts on 2026-12-26. To check another version, look
for `sandbox: read-only` in the header that Codex prints at the start of a run.

The read-only sandbox needs the same support from the system as Codex's other
sandboxes. Where a container does not allow it, Codex cannot run any shell
command during a review, and reviews from the embedded diff alone.

#### Permission profiles

A permission profile is a `[permissions.<name>]` table in the Codex
configuration, and the key `default_permissions` selects it. A profile can
forbid Codex to read some paths. The `--sandbox` flag would replace the profile,
and Codex could then read those paths. So the script leaves the flag off when it
finds that key in your own Codex configuration.

The script looks for the key in these files, in every line but a comment:

- `config.toml` in your Codex home directory, also where `CODEX_HOME` moves it
- `/etc/codex/config.toml`
- `/etc/codex/managed_config.toml`

A note at the start of the review names the file. If one of these files exists
but cannot be read, the script also leaves the flag off and says so. The rule in
the prompt always stays.

The script looks nowhere else. An organization can also send Codex settings
through macOS device management or its cloud policies, and the script does not
see a profile that is selected there. It passes the flag, the flag replaces that
profile, and Codex can then read the paths that the profile forbids. The script
prints no note about it. This is a known gap. Limits that the organization sets
as a requirement, not as a setting, stay in force. If you also set
`default_permissions` in your own Codex configuration, the script leaves the flag
off. The gap is known from the source of Codex 0.180.0 and from a test on
2026-12-26 with a stand-in for such a setting on Linux. It was not tried on a
real Mac or with a real cloud policy.

The script does not read a Codex configuration file inside the repository. The
branch under review could change that file, and so choose the permissions for its
own review. A profile that is selected only there is therefore replaced by the
flag during a review. If you want to keep a profile, select it in your own Codex
configuration.

Codex itself still reads the repository's file if you have marked the repository
as trusted. When your own profile keeps the flag off, a profile selected in that
file replaces yours, also one that allows writes. This was seen on 2026-12-26
with Codex 0.180.0. So check that file before you review a branch that you do
not trust.

An administrator can require a profile in `/etc/codex/requirements.toml`. The
script does not read that file. Such a profile can stay in force whatever the
script passes, also one that allows writes. The `sandbox:` line that Codex prints
at the start of a review shows which sandbox is really in force. It does not show
which paths a profile forbids Codex to read.

Without the flag, only your profile can keep Codex from writing files during a
review. A profile that should do that has to say so itself:

```toml
default_permissions = "fenced"

[permissions.fenced]
extends = ":read-only"

[permissions.fenced.filesystem]
"/path/to/private/files" = "deny"
```

On 2026-12-26, with Codex 0.180.0, a review with such a profile could not read
the denied folder and could not write a file.

Where a managed configuration sets `sandbox_mode`, as the devcontainer image
does, a profile has no effect, with or without the flag. If you still select one
there, the flag stays off and the managed mode decides what a review can write.

### The embedded diff

The prompt carries the diff itself, for exactly the scope the manifest lists,
so Codex can review the change even where it is not allowed to run a shell.
Codex may still read files for context where it can. For uncommitted work the
diff has separate staged, unstaged, and untracked parts, and they come before
the committed part. The run reports what it embedded:

```text
==> Embedded diff: 12 of 12 file diffs, 48211 bytes
```

The diff is limited to `CODEX_REVIEW_MAX_DIFF_BYTES` (default 400000; `0`
removes the limit). A file whose diff does not fit is left out whole, and
smaller files after it are still embedded. If no file fits, the first one is
cut at a line boundary. The prompt and stderr both name:

- every file left out or cut, with its size. The manifest still lists it, up
  to the manifest's own 200-entry cap, and the reviewer is told to name each
  one it could not review;
- files git does not show as text: binary files, and files a `-diff` attribute
  marks as binary;
- untracked Git repositories and untracked links to directories, because what
  they lead to is not in the diff. A scope that holds nothing but such paths
  is refused, naming them.

The Codex CLI refuses a prompt that is not valid UTF-8. Bytes in the diff that
are not valid UTF-8 are shown as `�`, and a NUL byte as `?`. A change in such
bytes may be invisible in the diff, so such a file must be read directly. The
prompt and stderr say so, even if that file was then left out for its size,
which is measured after the replacement. This check needs Node. Without it the run says so on
stderr and sends the diff unchecked, and the CLI refuses the prompt if it holds
such bytes.

The diff shows content as Git would commit it, after clean filters such as Git
LFS, so an LFS file appears as its pointer. A submodule shows only its commit
ids, never its content.

Read an `INCOMPLETE DIFF` note as a gap in the review unless the verdict covers
those files. Raise the limit or review the change in parts. The CLI also has its
own limit on prompt length and fails the run when the prompt exceeds it.

The change under review is untrusted text inside the prompt. It sits between
`BEGIN DIFF` and `END DIFF` lines that carry the diff's own content hash, which
the diff cannot contain, and the prompt tells Codex to treat everything between
them as data. That lowers the risk of a change steering its own review; it does
not remove it, so findings and verdicts are still hypotheses to adjudicate.

External diff drivers, textconv filters, colour, context size, and path
prefixes are fixed, whatever the local Git configuration says. A diff that
cannot be produced stops the run with exit 2 before Codex is invoked, and so
does a working tree that has unresolved conflicts or whose file list changes
while the diff is collected.

### Review guidelines

Both modes send the repository's own reviewer instructions — review
priorities, the normative P0–P3 severity scale, and the repository-specific
invariants — from **one canonical file**,
[docs/review-guidelines.md](../review-guidelines.md) by convention, so the
local finder and the PR-side reviewers read the same copy. `.devflow.toml`
names it:

```toml
[review_guidelines]
file            = "docs/review-guidelines.md"  # repo-relative; or set `text` instead
# text          = "First rule\nSecond rule"  # inline alternative; mutually exclusive with `file`
challenge_focus = ""   # appended to every local challenge pass when the CLI gives no focus text
review_focus    = ""   # likewise for the local review pass
```

The prompt is assembled as the mode preamble, then the guidelines, then the
severity scale, then the focus — the CLI's focus text when given, else the
configured `*_focus` for the mode — and last the manifest and the embedded
diff. With nothing configured and no conventional file, the instructions are
the built-in text alone, byte for byte (the test holds a golden copy of the
whole prompt).

**Both the table and the file are read from the review's base revision, never
the working tree** — the merge base for a branch-scoped review (explicit
`--base`, or the auto-detected union of commits and worktree), the commit's
parent for `--commit`, `HEAD` for `--uncommitted`. A change therefore cannot
rewrite the instructions that review it: editing `docs/review-guidelines.md`
or `[review_guidelines]` on the branch takes effect for the *next* branch,
once it has merged. The policy reader is materialized from the same revision
(harmon-init's own reader in harmon-init; elsewhere the `dev-flow-support` copy,
where that package is vendored), for the same reason. A reader that predates the table
ignores it — the pinned harmon-devkit reader does until
evanharmon1/harmon-devkit#1289 is released and pinned — and the finder then
falls back to the conventional path at that revision, so the table can ship
before the reader projects it. The run says which copy governed:

```text
==> Review guidelines: docs/review-guidelines.md at 1f7f961b
```

Where the reader knows the table, a configured `file` that does not exist at the
base revision stops the run with exit 2, before Codex starts. An unsafe path —
absolute, option-like, a `..` segment, a backslash or NUL — does not stop it:
the runner prints a note and reads the conventional `docs/review-guidelines.md`.
The schema refuses an unsafe path. The validation rules and the reader's
projection are in [devflow.md](devflow.md) under "Review guidelines".

### Trusted runner for another checkout

A confidence-stage launcher can hold the runner and its libraries fixed while
reviewing a different candidate checkout:

```bash
/path/to/trusted-release/scripts/codex-review.sh challenge \
  --repo-root /absolute/path/to/candidate --base origin/main
```

`--repo-root` changes only the repository being reviewed. The runner still
loads `review-scope.sh` and any profile instructions from its own trusted tree,
then runs every Git scope operation and Codex itself from the target. The path
is resolved physically and must name the target worktree root, not a
subdirectory. Omitting the option preserves the ordinary same-checkout
behavior used by `task challenge` and `task review`.

The option does not decide what is trusted. The launcher must obtain the
runner from the target repository's captured default branch or from an
operator-pinned, immutable released checkout outside the candidate. The latter
is the first-adoption path when the candidate introduces this interface or
changes the confidence machinery itself; without either source, fail closed
instead of executing the candidate copy.

### Standardize application profile

For a committed harmon-init update, produce a frozen-render bundle with the
shipped `standardize-repo/assets/render-bundle.sh` before running either local
review runner:

```bash
bash .agents/skills/standardize-repo/assets/render-bundle.sh \
  --previous-release v4.43.0 --release v4.44.0 \
  --base "$(git merge-base origin/main HEAD)" --head "$(git rev-parse HEAD)" \
  --output /path/to/review-render-bundle .
task challenge -- --profile standardize --release v4.44.0 \
  --frozen-render /path/to/review-render-bundle --base origin/main
task review -- --profile standardize --release v4.44.0 \
  --frozen-render /path/to/review-render-bundle --base origin/main
```

Use `.claude/skills/` for the Claude consumer layout or
`ai/skills/repo/` in the skills source repository. The producer requires Git,
Copier, Python 3 and yq v4. It renders the two explicit version tags from
canonical harmon-init using answers from the captured repository commits.
`HARMON_INIT=/path/to/prepared/template` selects an independently trusted local
checkout instead, including for offline runs; every finder must use that same
checkout and tags. No template source is accepted from the bundle. Template
trust is explicit in the render command; tasks are skipped so local setup side
effects cannot determine review exclusions. Content generated by tasks stays
in the ordinary review scope when it does not match the template render.
The output directory must not already exist. The producer writes no GitHub
state and does not modify the target repository.

The bundle contains `previous/`, `current/`, JSON `metadata`, and two additive
NUL-delimited protection lists, `conflict-resolutions.nul` and `repo-owned.nul`.
Metadata v2 binds both render digests (paths, bytes, executable bits and symlink
targets), tag commit IDs, release names, captured base/head and answer digests.
The previous tag must match the base's recorded Copier baseline. A reviewer
independently renders those releases again and requires the complete metadata
and tree binding to agree. Changing a tree and recomputing the bundle's digest
cannot authenticate it. Missing tools, unavailable tags, stale metadata and
tampering refuse the review with an error; they never become empty exclusions.
Old v1 bundles must be regenerated.

The runner takes both `diff-template.sh` and `render-bundle.sh` from the merge
base, checking consumer layouts before the source layout. Missing merge-base
support refuses the profile. The helper compares against its private verified
renders, so changing the supplied bundle after verification cannot change the
comparisons. Only paths pristine in content and Git mode on both sides can be
excluded. Any customized or conflict-resolved content differing from either
release stays in scope even with empty protection lists. Additional known
conflict resolutions may be listed explicitly, including ones deliberately
resolved to template content. `.copier-answers.yml` always stays in scope.
Repo-owned paths come from both tags' `_skip_if_exists` declarations; the
bundle list can only add protection. Literal file and directory declarations
are supported; complex patterns conservatively retain the full review scope.

If filtering would remove the whole diff, the
runner clears the exclusions and restores the full diff under the standardize
profile. That fallback uses the ordinary capped manifest and its Git
re-enumeration marker, which recovers the exact full scope because no paths are
excluded. A filtered scope over 200 entries is refused because re-enumerating
the unfiltered diff could include paths the profile excluded; narrow the
committed diff and retry. This profile requires an
explicit `--base` and follows the committed-only scope of that target; a dirty
tree produces the usual warning that its uncommitted work is outside the
review.

Review whether the release was applied correctly to this repository and treat
template content as given. The default disposition for a template-content
finding is **filed upstream**; that determines where its fix lands, not its
severity. A confirmed P0/P1 affecting this repository still blocks and needs a
local override, a release choice that avoids the issue, or escalation, with the
template defect filed upstream as well.

Inside Claude Code the plugin's slash commands are the interactive
equivalents: `/codex:review` and
`/codex:adversarial-review --base main --background` (with extra focus text
allowed after the flags), plus `/codex:status` / `/codex:result` for
background runs.

### Envelope mode (dev-flow v2 runs)

Inside an orchestrated dev-flow v2 run, a confidence pass is normally
assembled by `/review`'s `challenger`/`reviewer` role agent from the task's
ordinary output — and for every Codex finder today, that is the only producer
that works (see the fail-closed note below). `--envelope` is an additional
mode in which the runner produces the pass itself, binding, validating and
publishing it with no role agent, so any harness that can run the task can use
it for a finder whose runner publishes. The flag shape, shown for the Codex
finder — which on today's CLI **fails closed** and publishes no pass (below,
harmon-devkit#1365):

```bash
task challenge -- --model gpt-5.6-sol --envelope \
  --run-id <run> --head "$(git rev-parse HEAD)" --stage challenge --round 1 \
  --slot codex-adversarial --tier frontier --record-dir <run-record-dir> \
  --base main
```

Envelope mode drives Codex through the same `codex exec review` invocation as
an ordinary run, never plain `codex exec`. The review subcommand's
command-running session records `approval_policy: never` (its outer banner
prints `approval: on-request`, which is not what governs the commands), while
plain `codex exec` runs its commands on-request, and a command the model
marked as escalated left the sandbox with no prompt — which is why it was
rejected. The review subcommand enforces no
output schema, so the payload schema is requested in the prompt and the
runner accepts only exactly one JSON object (bare, or alone in one fenced
block); anything else publishes nothing. A pass becomes evidence only when the
supervising orchestrator validates it and appends its receipt.

**Codex envelope mode currently fails closed.** On Codex CLI 0.162.1,
`codex exec review` answers in its own review prose and ignores the requested
JSON, so a Codex envelope run publishes no pass — never a false one. A
schema-enforcing, approval-never Codex path is
[harmon-devkit#1365](https://github.com/evanharmon1/harmon-devkit/issues/1365);
until it lands, Codex passes stay with the `challenger`/`reviewer` role agents.
How local Codex review passes are approved is tracked in
[harmon-devkit#1366](https://github.com/evanharmon1/harmon-devkit/issues/1366).

`task challenge:copilot` / `task review:copilot` take the same flags plus
`--model <model>`, which is pinned into the vendor invocation (a model in
`FINDER_REVIEW_COPILOT_ARGS` is refused there), and envelope mode adds
`--silent` so stdout carries only the answer. The envelope flags come
**before** the target and focus text, and envelope mode accepts only a
branch-scoped `--base` whose merge base is the default branch's.

On success the runner's stdout is exactly one line — the published
`passes/<stage>-r<round>-<slot>.json`, a path the caller can also derive from
the flags it passed — and Codex's own narration goes to stderr (`task`'s
grouped output interleaves the two, so parse the script's stdout, not the
task's). Every refusal exits non-zero with nothing published under a `.json`
name. The runner never writes `run.json`: appending the pass receipt is the
caller's step, and a pass nobody receipted is an orphan that counts for
nothing. A destination that already exists is refused rather than overwritten.
The contract is `/review` § "Dispatch and receipt"; the trust argument is
`ai/schemas/README.md` § "Finder-produced envelopes".

### Recording an inline session's rounds (solo run)

Outside an orchestrated run, an interactive session that runs `task challenge`
/ `task review` records them in a real dev-flow v2 run of its own, so
`/integrate`'s readiness gate has a `--record` to read and `/retro` finds a
trusted evidence marker (harmon-devkit#1183). The procedure is `/implement`
§ 6a; the writers are `run-record.mjs` subcommands in
`dev-flow-support/assets/`:

```bash
# The vendored dev-flow-support assets, resolved physically as the skills do.
for d in .agents/skills/dev-flow-support/assets .claude/skills/dev-flow-support/assets; do
  [ -d "$d" ] && { support="$(cd "$d" && pwd -P)"; break; }
done
node "$support/run-record.mjs" lock acquire --slate solo-run-<issue>-<slug> --session <session> --issues <issue>
# Read the printed token; pass it literally in this and later tool calls.
node "$support/run-record.mjs" solo-init --session <session> --owner-token <token> \
  --run-id run-<issue>-<slug> --issue <issue> --title <title> --url <issue url> \
  --branch <branch> --base <merge base> --policy <resolved policy json> \
  --actor-id "$(gh api user --jq .id)" --strategy-source <strategy source>
node "$support/run-record.mjs" receipt    --slate solo-<run-id> --session <session> --owner-token <token> --run-id <run-id> --pass <envelope>
node "$support/run-record.mjs" ledger     --slate solo-<run-id> --session <session> --owner-token <token> --run-id <run-id> --stage <stage>
node "$support/run-record.mjs" adjudicate --slate solo-<run-id> --session <session> --owner-token <token> --run-id <run-id> --file <adjudication>
```

`<session>` is the session name `/claim` recorded on its claim comment.
`receipt` admits only a completed pass for a configured slot of the active
stage's next unadjudicated round, reviewing the branch's current head; `ledger`
writes the stage's `history.<stage>.json` and the shared `heads.json` the exit
engine's verification call reads (`--history <record>/history.<stage>.json
--heads <record>/heads.json`). A run that stops at a blocker is ended with `close` and its slate lock
released with `lock release`.

`receipt` takes the pass whoever produced it: an envelope-mode runner's
published file, a role agent's result, or — for a Codex finder, which has no
working envelope mode yet — the session's own assembly of `result.<role>` from
the task's output, with `producer` naming the session rather than Codex.
A session that never runs either stage reserves nothing, and nothing treats
the missing record as an error.

### Duration and backgrounding

A round is **minutes, not seconds** — 5–15 is ordinary and passing ten is not
unusual. The cost tracks how much the reviewer *reads*, not how large the diff
is: it re-reads AGENTS.md, this guide, and whatever those point at on every
round, so a three-line docs change can run as long as a feature branch.

That is longer than a typical agent's tool-call timeout (Claude Code's Bash
tool caps at 600s), so an agent must **start these tasks in the background and
poll** rather than blocking one call on them — otherwise an ordinary round
surfaces as a timeout and reads like a hang. Use the harness's own background
execution (in Claude Code, the Bash tool's background option): it owns the
process, reports completion, and can cancel the run and its children. Where a
harness has no such primitive, run the task in a terminal you can watch —
do not hand-roll a supervisor around it in the shell, which trades a ten-minute
wait for orphaned processes, races over shared log files, and a completion
signal that the reviewed diff can spoof.

A delegated subagent keeps its turn alive and polls until it collects the task
result or reaches its dispatch deadline, when it stops the task by its confirmed
PID and reports blocked, and never ends its turn while still waiting.

Two things not to change when backgrounding:

- **The target.** Bare `task challenge` keeps the auto-selection above — the
  branch's commits and the working tree, whichever exist. At this point in the
  loop the tree is normally dirty *and* the branch has commits, so a hardcoded
  `-- --base main` would review the committed branch and silently skip the
  very work being challenged (and name the wrong base in a repo that does not
  use `main`). Add a target flag only when you mean to narrow. Note
  `origin/HEAD` is a *cached* ref: if the remote's default branch moved,
  refresh it with `git remote set-head origin --auto`, or the auto-selected
  base is silently the old one.

  The explicit scopes do not overlap: `--uncommitted` reads the worktree,
  `--base` diffs commits, and **neither covers both**. That is why passing one
  mid-loop is risky — an uncommitted fix under `--uncommitted` narrows the
  re-run to just that fix, and the clean pass then attests to the fix rather
  than to the whole change. Bare `task challenge` covers both halves, so it is
  the right thing to re-run — and it is why commit boundaries never change what
  a round sees.

  Commit anyway, and push: each adjudicated round ends in one conventional
  commit pushed to the branch, which the Dev Loop makes the rule rather than a
  tidiness preference. It also keeps the committed half authoritative and
  shrinks what Codex has to reconcile. What it does not do is decide the exit
  condition — that is still the adjudicated rounds, whatever the tree looked
  like when each one ran.
- **The runner.** Background `task challenge` itself, not
  `/codex:adversarial-review --background`: the slash command calls Codex
  directly, so it never receives the P0/P1/P2/P3 scale that
  `scripts/codex-review.sh` writes into the prompt. Fine for an interactive
  spot-check; it cannot establish the adjudicated-clean rounds this loop gates
  on.

**Then leave the tree alone until it finishes.** `codex-review.sh` captures the
file manifest and the diff at launch, but Codex reads the files around the
change as it runs — so editing, staging, or committing mid-review has it read a
repository that no longer matches the diff it was given. Backgrounding buys
polling, not parallel edits: if there is other work to do, do it after the
verdict. Should you capture the output to a file, keep it under
`git rev-parse --git-path` rather than in the worktree — for the same reason
the deferred-findings sidecar lives there, a stray worktree file lands in the
next bare `task challenge`'s scope as part of the change under review.

**Still running is not hung.** `codex exec` streams events as it works, so
growing output is the liveness signal — poll it instead of inferring. Long
gaps between events are normal, and relaunching never resumes a run, it starts
a fresh one, so re-running a live review doubles both the wall clock and the
Codex usage the first one already spent. Bound the patience rather than the
run: if the output has been static for **~20 minutes** — well past any normal
gap — treat it as wedged on a stalled API call rather than thinking, cancel it
through the harness that started it, and only then start over.

## The automatic stop-gate

```bash
task codex:gate:enable    # turn on for this repo on this machine
task codex:gate:disable   # turn off
task codex:gate:status    # inspect
```

Disarming the gate is a human-only action, enforced in layers: the toggles
sit in `permissions.ask` in `.claude/settings.json`, and `disable`
additionally refuses to run without an interactive terminal — permission
prefix rules alone can be sidestepped with flag placement (e.g.
`task --silent codex:gate:disable`), but agent shells never have a TTY. A
gated agent must never disable the gate to get past a BLOCK — adjudicate or
escalate instead. (This is friction against silent disarmament, not an
absolute boundary: the plugin's own `/codex:setup --disable-review-gate` is
outside this repo's control, which is why the AGENTS.md prohibition exists.)
`enable` also refuses when the plugin is explicitly disabled in Claude Code
settings (`enabledPlugins`): an installed-but-disabled plugin registers no
Stop hook, so the armed flag would report protection that does not exist.

Mechanics: the codex plugin registers a Claude Code **Stop hook**. While the
gate is enabled for a workspace, every time Claude finishes a turn the hook
runs a fresh, read-only Codex task over the repo and Claude's last message;
Codex answers `ALLOW:` or `BLOCK: <reason>`. A block feeds the reason back
into Claude, which must address it (or refute it — see the adjudication
protocol) before it can finish. Non-editing turns are allowed through.

The tasks flip the same per-workspace `stopReviewGate` flag as
`/codex:setup --enable-review-gate` (plugin data dir keyed by workspace path
— note a git worktree is a different workspace with its own flag; the state
is per-user and per-machine, never committed). Fail-open is **narrower than
it looks**: only a missing codex binary makes the hook log guidance and let
Claude stop. An installed-but-unauthenticated codex makes the review task
fail, which the hook converts into a **block on every turn** — so
`task codex:gate:enable` refuses to arm the gate unless `codex login status`
succeeds, and if auth expires while the gate is on, recover with
`codex login` or `task codex:gate:disable` (disable/status never require
auth; disable does require an interactive terminal).

Loop safety: Claude Code caps consecutive stop-hook continuations, and repo
policy caps the adversarial/review loops (AGENTS.md "Dev Loop"). The
gate reviews after **every** turn while enabled and each run costs Codex
usage — enable it for high-consequence work (migrations, auth, concurrency,
release plumbing), disable it for routine development.

## Intended workflow

```text
task check      # fast inner loop while editing
task verify     # definition-of-done gate
task challenge  # adversarial second model — adjudicate, fix, re-challenge
                # until TWO CONSECUTIVE rounds adjudicate to zero P0/P1
                # (a round with no findings ends it once the level's
                # min_rounds floor is met), under the challenge cap
                # resolved from .devflow.toml
task review     # verification checkpoint — same convergence rule, under its
                # own resolved review cap
task security   # Semgrep CE + gitleaks + dependency audit — pre-publication gate
# → open a DRAFT PR, then integrate it: watch CI + reviews, settle the deferred
#   P2s, adjudicate → fix → push, under the integration and remediation caps
#   (independent of the loops above)
# → readiness gate passes → gh pr ready (the handoff to a human)
# → merging stays a human decision
```

The `/review` skill (`ai/skills/universal/review/`) is the procedure for the
confidence part of that block — challenge and review to convergence. It returns
to `/implement` for the CI mirror and draft publication, which then hands the
draft to `/integrate`. It carries the cap resolution, adjudication table and
ledger, backgrounding recipes, and the damper catalog that keeps a
self-reinforcing critique loop from feeding on its own fixes.

The full staged loop, including PR integration and the handoff check, is defined
in AGENTS.md ("Dev Loop"). The PR is a **draft** during those stages; promotion
is the handoff, and the orchestrator owns and watches it until merge or close.

The caps are not written down here, or in AGENTS.md. They live in
[`.devflow.toml`](../../.devflow.toml): a `rigor` level resolves to a
`[rounds.*]` policy that sets independent `challenge`, `review`,
`integration`, and `remediation` ceilings plus `min_rounds` and the
run's wall-clock ceiling, and **AGENTS.md alone defines how a change resolves
one** — restating that chain here would only give it a second place to drift
from, and which inputs are even available depends on how the repository is
set up. Challenge and review bound confidence passes; `integration` bounds
current-head Codex review cycles; `remediation` bounds integration-stage fix
pushes. These numbers move together with the resolved policy, and a cap of 0
disables only the work it names, never a deterministic gate, a security scan, or
the other readiness-gate conditions — under an `integration` cap of 0 only the
current-head Codex condition drops out, exactly as `AGENTS.md` § Handoff check
states; CI, thread replies, and the rest still apply. Announce
the resolved profile — caps and floor included — when you enter the loop.

If Codex cloud review is connected to the repo, PRs
get a cloud pass too: inline comments only for high-priority findings, a
👍 from the pinned Codex bot actor ID `199175422` on the exact
`@codex review` trigger comment as the clean pass. That reaction must post
after both the current head was pushed and its review request was created —
with one exception: where the integration stage implements **carry**, a clean
verdict on an earlier head (a 👍 included) also attests a head that moved only
by a base catch-up merge leaving the change's canonical diff byte-identical, so
no new request is made for that head. That catch-up is normally GitHub's
update-branch, and `carry` runs only after CI settles on the new head. `AGENTS.md` § "Dev Loop" (the
current-head Codex contract) states the condition and when carry is active.
Those requests are explicit and made while the PR is draft — which is why
Automatic reviews must be off (setup step 6): an automatic review triggered by
`gh pr ready` would land after the gate that promoted the PR.

## Convergence: when a stage ends

A stage — `challenge` and `review`, counted separately — ends when
**two consecutive rounds adjudicate to zero P0 and zero P1 findings**. Those
rounds may come back empty, all-P2 as labeled, or P1-labeled and adjudicated
down to
P2; what counts is the **adjudicated** column of your adjudication table, not
the label Codex attached. The second such round *is* the confirmation, so no
extra run is owed after it. A stage whose resolved cap is **0 never opens**:
zero rounds run, and none of what follows applies to it — every deterministic
gate and adjudication obligation elsewhere is unaffected. For any stage whose
cap is 1 or more, two cases exit faster still than the two-consecutive rule.
A round with **no
findings at all** ends the stage on the spot **once the level's `min_rounds`
floor is met** (`0 <= min_rounds <= cap`; the built-in fallback of 1 applies
only when `.devflow.toml` is entirely absent — a *present* config's review
policy omitting `min_rounds` is a validation error, never a silent default)
— an empty round is exactly
the older "clean re-run" exit, so neither a trivial change nor a clean
post-fix re-run pays for a confirmation pass, and the floor only delays
that one shortcut. The other two exits need no separate floor check: two
consecutive clean rounds are two rounds regardless of the floor, and a capped
final round runs exactly the cap, which is always at least `min_rounds` by
construction. And a **capped
final round** — including a cap of exactly 1, where that single round is
both the first and the last — that adjudicates to zero P0/P1 ends the stage
by itself: the
confirmation it would otherwise owe is a run the cap forbids, and escalation
at the cap is reserved for P0/P1 findings that persist — a clean last round
is convergence, not disagreement.

The old rule charged for three things it never delivered. A confirmation run
after an all-P2 round: `harmon-init#725` ran roughly ten gate iterations for a
six-line documentation fix, most of them re-attesting a change nobody disputed.
Label inflation: a reviewer-labeled P1 that adjudication settled as a P2 still
bought a fix-and-re-run cycle, which is how `harmon-init#664`/`#666` spent
their late rounds — at 30–45 minutes apiece. And scaffolding drift: each round
of hardening added surface for the next round to attack, and every finding
along the way was individually defensible.

The **scaffolding damper** is what replaces the cap as the first line of
defense. At round 2 — the earliest round that can show the pattern — say on
the table, for each finding, whether its subject exists only because an earlier
round of the same stage added it. Where it does, adjudicate it with one of
four dispositions written down: delete the scaffolding, restructure it to
invariants, split the mechanism out (only when and exactly as harmon-devkit's
`specs/dev-flow-v2.md` § "The split strategy" allows), or state that the code
is in scope and why the change needs it.

**Restructuring to invariants** is deletion by abstraction, and it is the
disposition to reach for when plain deletion is unavailable. Some artifacts —
specs, policy documents, AGENTS.md itself — accrete procedure-prose that
earlier rounds legitimately demanded, so it cannot just be dropped without
dropping the obligation with it. Instead, replace the attackable procedure with
the universally-quantified property it was approximating, delegate the
mechanism to the implementation surface that can actually be tested, and carry
the round's attack scenarios across as required test cases. The wording seam
the next round would have attacked is gone, and the obligation survives as a
property plus its tests rather than as prose. Three rounds of trust-rule
whack-a-mole in the 2026-08-13/14 spec session ended in exactly one such
restructure. It shares deletion's accounting: it does not re-score the round
that raised the findings, and it must be named on the table and in the commit
message, because "the procedure is gone" and "the requirement is gone" look
identical in a diff and are not the same thing.

A deletion does not re-score the round
that flagged the code — the finding keeps its adjudicated priority there, and
it is the **next** round, reviewing the tree without it, that finds nothing
left to re-raise and counts toward convergence. Reflexively hardening the
previous round's fix is the failure mode; naming it on the table is the
check.

Two things do not move. The **per-stage cap** stands — whatever rigor level
resolved it — and persistent
P0/P1 disagreement at the cap is escalated rather than iterated on. And the
deferred-P2 chain is a **precondition** of the exit, not a casualty of it:
every P2 open at convergence must already be in the sidecar below, so
`gh pr create` can move it into the PR body and the integrate stage can settle
it. An exit that drops a P2 is not an exit.

Where Codex cloud review is connected (the `use_codex_cloud_review` answer),
integration retains its ordinary exit: one terminal clean current-head Codex
cycle with every finding settled ends the stage. Clean means zero adjudicated
P0/P1; P2-only counts as clean, so a P2-only cycle 1 whose findings are declined
or filed needs no second cycle on that unchanged head. Two consecutive clean
cycles bound **fixing P2s**: no further remediation push is made for P2 findings;
settle them without a push, declined with evidence or filed together as one
follow-up issue. A confirmed P0/P1 from any reviewer, including a late human
review, breaks the streak and is fixed within the remaining `remediation` cap.
Record dispositions, thread replies and ticked PR-body entries; every readiness
condition still applies. Exempt cycles count, carries do not, and incomplete
attempts or retries cannot supply another completed cycle.

Where Codex cloud review is connected (the `use_codex_cloud_review` answer),
from integration cycle 2 onward, record each finding's origin in earlier
remediation pushes and its delete / restructure / keep-with-scope-reason
disposition on the table. When every finding concerns that added surface (the
tell), never make another hardening push. Deletion or restructure pushes are
permitted within the `remediation` cap; otherwise settle P2s by filing.
**Filing settles P2s only**: a tell holding confirmed P0/P1 keeps the PR draft,
and escalation **leads with descoping**. On a second finding of the same kind,
sweep every surface that states or feeds the rule before fixing it: rule copies
across twins/docs, and input surfaces enumerated one member at a time. The earlier
finding's fix counts as one already-covered surface; fix the confirmed cause
across the rest of that set in one remediation round.

Where Codex cloud review is connected (the `use_codex_cloud_review` answer),
the ledger names which exit ended the stage — settled clean cycle, P2 fixing
ceiling, tell, or cap — and its qualifying cycles, preserving separate
integration/remediation and exempt/carried accounting.

## Finding priorities

Both modes ask Codex to label every finding on the P0–P3 scale. **The scale's
single normative statement is [docs/review-guidelines.md](../review-guidelines.md)
("Severity scale")**; it is not restated here. `scripts/codex-review.sh` sends
those same lines in its prompt — not the Codex CLI's own priority labels,
which are an undocumented convention that can change, so the gate still means
what it says when Codex's output format moves — and `task test:codex-review`
fails when the file and the prompt differ. The label is the reviewer's opening
claim; what the local loops gate on is the **adjudicated** priority — your
verdict after verifying the finding (see "Convergence: when a stage ends"
above). Adjudication may downgrade a label with evidence, never silently drop
one. Only `P0` and `P1` gate `challenge`/`review`.

That prompt reaches the **local** tasks only. Codex **cloud** review runs on
its own instructions and has been seen badging a finding off this scale (a
real `P3` on `harmon-init#918`, before P3 was defined here). So the scale
closes with a property rather than a list.

**A label is a hypothesis; the adjudicated severity is the verdict.** This
holds for every finding from every reviewer, and P3 is not an exception to it:

- The severity that counts is the one **you** adjudicate on evidence, never
  the one the reviewer wrote. That is already how P0 and P1 are handled; the
  scale just makes it explicit at the bottom too.
- **Adjudication alone decides deferral.** The sidecar records what is
  *deferred*, so an entry is owed only for a finding that is both unresolved
  and carried forward: one fixed in place leaves nothing to defer, and one
  adjudicated genuinely cosmetic leaves nothing to carry. What the badge may
  never do is skip the adjudication that decides which of those it is — the
  `P3` on harmon-init#918 was a real parsing defect, so this is an observed
  failure mode, not a hypothetical one.
- A badge **off** the scale, or absent entirely, starts at **at least a P2**.
  A future `P4` is triaged, never dropped for being unrecognized.

Nothing in that depends on which reviewer produced the badge, so no
provenance rule is needed: an under-labelled finding is caught by adjudicating
it, wherever it came from.

**Calibration.** In the guidelines file the fenced scale is followed by a few
short examples of where a P1 badge usually belongs at P2 or P3, and where it
stays P1, because a finder left to the abstract definitions over-badges P1.
They sit outside the fence, so the built-in prompt is unchanged. They reach
the local finder because it sends the whole guidelines file
(`task test:codex-review` checks that they do), and the PR-side reviewers
because they read that file or the rendered copy of its shared block. To
calibrate for your own repository, add examples to the repository-specific
part of that file, after the invariants list and under their own label (a
**Repository calibration.** paragraph, say), not as invariants: the file
treats every invariant violation as at least a P1. Only the shared block is
rendered into `AGENTS.md` and the other reviewer copies, so your own examples
reach the reviewers that read the guidelines file itself, the local finder
included, and not those copies. Like any guidelines edit, they govern reviews
of branches based after the edit merges.

**The mechanism belongs to the integration stage, not to this prose.** How a
cloud finding is answered depends on the surface it landed on, and `AGENTS.md`
is the authority — it carries both procedures, because a repository can answer
`use_codex_review` yes and `use_skills_sync` no, which renders this guide with
no vendored checker at all. Follow whichever of the two applies to your
checkout; nothing below overrides it.

**Where the pinned checker is vendored**
(`.claude/skills/integrate/assets/check-codex-cloud-review.sh`), its exit codes
are the contract. `reserve` comes first, and **any non-zero `reserve` means
post no trigger** — check its status on its own, never through a pipe
(harmon-devkit#1189):

| `reserve` exit | What it means, and what the caller does |
|---|---|
| `0` | Reserved. Re-read the PR's `state,isDraft,headRefOid` (`reserve` makes no GitHub write, so that read is the last thing before the post), then call the broker trigger, which posts and attaches it; do not attach again. |
| `18` | Lagging head: after its bounded wait (`CODEX_RESERVE_HEAD_WAIT_SEC`, default 30s, at most 120s) GitHub still reports a predecessor of the requested head, and nothing was reserved. Re-run `reserve` once; if it exits `18` again, report a blocker. |
| `2` | Refused. When the message names a head change (GitHub reports a head that is not a predecessor of the requested one, or one whose ancestry could not be read), never retry against the same head; the next cycle runs on the head a new dispatch names. Any other exit-2 refusal (a usage error, a closed PR, an unreadable PR) is handled on its own terms. |

After the trigger is attached, `check`'s exit codes are the contract:

| Exit | Status | What it means, and what the caller does |
|---|---|---|
| `0` | `clean` | Terminal-clean for the exact head. Proceed. |
| `10` | `findings` | Adjudicate. Inline-raised findings carry `unanswered[]` — every unanswered bot thread on the head, across **every** review that posted one. |
| `11` | `pending` | No terminal evidence yet, inside the window. Keep polling. |
| `12` | `retry` | Attempt 1's window elapsed. One re-trigger with `--attempt 2`. |
| `13` | `escalate` | Both windows elapsed. Stop; escalate. |
| `14` | `pr-not-open` | GitHub answered MERGED/CLOSED. Terminal for the whole stage — never wait, re-run, or re-trigger. |
| `15` | `quota-exhausted` | The reviewer *answered* that its code-review usage limit is spent. Terminal; never clean, never findings. Report the blocker with the reset time where the reply carried one. `reserve --attempt 2` is refused, so the one bounded retry is not spent on a reviewer that already said no, and so is a fresh `--attempt 1` on the same head — the commit stays un-reviewable through this checker until a push moves the head, or an operator removes the cycle state file at `$(git rev-parse --git-path integrate-codex/<owner>/<repo>/<n>.json)` (`reap` deliberately keeps state for an open PR, and there is no `release` subcommand, so removing that file is the route). A safe recovery route is carried in harmon-devkit#1115. |
| `16` | `transient-read` | An evidence **read** failed. This says nothing about the reviewer: repeat the *read*, never the reviewer cycle. The readiness gate reports it as `codex-transient-read` (indeterminate with the reason), never `codex-not-clean`. |
| `2` | `indeterminate` | Malformed, changed head, usage error, or an unclassifiable verdict. |

`15` and `16` are additions (harmon-devkit#1050, children #573 and #508);
every older code keeps its exact meaning, so a caller pinned to the earlier
contract still reads every code it knew.

**Terminal-clean forms.** `AGENTS.md` § "Who decides, and what is delegated"
names three, and there are three: a clean review or top-level comment whose
`Reviewed commit:` names the head, a fresh 👍 on the exact trigger, or
adjudicated findings naming the head. § "Second-Model Review" carries a
**proposed** fourth — the Completed row in the connector's rolling "Codex
Review Summary" comment (harmon-devkit#718) — which is **not implemented**: an
implementation was split back out for deriving a head by parsing markdown, and
is carried in harmon-devkit#1117. Do not expect a head to go clean from that
row.

Clean comment receipts may start with the exact line
`<!-- codex-review-receipt:v1 -->` (with surrounding blank lines), followed by
the existing clean sentence. The checker removes only that leading wrapper;
actor, freshness, Reviewed-commit binding, severity badges and trailing-prose
checks still apply to the original evidence. Unknown marker versions and
markers after other content do not supply a clean verdict. Legacy unmarked
receipts still work. This normalization is shared by legacy and
`--finder codex-cloud` cycles; the registry's `clean_verdict` remains the
sentence, and the readiness gate rechecks the same classifier.

**Two shapes that are neither clean nor findings.** A **self-fix summary** —
an unbadged report from the bot describing a fix *it* made, in a thread or as
a top-level comment — is informational (harmon-devkit#675); a badged follow-up
still blocks. Informational means the body states **nothing but** the bot's own
work: every non-blank line a heading, a bold-only label, or a list item, plus a
recognized self-work marker. Anything else is `findings`, which is safe
precisely because `settle`'s domain is *what `check` blocks on* rather than
*what carries a badge* — so a body misread as a finding costs one recorded
disposition instead of stranding the head. And a badged comment carrying no
`Reviewed commit` line of its own **blocks** (`findings`, exit 10) until it is
settled by comment id — every undisposed one blocks, oldest cited first.
"After the trigger" means **by comment id**, not by any timestamp: a badge
blocks when its id exceeds the head's *first* trigger id, which is recorded at
the first `attach` and never rebased by a second attempt or a reconstruction.
Ids are monotonic, so there is no window, second, or edit to get wrong — five
consecutive review rounds each closed one leak in a timestamp bound and each
left another, and the clock came out. The **documented boundary** of that
trade: a comment that pre-existed the first trigger and is later edited to add
a badge is not covered, because its id is below the boundary and no id
ordering can see the edit. Nothing is parsed out of the body either: the cycle
is pinned to its reserved head. And while the bot's 👀 is still on the current attempt's trigger,
the attempt window **extends** to a hard ceiling of 30 minutes from the
trigger rather than returning `12`, because the window exists to bound a
reviewer that is not working (harmon-devkit#655). A 👀 that vanished with no
result, or one still there past the ceiling, ends the attempt as before.

Two further things about the checker are worth knowing because they are not
symmetric:

- An **inline** finding is classified independently of its badge and is
  answered by a trusted in-thread reply, so an inline cloud P3 is on the
  ordinary reply path with everything else.
- A finding stated **outside** an inline thread has no reply linkage, so
  `settle` is the route: it records the disposition locally, against the
  cycle's own state. Its domain is *what `check` blocks on* — every body whose
  verdict is `findings` — rather than *what carries a badge*, so an unbadged
  body the classifier reads as a finding stays answerable instead of stranding
  the head. A target that names no commit of its own binds by comment id to
  the head the cycle already reserved; one that names a different commit is
  still refused. So a non-inline cloud finding at any severity, P3 included,
  can be declined with reasoning or filed as follow-up rather than reporting
  `findings` forever — the earlier limitation here (only `p[0-2]` badges were
  settleable, leaving an unfixed non-inline P3 with no recorded resolution and
  the PR stuck in draft) is gone, and evanharmon1/harmon-devkit#530 tracked
  exactly that.

**Where it is not vendored**, that limitation does not exist to work around:
`AGENTS.md`'s checker-absent procedure governs, and a non-inline finding is
answered and its disposition recorded on the pull request in the ordinary way.
Do not import the paragraph above into that configuration — leaving a PR draft
indefinitely over a `settle` call your checkout has no way to make would be
the wrong reading.

P2s are **reported, adjudicated, and deferred**, never suppressed: they carry
to the PR-integrate stage, where they are fixed, declined with reasoning, or
filed as follow-up issues. That keeps the expensive local loops focused on
what actually blocks a merge, without losing the smaller findings.

The deferral needs somewhere to land. These tasks run **locally** — their
output lives in a terminal and nowhere else — and the cloud reviewer reposts
only high-priority findings, so a deferred P2 that is not written down is
gone. Write each one into the **PR description** under a
`## Deferred findings` heading, as an unchecked task-list item:

```markdown
## Deferred findings

- [ ] scripts/foo.sh:42 — P2: retry loop has no upper bound
```

On a run with a run record, the renderer owns `## Deferred findings`, and a
deferred P2 the record does not hold goes under
`## Unrecorded deferred findings` instead; the heading above is for runs
without a record.

Both tasks run before `gh pr create`, so write each finding down the moment
you defer it, in the git directory rather than the worktree:

```bash
note="$(git rev-parse --git-path \
  "deferred-findings/$(git branch --show-current)")"
mkdir -p "$(dirname "$note")"
cat >>"$note" <<'DEFERRED'
- [ ] scripts/foo.sh:42 — P2: retry loop has no upper bound
DEFERRED
```

One file **per branch**: an ordinary clone switches branches in place, so a
single shared sidecar would let branch B's PR absorb branch A's findings — and
then delete A's only copy when it clears the file. The branch name is used as
a path rather than flattened, so `feat/x` and `feat-x` stay distinct — and
without an extension, so `foo` cannot block `foo.md/bar`. That makes the
sidecar tree mirror git's ref namespace, which already forbids one live
branch from being a path prefix of another.

The **quoted** heredoc delimiter is load-bearing: findings routinely quote
code with backticks or `$(…)`, and inside a double-quoted string the shell
would run it. Quoting disables expansion, not termination — so pick a
delimiter the finding text cannot contain.

Check the file before appending: an unchanged P2 is unchanged code, so it comes
back every remaining round and again in the next stage — deferring it does not
silence it. Add it once, matching on location and substance rather than exact
wording.

Move the list into the PR description when you open the PR, then delete the
file — and sweep the tree for strays while you are there:

```bash
ls -R "$(git rev-parse --git-path deferred-findings)"
```

Renaming or deleting a branch strands its notes under the old name, where
nothing looks for them again. Account for every file the sweep shows: adopt an
orphan if it belongs to this work, otherwise leave it and mention it. One
command beats rename-migration logic that would need its own correctness
argument. The location is deterministic, so a later session finds it the same
way, and `git status` never sees it — a note left in the *worktree* would be
worse than none, because a dirty tree puts it in the next bare
`task challenge`'s scope: a file of open findings, handed to the reviewer as
part of the change to adjudicate.

The integrate stage settles every entry and ticks it off in the body as it
goes, so the checkbox — not anyone's memory — is what says whether a finding
is still open. The PR is not ready for review while an unchecked entry remains.
AGENTS.md ("Dev Loop") carries that obligation, so it holds even where the
optional `/integrate` skill that automates it is not installed.

Note that the automatic stop-gate is not on this scale — the plugin's Stop
hook uses its own notion of a material finding and may BLOCK on a P2.
Adjudicate it; never disable the gate to get past a BLOCK.

## Troubleshooting

- **`codex` not found** — install per Setup; on Linux/devcontainers use the
  npm install (the Homebrew `codex` cask is macOS-only).
- **Auth expired** — `codex login status`, then `codex login` (or
  `codex login --device-auth` without a browser).
- **`/codex:*` commands missing in Claude Code** — trust the folder so the
  repo-declared plugin installs, or install manually (Setup step 4), then
  restart Claude Code.
- **Gate toggle "plugin not installed"** — the `codex:gate:*` tasks drive the
  plugin's own runtime under `~/.claude/plugins`; install the plugin first
  (Setup step 4).
- **Gate enabled but nothing happens** — `task codex:gate:status`; remember
  the flag is per workspace path (worktrees toggle separately) and fails open
  when Codex is unavailable.
- **Nothing to review** — the resolved target is empty, so the run refuses
  (exit 1) instead of asking Codex to review nothing; the message names the
  condition and the way out. Reaching it from `task challenge` with no flags
  means a clean tree with no commits beyond the base. Reaching it from
  `--base <ref>` usually means the work is still uncommitted — drop the flag
  to review both halves, or use `--uncommitted`.
- **Could not resolve a base to review this branch against** — no
  `origin/HEAD` and no local `main`/`master`, or the detected base shares no
  history with `HEAD` (exit 2). It refuses on a dirty tree too, rather than
  quietly reviewing the worktree alone: which commits are missing is exactly
  what cannot be determined, and a partial review that exits 0 reads as a
  clean pass. Fix the cached ref (`git remote set-head origin --auto`), name a
  base with `--base <ref>`, or say the worktree really is the whole target
  with `--uncommitted`.
- **A captured log is enormous, and the verdict is buried** — the CLI logs
  some errors with the entire API response inlined, so one line can run to
  hundreds of kilobytes and a retry loop repeats it. `codex-review.sh` bounds
  each **stderr** line to `CODEX_REVIEW_MAX_STDERR_BYTES` (default 1024) and
  marks what it cut; stdout, where the verdict is, is never filtered. Set the
  variable to `0` to capture a payload in full when debugging the CLI itself.
  A recurring dump usually means the CLI is older than the API it is talking
  to — compare `codex --version` against the version your devcontainer image
  ships, and rebuild or pull a newer image if it lags.
- **`WARNING: Codex reasoning effort mismatch`** — after every Codex run,
  `codex-review.sh` prints
  `Codex reasoning effort: requested=… effective=… source=… matched=…` on
  stderr, right after this warning when there is one. Started through `task`,
  which groups the output, both come on stdout. `effective` is what Codex's own
  start banner reported, or `unknown` when the banner gave no single usable
  value. The review skill copies the line into the record of an orchestrated
  pass and treats a pass without it as blocked, so keep it when you capture a
  run. Codex can quote an older such line, so the last line that begins with
  `Codex reasoning effort:` counts. A mismatch only warns and never changes the
  exit status; the next entry covers the usual cause.
- **A requested `-c` override is silently ignored, and the run header shows a
  different value** — if this repo ships the devcontainer, it installs two
  Codex config layers, and only one of them is overridable:

  | File | Layer | Overridable? |
  | --- | --- | --- |
  | `/etc/codex/config.toml` | system **defaults** (`codex-system-config.toml`) | yes |
  | `/etc/codex/managed_config.toml` | legacy MDM **requirements** (`codex-managed-config*.toml`) | **no** |

  Every key in the managed layer is a hard requirement: it outranks `-c`,
  `~/.codex/config.toml`, and a trusted project `.codex/config.toml` alike,
  without logging that it overrode anything. The explicit `-m` flag was the
  one model override that still took effect, which is why a pinned `model`
  looked half-working rather than plainly broken. That is
  deliberate for `sandbox_mode` and `approval_policy`, which nothing should be
  able to relax — and it is why model, reasoning effort, the project-doc
  budget, and the TUI status line live in the defaults layer instead. Pinning
  reasoning effort in the managed layer makes every worker dispatched at a
  higher effort silently run at the pinned one.

  The runner uses `--effort` when the installed review command advertises it
  and falls back to `--config model_reasoning_effort=…` on older versions.

  Read the run header rather than trusting the request — it reports what the
  run will actually use:

  ```sh
  # 2>&1 is load-bearing: codex exec writes the run header to stderr and only
  # the assistant's reply to stdout, so a stdout-only pipeline prints nothing.
  codex exec --effort xhigh --skip-git-repo-check \
      'Reply with exactly: ok' 2>&1 | grep -iE '^model:|reasoning effort'
  ```

  If the header disagrees with what you asked for, read the **live** file the
  container is actually using — not the checkout:

  ```sh
  grep -nE '^[[:space:]]*"?(model|model_reasoning_effort)"?[[:space:]]*=' \
      /etc/codex/managed_config.toml
  ```

  Any hit there is the cause. `task test:devcontainer:permissions` checks the
  repository's copies and will not catch this on its own: a container built
  before the split keeps the old `/etc/codex/managed_config.toml` no matter what
  the checkout says, so the check passes while the running container still pins
  the effort. Rebuild the container once the files are right.
  The wrapper accepts `low | medium | high | xhigh | max | ultra`.
  A 2026-11-14 probe on `gpt-6.1-sol` confirmed that Codex CLI accepted
  `max` and `ultra`: each printed its run header and returned a reply.
  The API refused `minimal`: "Unsupported value: 'minimal' is not supported
  with the 'gpt-6.1-sol' model. Supported values are: 'low', 'medium', 'high',
  'xhigh', and 'max'." The models cache lists `ultra` on 6 of 10 models and
  `minimal` on none. This proves **acceptance**, not take-effect; take-effect
  remains unproven and tracked by #1847.
