# Security, Permissions & Secret Strategy

How **Harmon DevKit** handles identity, permissions, and secrets. Keep this
current — it is the reference for "where do secrets live and who can do what".

> TODO: fill in the project-specific details below as the threat model firms up.

## Core principles

- **Least privilege.** Every token, account, and workflow gets the narrowest
  scope that still works.
- **Secrets via 1Password.** Local env comes from **1Password Environments**
  (a virtual `.env` mounted over a UNIX pipe — never written to disk or git) or
  `op run`/`op inject`; CI reads from GitHub Actions secrets.
  Devcontainer secrets are `CLAUDE_CODE_OAUTH_TOKEN` and
  `AGENT_DECK_TELEGRAM_KEY` in both profiles, `GH_TOKEN` in the bot profile only,
  `TS_AUTHKEY` in the dev profile only, plus the
  alt-model provider keys (`KIMI_API_KEY`/`MOONSHOT_API_KEY`, `DEEPSEEK_API_KEY`,
  `ZAI_API_KEY`, `QWEN_API_KEY`) when opted in — see
  [../guides/devcontainers.md](../guides/devcontainers.md).
  TODO: list the 1Password vault/items this project uses.
- **Auditable changes.** `main` is protected; changes land via reviewed PRs
  (see [branch-protection.md](branch-protection.md)).

## Security scanning: SAST, SCA, secrets & audits

Scanning is layered across a few axes. GitHub-hosted CodeQL is the preferred SAST
engine where it is free: public repositories with a supported generated
workflow. Semgrep Community Edition (CE) is the free CI fallback for private
repositories and for profiles without a CodeQL workflow.

| Axis | Catches | Default tool | Where it runs |
|---|---|---|---|
| **SAST** — flaws in *your own code* | injection, XSS, SSRF, path traversal, crypto/auth misuse | **Semgrep CE** | CI and `task security:sast`; this profile has no generated CodeQL workflow |
| **SCA** — CVEs in *dependencies* | vulnerable third-party packages | **Dependabot alerts** + **`task security:audit`** | Dependabot continuous; audit in the CI `security` job + `task security` locally |
| **Secrets** — committed credentials | keys, tokens, certs, `.env` | **gitleaks** (`task security:secrets`) | pre-push git hook + CI `security` job |
| **IaC** — insecure infrastructure | open security groups, public buckets, … | **checkov** (`task lint:terraform:security`) | CI `check` job + `task check` locally (Terraform repos) |
| **Freshness/remediation** — stale or vulnerable dependencies | a widening exposure window | **Renovate** (`minimumReleaseAge: 3 days`, Dependabot-alert remediation enabled) | continuous update and vulnerability-fix PRs |

The repository-class policy is:

| Repository class | Standard |
|---|---|
| Public, CodeQL-supported | CodeQL + Dependabot alerts/Renovate + gitleaks; no Snyk by default |
| Selected important public | Optionally add Snyk Free as a scheduled SAST/SCA second opinion; private-test quotas do not apply to public repositories |
| Private | Semgrep CE is the dependable free CI SAST baseline; keep Snyk Free manual/local by default because its Organization-wide quotas can stop scans mid-month |
| Important private | Consider paid GitHub Code Security/private CodeQL and/or paid Snyk, then decide whether per-PR scans should be merge-gating |
| Qualifying public OSS | Consider Snyk's [Secure Developer Program](https://snyk.io/open-source/) for full entitlements without usage limits |

- **`task security`** is the portable free local baseline: `security:sast`
  (Semgrep CE) + `security:secrets` (gitleaks) + `security:audit` (the
  package-manager audit). It does **not** run Snyk.
- **CI routes SAST by visibility** instead of running duplicate engines:
  this profile has no CodeQL workflow, so Semgrep CE runs for both public and
  private repositories.
- **`task setup:github`** turns on the GitHub-native layers: Dependabot alerts,
  and Private Vulnerability Reporting when the repository is public; the branch
  ruleset makes `verify` + `security` required checks. See
  [../CHECKLIST.md](../CHECKLIST.md).
- Which tools apply depends on the stack: SAST/SCA need code + a manifest (web/app,
  or Python for iac); IaC scanning is Terraform-only.

Semgrep CE is useful, open-source, and runs without a hosted account, but it is
not CodeQL-equivalent: its community analysis is principally intraprocedural
and normally has shallower data-flow coverage than CodeQL or commercial engines.
It is the private-repository floor, not a claim of full vulnerability coverage.

### Semgrep is the SAST baseline

CodeQL is deliberately omitted for this profile. The build workflow runs Semgrep
CE for public and private repositories. If the repository later gains a
CodeQL-supported application stack, set `use_codeql=true`, select its
first-party `codeql_languages`, turn off GitHub's CodeQL Default setup
(**Settings → Advanced Security → CodeQL analysis**, or
`gh api --method PATCH repos/OWNER/REPO/code-scanning/default-setup -f state=not-configured`),
and re-apply the template for public coverage or for paid private GitHub Code
Security coverage (then, if Default setup had disabled an existing CodeQL
workflow, re-enable it via **Actions → CodeQL → "Enable workflow"** or
`gh workflow enable codeql.yml`).

### Dependency monitoring and update ownership

Dependabot **alerts** are free for public and private repositories and are the
continuous GitHub advisory feed. Renovate owns routine dependency update PRs and
alert-remediation PRs (`vulnerabilityAlerts.enabled=true`). Do not add a
`dependabot.yml`: Dependabot update PRs would compete with Renovate. The
package-manager audit remains in CI as an immediate provider-independent check.

Detection runs on two feeds with **different reach**, and the difference decides
what each is good for:

- `vulnerabilityAlerts` reacts to GitHub's Dependabot alerts, which read the
  dependency graph and therefore reach **transitive** packages — where nearly
  every advisory that actually bites a lockfile lives — wherever GitHub's
  dependency graph extracts transitive dependencies for that ecosystem, which
  for a committed `pnpm-lock.yaml` / `uv.lock` it does. Ecosystems and manifests
  outside that support resolve to direct dependencies only, so confirm the
  graph before relying on the reach. It produces
  nothing when Dependabot alerts are switched off for the repository, and being
  switched off is invisible from the config, which still reads `enabled=true`.
  Verify the feature itself, not the config: `gh api
  repos/<owner>/<repo>/vulnerability-alerts` returns `204` when enabled and
  `404` when not. Read that `404` carefully — the endpoint needs
  Administration-read, which the machine-user PAT deliberately omits, so an
  under-privileged token returns `404` as well. Check it with an admin-capable
  credential, or read the state from Settings → Advanced Security instead.
- `osvVulnerabilityAlerts=true` queries `osv.dev` independently of repository
  visibility and of any GitHub Advanced Security setting, but Renovate
  [surfaces OSV alerts for **direct dependencies only**](https://docs.renovatebot.com/configuration-options/#osvvulnerabilityalerts).
  It is a second feed for first-party dependencies, **not** a fallback for
  transitive ones.

So a repository with Dependabot alerts disabled has no continuous transitive
Renovate feed, whatever `renovate.json` says — nothing there will open a
remediation PR for a transitive advisory. Enabling the Dependabot alert feed is
what closes that gap; OSV narrows the direct-dependency window alongside it.

Two other checks can also surface a transitive advisory, and neither replaces
the feed. The package-manager audit in CI is PR-triggered, so it reports when
somebody next opens a PR rather than when the advisory is published — which is
exactly how a batch of unrelated advisories turns up inside somebody's docs
change.
A scheduled Snyk SCA scan (`snyk_scan_schedule` is `weekly`
here, see below) runs on its own clock, but it needs `SNYK_TOKEN` configured to
run at all.

**Do not assume any of these three reach your whole dependency tree.** Each
one's depth is a property of the specific ecosystem, manifest, and vendor plan
in play, not of the setting being switched on — GitHub's graph extracts
transitive dependencies for some ecosystems and not others, and Snyk gates some
of its own package-manager support behind plan tier and preview flags (its `uv`
support, for one, requires an Enterprise plan with the uv Preview feature
enabled, so a Python project on the free posture gets far less than the setting
implies). Establish the real depth for the stack you actually ship, per tool,
and treat a green run as evidence only for what you confirmed it inspects.

### Snyk second opinion and scheduling

Snyk is not installed by default and is not part of `task security` or required
PR CI. The explicit `task security:sast:snyk` (`snyk code test`) and
`task security:sca:snyk` (`snyk test --all-projects`) targets provide
manual/local second-opinion scans. Every detected dependency manifest can
consume a separate Snyk Open Source test on a private repository.

The Copier answer `snyk_scan_schedule` controls the optional workflow:

- `off` (default) — no workflow; keep `SNYK_TOKEN` local;
- `weekly` — quota-aware advisory scans, appropriate for a selected repository;
- `daily` — intended for public repositories or an accepted unlimited OSS
  project, not the ordinary private Free-plan posture.

This repository kept the default `off`, so no Snyk workflow or Actions secret is
needed. Re-render with `weekly` or `daily` only after deliberately selecting the
repository for scheduled defense in depth.

Scheduled and local CLI tests draw from the same private-repository allocation.
Weekly is the conservative cadence. Daily Snyk Code alone is about 30 tests per
repository per month, before manual tests, and SCA multiplies by the number of
manifests. The scheduled workflow is intended primarily for selected important
public repositories because Snyk's private-test limits do not apply there. A
private repository may deliberately choose weekly after estimating
Organization-wide usage, but the standard remains Semgrep CE in CI plus
occasional local Snyk. Dependabot already monitors dependency advisories
continuously, so weekly Snyk is normally enough for a second opinion.

No Snyk GitHub App is needed for local or scheduled CLI scans. Leave it off on
ordinary repositories. If installed, its PR checks (commonly
`code/snyk`/`security/snyk`) are not required by the branch ruleset; remove the
repository from the integration to eliminate them.

### Paid escalation for a high-consequence product

Choose paid controls based on the capability the product needs:

- **GitHub Code Security** supplies private-repository CodeQL and keeps findings
  and remediation in GitHub.
- **Paid Snyk** can be an alternative or a second SAST/SCA opinion, especially
  when dependency-license policy, reachability, or vendor reporting matters.
- **GitHub Secret Protection** adds server-side secret scanning, push protection,
  and governance. Gitleaks remains useful locally and in CI but does not block a
  secret before it reaches GitHub in every client/path.

DAST, tenant-isolation tests, and container/image scanning are separate,
application-specific controls. A deployed web application should evaluate them;
a library or docs repository usually should not.

## Claude Code permission prompts: what the merge guard approves

`.claude/hooks/git-merge-guard.py` is the PreToolUse(Bash) guard for the host
and dev postures. It returns `ask` for merges, pulls and pushes it cannot place
on a feature branch, and no opinion otherwise. Its one approval is `allow` for
a `gh api` call **proved** read-only up front, so a lane's read never waits on
a prompt nobody can answer. The proof is a closed grammar, not a list of bad
variants: the raw text is exactly one simple command (`gh api` plus plain or
quoted arguments, so no control keyword, grouping, `&`, `;`, pipe or assignment
prefix can occur), no `GH_HOST` naming another host and no enterprise token in the
environment, a literal relative REST path of letters, digits and `._/-` (plus a
query string; gh's `{owner}`/`{repo}` placeholders expand from `GH_REPO`, so any
brace gives no opinion), GET or HEAD, and only `--paginate`, `--slurp`, `-i`,
`--include`, `--silent`, `--cache`, `-X`/`--method GET|HEAD`, an `Accept` header
and a `--jq`/`-q` filter made only of path expressions (`.[] | .number`; a jq
program such as `env` or `input` could print the environment, so none is accepted). Fields, `--input`, `--hostname`, URLs, `graphql`, any other
header, pipes, redirects, expansions, comments, wrappers and compounds fall
outside it and keep the normal permission flow.

- **Precedence.** A hook `allow` never overrides a settings `ask` or `deny`
  rule, and the guard decides its merge and push asks first. The bot and agent
  postures run no guard, so they gain nothing.
- **Blast radius.** A prompt-free read can return anything the token may
  read through the REST API, and can encode data in the request path. It cannot
  write, and no allow rule was widened.
- **Accepted limitation (maintainer decision, 2026-11-10).** The hook checks
  `GH_HOST` and the enterprise-token variables in its environment but does not
  resolve gh's own configuration (a sole host in `hosts.yml`, an `api_host`
  override), because command text cannot prove gh's effective destination and
  parsing that configuration inside a security hook adds more risk than it
  removes. On a machine whose gh is configured for another host, the read goes
  to that host with that host's own credential: per
  [`gh help environment`](https://cli.github.com/manual/gh_help_environment),
  `GH_TOKEN`/`GITHUB_TOKEN` apply to github.com and `ghe.com` subdomains, and
  `GH_ENTERPRISE_TOKEN` to a GitHub Enterprise Server host. It is still one GET
  or HEAD, so it cannot write.
- **Rollback.** Revert the `gh_api_proved_read` call in `main()` (or the whole
  change); every `gh api` call then returns to the normal permission flow.
- **Not approved by design.** `git merge --ff-only <full OID>` on a feature
  branch is silent in the guard and still follows the normal rules; sandbox
  escapes (`excludedCommands`, `allowUnixSockets`) are never shipped in project
  settings. [Herdr guide](../guides/herdr.md#sandbox-and-permission-settings-maintainer-step)
  has the orchestrator's launch-time snippet.

## Bot devcontainer: fail-closed non-interactive policy

The bot profile's Docker container is its isolation boundary, so every agent
harness installed in it is meant to run without per-action prompts. That
declared policy and its *effective* runtime state diverged once in the wild —
a bot container reported Codex's managed `sandbox_mode` as `workspace-write`
with approvals required, instead of the intended
`danger-full-access`/`never` (harmon-init#1137) — because four independent,
ad hoc scripts implemented it with no shared enumeration and nothing to
verify the applied value actually matched. `.devcontainer/scripts/
bot-autonomy.sh apply|verify`, keyed by `agent-registry.json`'s harness
slugs, replaces that with one dispatch point:

- **`apply`** (bot `post-create.sh`, after the shared setup and the
  Antigravity compatibility installer) writes every installed, covered
  harness's bot policy and exits non-zero on any module failure, so
  `postCreateCommand` fails visibly rather than continuing past a broken
  write.
- **`verify`** re-reads each harness's *effective* runtime configuration —
  never the file `apply` wrote — so a bug in `apply` cannot make its own
  `verify` agree with it. It runs again at the end of post-create and, on
  every container start, in bot `post-start.sh` **before** the shared
  `post-start-common.sh` script's Agent-Deck conductor-start block: a
  drifted policy blocks the conductor from starting rather than letting an
  autonomous session run for the rest of its lifetime against a bad
  configuration.
- **CI** (`.github/workflows/devcontainer-build.yml`) runs `verify` against
  the built bot image via `docker exec`, so the same check that gates
  container creation also gates the PR that changed it.
- Every registered harness slug resolves to exactly one of a **module**
  (the harness has an installed executable and a real boundary — Claude
  Code, Codex CLI, Antigravity, OpenCode, Copilot CLI, pi, oh-my-pi
  today), an **alias** to another
  slug's module (the six `claude-code-*` provider-rewired variants share
  `claude-code`'s boundary), or an **`unsupported`** entry naming a reason
  and the executable to watch for. A slug in none of the three fails a unit
  test (`task test:bot-autonomy`, unconditionally part of `task verify`); an
  `unsupported` slug's named executable turning up **installed** fails
  `verify` exactly like an uncovered slug, regardless of the reason it was
  unsupported — there is no exemption that survives installation.
- A harness whose autonomy is gated behind a Copier option (Antigravity,
  via `use_antigravity_cli`; Copilot CLI, via `use_copilot_cli`) still gets a real module — never
  `unsupported` — because the harness is installed in the image regardless
  of the answer. The option selects the module's *policy* (`autonomous` or
  `disabled-by-option`, both a verified state), not whether the module
  exists. Every verbatim, template-twinned script that needs the answer
  reads it from exactly one place: a rendered
  `containerEnv.HARMON_BOT_AUTONOMY_<HARNESS>` marker the `devcontainer.json`
  twins set from the Copier answer — never `copier.yml`/
  `.copier-answers.yml` introspection, since a verbatim twin ships identical
  bytes to every generated repo regardless of that repo's answers.
- **Copilot CLI**'s autonomous state is two things together, both
  bot-profile-only: the rendered `containerEnv.COPILOT_ALLOW_ALL` (the exact
  literal `"true"`, checked as that exact string because that is what
  Copilot's own documented contract honors) and a `~/.local/bin/copilot`
  wrapper injecting `--allow-all`. The wrapper is not redundant with the
  variable: `COPILOT_ALLOW_ALL` is documented as the equivalent of
  `--allow-all-tools` alone, leaving path verification and URL access gated,
  while `--allow-all` covers all three dimensions. `apply` never writes the
  variable — a container-wide value is fixed by `containerEnv` before any
  lifecycle script runs — it validates it and fails loudly on a
  marker/environment inconsistency rather than installing a wrapper over an
  environment that will not back it. The disabled state renders the explicit
  literal `"false"` rather than omitting the key: the bot profile also loads
  `devcontainer.env` via `--env-file`, `init-env.sh` does not manage that
  variable, and `containerEnv` outranks `--env-file` only for a key it
  actually specifies. Neither the variable nor its marker is rendered into
  the **dev** profile at all, in either state — Copilot honors that variable
  in whichever profile sets it, so rendering it there would silently make a
  human's own interactive session allow-all. `verify` additionally fails,
  naming Copilot, when `~/.copilot/settings.json` sets
  `permissions.disableBypassPermissionsMode` to `"disable"` **and** the
  option is on: that key neuters every allow-all mechanism regardless of
  what `apply` wrote, and it is an administrator control this module
  surfaces rather than overrides.
- **pi** is the deliberate exception: its `apply` writes **nothing**, in
  either profile. pi's non-interactive modes never prompt for trust
  regardless of the setting, so the bot already reaches a no-prompt state
  unmodified; what trust would additionally grant is loading a repository's
  own `.pi/` resources, which per pi's docs includes *executing project
  extensions*. pi keys trust decisions by canonical directory path with no
  content or commit authentication, so a global `defaultProjectTrust:
  "always"` (trusts every repository the installation is ever pointed at)
  and a workspace-scoped `~/.pi/agent/trust.json` entry (survives an
  untrusted branch checked out into the same path; extends to anything
  nested underneath it) were both reviewed and rejected as unsafe defaults.
  The accepted cost is a capability gap, not a security one: headless pi
  sessions silently skip project `.pi/` resources. `verify` still fails
  closed on **either** surface — `defaultProjectTrust: "always"`, or any
  trusted saved decision anywhere in `trust.json`, applicable to the current
  workspace or not, since that volume outlives the check.
- **oh-my-pi** sets `tools.approvalMode: yolo` in `~/.omp/agent/config.yml`,
  written explicitly rather than relying on the harness's own schema
  default, and verified against the **resolved** value (`omp config get
  tools.approvalMode --json`, run from the workspace) because a
  project-level `<cwd>/.omp/config.yml` overrides the global file — the same
  layering reason OpenCode's `verify` reads its resolved config.
- Antigravity's, OpenCode's and oh-my-pi's policy files live on named volumes
  that outlive a container rebuild, so each module records the pre-`apply` value
  and offers a `restore` mode — reverting this mechanism's own code does
  not undo a value already written to a persisted volume.

See [../guides/devcontainers.md](../guides/devcontainers.md) for the
per-harness mechanics.

## Agent devcontainer: the unattended posture

The **agent** posture (`.devcontainer/agent/`, marker
`FOREMAN_DEVCONTAINER=agent`) is for an agent that runs where nobody watches —
a third-party cloud VM, or work on untrusted input. Untrusted input enters it
as data (issues, diffs, pull request content); the devcontainer definition
must come from a trusted checkout (the default branch or a reviewed ref),
because `initializeCommand` runs checkout code on the host for every profile.
It is **never looser than bot on any axis**; the decision and every "not" are
in harmon-init's
[three-posture ADR](https://github.com/evanharmon1/harmon-init/blob/main/docs/decisions/2026-09-29-agent-posture-three-posture-model.md).
The security contract, by layer:

- **Harness policy — one source.** `.devcontainer/config/agent/` holds the
  agent Claude managed settings (auto mode, `disableBypassPermissionsMode:
  "disable"`, `allowManagedPermissionRulesOnly`, an explicit dev-loop allow
  list that includes `gh pr merge`, deny rules for
  release/admin/secrets/workflows/force-push (argument patterns, defence in
  depth; see [the agent posture](https://github.com/evanharmon1/harmon-init/blob/main/docs/architecture/remote-environments.md#the-agent-posture))/pushes to
  `main`/`op`/`.env*`/the egress-tamper commands, and no `ask` rule) and
  the agent Codex managed config (`workspace-write`, never
  `danger-full-access`, approval `never` — its sandbox is the criterion, and
  it carries no command-level deny list).
  Neither the bot nor the agent posture carries a merge guard: in either
  profile, a PAT with `pull_requests: write` can merge any approved PR whose
  required checks are green. The "Protect Main" ruleset — code-owner
  approval plus the required status checks — is the only boundary on what
  reaches `main`.
  In the agent devcontainer, `.devcontainer/agent/agent-autonomy.sh apply`
  installs both at create and refuses every other harness, and `verify`
  re-checks at every start. The remote bootstrap runs both with
  `--platform-vm`, which installs and verifies the two files but refuses no
  harness — a recorded delivery gap on platform VMs; see
  [How each platform receives the agent posture](https://github.com/evanharmon1/harmon-init/blob/main/docs/architecture/remote-environments.md#how-each-platform-receives-the-agent-posture).
  `scripts/test-agent-profile.sh` (in `task verify`) fails on a second copy,
  on an agent allow rule bot does not grant or bot denies, on an `ask` rule,
  and on Codex `danger-full-access`.
- **Credentials — fail closed.** `init-env.sh --profile agent` admits only
  `AGENT_GH_TOKEN`, `CLAUDE_CODE_OAUTH_TOKEN`, and the disclosed opt-in
  provider keys, and stops the build on anything else. The container blanks
  `GH_TOKEN` and its aliases so the stored agent login is the only GitHub
  credential. No 1Password, no Tailscale, never `ANTHROPIC_API_KEY`.
- **Network — default-deny egress.** `egress-allowlist.sh` installs the filter
  before anything else at create and at every start, and fails the container
  if it cannot. Every such failure leaves the OUTPUT and FORWARD policies
  DROP — a failed iptables install, a refused list at snapshot or apply, a
  failed rule or verify, a missing snapshot — except when iptables itself
  could not be installed: nothing can set DROP then, and the step says so
  (`CRITICAL`). A container whose create or start failed must not be used.
  Post-create snapshots the applier and both lists into a
  root-owned directory, and every start applies that snapshot, never the
  writable checkout. A `0.0.0.0` entry or a CIDR wider than `/16` fails
  closed, whether it is a list line or a range fetched through
  `@github-meta`. Refused destinations are recorded
  (`egress-allowlist.sh blocked`) for the lane report.
- **Docker — none by default.** Never the host socket; Docker-in-Docker only
  through the documented per-repo opt-in (`HARMON_AGENT_DOCKER=dind`), which
  the same egress filter still covers.
- **Residuals — where the boundaries are.** Command-level denies are a
  best-effort first layer for a cooperating harness (Claude Code's rules;
  Codex has none): they are not transitive through repository code —
  Taskfile targets and git hooks, which the agent runs through `task` and
  commits — and pattern matching can miss flag spellings such as bundled
  short flags. Argument-pattern denies are defence in depth. In the agent
  posture, REST reads use `/usr/local/bin/gh-api-read`, which pins the system
  PATH and GET method; raw `gh api` is denied. The boundary for **GitHub
  writes** is the bot's collaborator grants, the agent PAT's scopes (no
  administration, secrets, or workflow) and the branch rulesets (no direct or force push to `main`;
  a merge to `main` needs code-owner approval and green required checks). The
  rulesets do not stop the PAT from merging: once a human has approved and
  the checks pass, its `pull_requests: write` can perform that merge. Its
  `contents: write` lets it create releases and push non-protected branches
  — a fine-grained PAT cannot separate releases from contents. The boundary
  for the **network** is the egress filter; it lives inside the container
  and needs `NET_ADMIN`, and the container user keeps passwordless `sudo`,
  so repository code run with root can lift it. Narrowing `sudo` is tracked
  in [harmon-init#1432](https://github.com/evanharmon1/harmon-init/issues/1432). DNS to
  the configured resolvers stays open. See the ADR's Consequences for the
  full list.

## Two identities: the bot vs the operator

- **AI bot** (`evanharmon1-bot`) — runs in the primary
  devcontainer with a scoped fine-grained PAT (Write, no admin) for its in-container
  git pushes. Cannot push to `main`; the rulesets require code-owner approval
  and green checks for a merge into it, which its `pull_requests: write` can
  then perform once a human has approved — merging stays the maintainer's
  decision. (CI **workflows** authenticate
  separately as the `evanharmon1-ci` GitHub App — see below.)
- **Operator** (you) — the human `dev/` devcontainer and the host, authenticated
  by an ordinary `gh auth login` against your own account. The bot's PAT is
  **absent** from that profile.

Each profile authenticates as the identity it commits as, and neither carries the
other's credential.

### The operator's credential in the `dev/` profile

The `dev/` profile commits as the operator, so it authenticates as the operator.
It carries **no `GH_TOKEN`** — not as tidiness, but because there is no other way
to get this right. `gh` prefers `GH_TOKEN` over any stored credential
unconditionally and exposes no precedence knob, so a bot PAT sitting in a human
container silently wins every `gh` call and, through the credential helper, every
`git push`. Removing it *is* the mechanism. `init-env.sh` evicts a stale value
from the dev env-file on every rebuild, and `scripts/devcontainer-assert.sh`
asserts the absence in both the config and the running container.

Removing `GH_TOKEN` is necessary but not sufficient, and the shortfall is the
quiet kind. `gh` falls through to `GITHUB_TOKEN`, then the enterprise aliases,
then the stored login — so dropping only the first hands the container to
whichever alias happens to be present, still as the wrong identity and with
nothing to show for it. The profile therefore blanks all three aliases in
`containerEnv`, which outranks the env-file and which `gh` reads as unset.

Three consequences worth stating plainly:

- **The ceiling is your own access, not a curated repo list.** A fine-grained PAT
  has exactly one resource owner, so a bot PAT capped the human container at that
  token's selected repositories — every other org was unreachable no matter what
  your account could see. An OAuth login has no such cap. That is the point, and
  also the cost: this container now reaches everything you do.
- **The credential is not persisted.** `~/.config/gh` is on no volume, so a
  rebuild ends the session and you log in again. Deliberate: the container has no
  keyring, so `gh` would store the token as plaintext `hosts.yml`, and persisting
  it would leave a broad, long-lived credential at rest on a docker volume. The
  trade is friction in exchange for nothing at rest. Steps:
  [guides/devcontainers.md](../guides/devcontainers.md).
- **Unattended agents belong in the bot profile.** A human-authed container gives
  any agent running in it your full reach, and an agent can read its own
  container's credentials. Attended work in `dev/`; headless runs in the bot
  container, where the PAT's denials below still apply.

### The bot's fine-grained PAT

Permissions live in
[branch-protection.md](branch-protection.md#bot-account-pat-permissions) — that
table is the source of truth. **Nothing beyond it.** The step-by-step for
creating one is [guides/bot-account.md](../guides/bot-account.md).

**Deliberately denied**, each load-bearing rather than incidental:

- **Workflows** — the bot cannot edit `.github/workflows/`. This is what stops
  the classic escalation: rewrite a workflow, let it run with Actions secrets,
  exfiltrate. It matters more than it looks, because any agent sharing the bot's
  devcontainer can read this token out of the environment — so this one
  restriction is much of what stands between a prompt-injected agent and every
  Actions secret. Assert it; do not assume it.
- **Administration** — no ruleset, settings, or bypass changes. Note the
  consequence: reading a ruleset's bypass actors needs a permission the bot does
  not have, so a preflight check that wants it must use a different identity or
  be dropped.
- **Tailscale and on-demand secret fetch** — the bot profile installs no
  1Password CLI, so there is **no path to pull arbitrary secrets on demand**, and
  no Tailscale, so no tailnet reach. In a Coder-hosted bot workspace, its access
  path is the outbound Coder agent tunnel, gated by Coder login/RBAC and
  recorded in Coder's audit log; the [Bot-profile access from
  Coder](../guides/devcontainers.md#bot-profile-access-from-coder) section
  explains why that keeps the bot away from a second tailnet identity,
  credential class, and access path. Local Docker and Codespaces do not have
  that Coder path, so use their own host/platform access controls. Note what
  this does *not* say: the container is not secret-free. It holds whatever the
  env-file carries. That set is a **property of the 1Password Environment
  behind the env-file** — a convention you maintain, not a guarantee the
  profile enforces. Put a production credential in that Environment and it
  lands in the container, next to the agent.

### Effective access = min(collaborator grant, PAT permissions)

A fine-grained PAT is a **delegation of its owner's access** and can never exceed
it. Two independent layers must *both* allow an operation:

1. **The repo collaborator grant** on the bot account — *per repo*, and where
   granularity actually lives.
2. **The PAT's selected-repo list and permission set** — the permission set is
   **uniform across every selected repo**; there is no per-repo matrix.

So a repo where the bot is a `pull` collaborator stays read-only even though the
PAT carries `contents: write` — the grant caps the token. One PAT can therefore
back a mix of read-only and writable repos.

Two practical consequences:

- **Two levers, different jobs** — picking the wrong one is why this gets
  confusing. To change the *level* on a repo the bot still works (write → read),
  change the **collaborator grant**; a PAT cannot express per-repo levels. To stop
  *this token* reaching a repo while the bot keeps access, remove it from the PAT's
  **selected-repo list**. To revoke the bot entirely, drop the grant — and the list
  entry too, so the token stops carrying reach it cannot use.
- **Adding a repo to the PAT's list is not enough** if the bot has no access to
  it; and granting access is not enough if the repo is not in the list. Both, in
  that order.

### What a leaked bot PAT reaches

Write it down rather than re-derive it under pressure:

- **The selected repos** — at the level each collaborator grant allows, capped by
  the permission table. It can push branches, open PRs, and comment. It **cannot**
  merge `main` unapproved: the ruleset and CODEOWNERS require code-owner
  approval and green checks, though its `pull_requests: write` can perform a
  merge a human has approved — merging stays the maintainer's decision. Nor
  can it edit workflows or change settings.

**Read is cheap; write is the line.** Variables are read-only deliberately:
write could opt a private repository into paid CodeQL or mutate other
security/deployment switches without a PR diff. Public CodeQL does not depend on
`FULL_SECURITY_SCAN` and cannot be disabled through that variable. The read grant
is safe only because GitHub separates Secrets from Variables; if a variable ever
holds something sensitive, read becomes exfiltration. Check when adding a
variable, not forever.

## CI automation identity (GitHub App)

CI workflows that act on the repo as a bot — release-please, the
`claude-*` workflows — authenticate as a
**GitHub App dedicated to this owner**, not a personal access token. **Each
GitHub org (and personal account) gets its own App**, named **`<owner>-ci`** —
for this repo, **`evanharmon1-ci`**. One App per org keeps a leaked key
contained to a single org (no cross-org reach).

One deliberate exception inside the `claude-*` workflows: the claim-lifecycle
label writes (`claim:claude` on and off the target) use the built-in
`GITHUB_TOKEN` under the job's own `issues: write` permission, not the App
token — it stays valid for the whole job (an App token expires in an hour, and
the release runs at the very end) and its writes never trigger another workflow
run. Everything the model does, and every PR it opens, still uses the App token.

Each job mints a short-lived (1h) installation token at runtime via
`actions/create-github-app-token`, reading:

- `CI_APP_CLIENT_ID` — Actions **variable** (this App's **Client ID** — the `Iv…`-style
  string from the App's settings page, NOT the numeric App ID; not secret)
- `CI_APP_PRIVATE_KEY` — Actions **secret** (this App's PEM private key)

Set both once as **org-level** Actions variable + secret (every repo in the org
inherits them); for a personal-account repo, set them per-repo.

> **Free-org caveat:** org-level Actions variables/secrets only reach **private**
> repos on GitHub **Team/Enterprise**. On a **Free** org they resolve to *empty*
> in a private repo's workflows — a silent failure (e.g. an empty
> `TF_VAR_cloudflare_account_id` makes Terraform plan a resource *replacement*).
> On a Free org, set org-wide values **per-repo** instead. Public repos are
> unaffected.

### Creating the `evanharmon1-ci` App (once per org)

Create the App **by hand.** GitHub's app-manifest ("one-click") flow only
finalizes an app through a server-side callback it redirects to, so a static page
can't complete it (it redirects, the one-time `?code=` expires unused, and no app
is created) — there is no working shortcut. The exact permission set is checked in
as [`.github/github-app-manifest.json`](../../.github/github-app-manifest.json) as
a machine-readable reference; mirror it in the form.

1. Open **New GitHub App** — for an org,
   `https://github.com/organizations/evanharmon1/settings/apps/new`; for a
   personal account, `https://github.com/settings/apps/new`
   (**Settings → Developer settings → GitHub Apps → New GitHub App**).
2. Set **GitHub App name** `evanharmon1-ci` (names are globally unique — if
   it's taken, add a suffix; the workflows reference the **Client ID**, not the
   name), **Description** = the `description` from the manifest (optional,
   cosmetic — documents what the App is for), **Homepage URL** = the owner's page
   `https://github.com/evanharmon1` (also required-but-cosmetic — it doesn't
   scope the App to any repo; the App is owner-wide), **uncheck the "Active"
   webhook**, leave **"Expire user authorization tokens"** checked (the default —
   CI uses installation tokens, not the user-to-server tokens this governs), grant
   the permissions in the table below, and choose **"Only on this account"**. Then
   scroll down and click **Create GitHub App**.
3. **Generate a private key** (downloads a `.pem`) and copy the **Client ID**
   (shown at the top of the App's settings page — not the numeric App ID).
4. **Install App** → on this org, **Only select repositories** (not "All").
5. Set `CI_APP_CLIENT_ID` (Actions variable = the App's Client ID) and `CI_APP_PRIVATE_KEY`
   (Actions secret = the `.pem` contents) — org-level for an org, per-repo for a
   personal account. **Set the private key by piping the `.pem` file in, never by
   pasting it** — redirecting the file preserves its newlines, whereas a copy-paste
   into the web UI (or a `gh secret set -b "…"` string) can flatten them and leave
   the key undecodable. `create-github-app-token` then fails at JWT-signing time
   with `error:1E08010C:DECODER routines::unsupported` (or `Invalid keyData`):

   ```bash
   # personal account / single repo:
   gh secret set CI_APP_PRIVATE_KEY --repo <owner>/<repo> < evanharmon1-ci.*.private-key.pem

   # org: set the value once, scoped to the repos that need it now (add the
   # variable the same way). Then finalize/audit repo access in the UI — see below.
   gh secret set CI_APP_PRIVATE_KEY --org evanharmon1 \
     --visibility selected --repos <repo>[,<repo2>] < evanharmon1-ci.*.private-key.pem
   ```

**Set the secrets by hand — don't script it.** Run the `gh variable set` /
`gh secret set` commands deliberately; **key rotation is manual too.**

**Recommended process — the CLI sets the value, the UI owns the repo list.** Set
the value once from the `.pem` file (above), scoped with `--visibility selected
--repos` to whatever repos make sense at the time (selecting them all is fine if
that's the reality). From then on, **finalize and maintain which repos can read
it in the GitHub UI** — org → *Settings → Secrets and variables → Actions* → the
secret → **Repository access**. Editing the list there changes scope **without**
re-entering the value, and the page doubles as a sanity check of exactly who has
access. Don't reach for `--visibility all` as a shortcut: it exposes the key to
every org repo until you narrow it.

Keep list-management in the UI because `gh secret set` is **declarative** — the
`--repos` form *replaces* the secret's value **and** its whole repo allow-list on
every run, so re-running it from a second repo silently evicts the first. The UI
(or `PUT /orgs/{org}/actions/secrets/{name}/repositories/{repo_id}`) is the
non-destructive way to add a repo.

**Why an App, not a PAT:** tokens are short-lived (nothing to rotate yearly), the
App consumes no user seat, permissions are granular, and — unlike the built-in
`GITHUB_TOKEN` — App-token-authored PRs/pushes DO trigger CI (so a release PR's
required checks actually run). Commits the App pushes are attributed to
`<app-slug>[bot]`.

**Required App permissions** — select each of these on the form (the form
pre-checks nothing, **Metadata included**, so set them all explicitly); grant
nothing more:

| Permission | Level | Why |
|---|---|---|
| Contents | Read and write | commits, branches, tags, releases |
| Pull requests | Read and write | open/update the release PR and claude PRs |
| Issues | Read and write | claude comments/labels/updates issues |
| Checks | Read-only | claude-implement watches CI with `gh pr checks`, including on private repos |
| Commit statuses | Read-only | claude-implement reads the status rollup with `gh pr checks` |
| Actions | Read-only | claude-implement reads workflow-run metadata with `gh pr checks`; org project-automation reads CI run results |
| Workflows | Read and write | claude may edit files under `.github/workflows/` |
| Metadata | Read-only | required baseline |

### Blast radius & key protection

Tokens minted at runtime are scoped to **one installation** and expire in ~1h.
Because **each org has its own App and key**, the App private key only ever
reaches **this** org — a key compromise cannot cross into another org. To keep
even the in-org radius small:

- **Install on selected repos**, not "All repositories", to bound what a key
  compromise can touch within the org.
- **Protect `CI_APP_PRIVATE_KEY`**: it lives only in Actions secrets. Never read
  it from workflows that untrusted code can influence (fork `pull_request`,
  `pull_request_target`, `workflow_run`) — the provided workflows gate on
  sender / same-repo checks.
- **Never put `workflow_dispatch` on a workflow that mints an App token.** For
  that trigger GitHub runs the workflow definition from whichever ref the
  operator selects, so any branch — reviewed or not — could rewrite the
  token-minting step and use the credential. Pinning the *checkout* to `main`
  does not help: the token already exists. Use `repository_dispatch` when a
  manual trigger is needed; it takes the same repository write access and
  always runs the default branch's definition.
- **Rotate the key** periodically; GitHub Apps allow multiple keys for
  zero-downtime rotation.

## Token & secret inventory

| Secret / variable | Used by | Stored in | Rotation |
|---|---|---|---|
| `CI_APP_CLIENT_ID` (var) + `CI_APP_PRIVATE_KEY` (secret) | release-please, claude-* | repo or org Actions variable + secret | rotate App key per policy |
| `CLAUDE_CODE_OAUTH_TOKEN` | claude-* workflows | repo Actions secret | re-run `claude setup-token` |
| `GH_TOKEN` (the bot's PAT) | the **bot** devcontainer's `gh`/git operations — never the `dev/` profile | 1Password Environment → devcontainer `--env-file` | manual; re-issue before expiry ([guides/bot-account.md](../guides/bot-account.md)) |
| `SNYK_TOKEN` | optional Snyk CLI scans | local env / 1Password by default | manual |
| TODO | TODO | TODO | TODO |

The optional `CLAUDE_CODE_OAUTH_TOKEN_2` enables one zero-usage failure fallback in Claude workflows; the fallback is skipped when absent.

> **`CLAUDE_CODE_OAUTH_TOKEN` must be an OAuth token, not an API key.** Generate
> it with `claude setup-token`; the value starts **`sk-ant-oat01-`** and bills the
> claude-* workflows to your Claude **subscription**. A raw API key
> (**`sk-ant-api03-`**) also authenticates but bills at pay-as-you-go **API
> rates** — an easy, expensive mix-up. Check the prefix before saving the secret.

### 1Password conventions (source of truth)

1Password is the source of truth for every credential, consistent across orgs,
provider accounts, and machines. The standard:

- **One vault per org** (this repo: the `evanharmon1` vault). No
  credentials in personal/shared vaults.
- **API credentials use the 1Password "API Credential" type**, named
  `<Provider> <scope-descriptor>` — e.g. `Cloudflare harmon-devkit-terraform`,
  `Cloudflare R2 harmon-devkit-tfstate-rw`. One item per credential;
  related fields live on the item rather than as separate items.
- **Field labels match the provider's own documentation, verbatim.**
  `Access Key ID` / `Secret Access Key` map 1:1 to AWS/S3 docs; `Account ID`
  and `API Token` to Cloudflare's. That means you (or an agent) can go from
  provider documentation to the 1Password item with no translation layer.
  Don't invent generic labels (`key`, `secret`) and don't normalize to a
  house case style (kebab-case, Title Case) — the provider's spelling wins.
  Common results: `API Token`, `Access Key ID`, `Secret Access Key`,
  `Default Endpoint`, `Account ID`, `App ID`, `Client ID`, `Client Secret`.
  References must match labels exactly.
- **Account-level identifiers** get a per-account item (e.g. `Cloudflare
  <org>` holding `Account ID`) so identifiers have one home too.
- **SSH keys use the 1Password SSH key type** (fields: `public key`,
  `fingerprint`, `private key`, `passphrase`).
- Repos consume credentials only through references or CI
  secrets fed from these items (`op read "…" | gh secret set …`) — never by
  copying values into other stores of record.

## Remote access (SSH, Tailscale, VNC)

- **Tailscale is the standard network layer** for remote access — homelab
  hosts and remote sites join the tailnet rather than exposing ports. Its
  OAuth client lives in the org vault (fields: `Client ID`, `Client Secret`,
  `Tailnet ID`); scope OAuth clients narrowly (e.g. auth-key creation only)
  and prefer ephemeral/pre-authorized keys minted from them.
- **SSH** keys are stored as 1Password SSH-key items (see conventions above)
  and served by the 1Password SSH agent where possible, so private keys never
  sit loose on disk.
- **VNC / screen sharing: Screens 5 is the standard client**, connecting over
  the tailnet (never an exposed VNC port); any credential it needs lives on
  the relevant 1Password item.

## Rotation & incident notes

- **Cadence**: long-lived provider tokens carry a 1-year TTL; set a calendar
  reminder ~1 week before expiry. Expired-token symptom: the CI jobs using
  the credential fail with authentication errors.
- **Rotate create → verify → revoke, never delete-first**: create the
  replacement, update 1Password and the Actions secret, prove it works (a
  trivial PR whose checks exercise the credential), then revoke the old one.
  Paired credentials (e.g. R2 key pairs) rotate as a unit — deleting the old
  token first cuts off everything that still uses it.
- **If a secret leaks**: revoke it at the provider immediately, rotate per
  above, re-scope downward if it was broader than needed, and check the
  provider's audit log for actions taken since the exposure. An allowlist
  entry stops the scanner re-flagging — it does not un-expose the key.

Record notable past incidents here.
