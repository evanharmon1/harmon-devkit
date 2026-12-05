# Herdr — workspaces, panes, agents, and multi-harness orchestration

Herdr is the agent-session runtime for this repo's agents — in the
devcontainers where the profile ships them, and on your own machine: a
terminal workspace manager that recognizes the coding agent running
in each pane, tracks its state, and exposes the whole thing through the
`herdr` CLI. This guide is how to *use* it for real work — the mental model,
the everyday workflows, how it pairs with the repo's worktree tooling, running
several agents (and several harnesses) at once, and the lifecycle and cleanup
that keep the sidebar meaningful. Installation, the devcontainer volumes, and
attaching from a laptop are in [devcontainers.md](devcontainers.md) § Persistent
agent sessions. Coder bot-container access, the remote-attach target, Herdr
version matching, and the stale-image rebuild gotcha are in
[Bot-profile access from Coder](devcontainers.md#bot-profile-access-from-coder).
the
decision rule for worktrees is [worktrees.md](worktrees.md).

The installed binary is the authority for syntax: `herdr --help`, then a
command group without a subcommand (`herdr agent`, `herdr pane`, …) prints its
commands. Agents inside Herdr have a vendored skill for this (`herdr --skill`);
what follows is the human's map of the same ground.

## The five nouns and how they relate

| Noun | What it is | ID shape | Created by |
| --- | --- | --- | --- |
| **Workspace** | A project root: a directory (or a worktree) plus its tabs | `w1` | `herdr workspace create --cwd PATH` or `herdr worktree create/open` |
| **Tab** | A layout page inside a workspace | `w1:t1` | `herdr tab create --workspace w1` |
| **Pane** | One terminal (shell) inside a tab | `w1:p1` | `herdr pane split --pane ID --direction right` or `down` |
| **Agent** | The coding agent Herdr recognizes *occupying* a pane | pane ID or a unique name | `herdr agent start NAME --kind KIND --pane ID` |
| **Session** | A whole Herdr server (the `default` one, or `herdr --session NAME`) | name | `herdr` / `herdr --session NAME` |

The relationships that matter:

- **A pane exists whether or not it hosts an agent.** `pane run` drives an
  ordinary shell; `agent start` requires an *available* shell pane (at its
  prompt, nothing in the foreground) and never creates layout itself.
- **An agent is a full, independent process in its pane** — a real `claude`,
  `codex`, `agy`, `opencode`, … session with its own context, auth, and
  permissions. Its lifetime is the pane's: close the pane and it dies.
- **A name follows the pane's current occupant** and is cleared when that
  agent exits. Names must match `[a-z][a-z0-9_-]{0,31}` and be unique among
  live agents; agent commands accept a name or the hosting pane ID, never a
  terminal ID or a bare kind.
- **Two kinds of workspace.** `workspace create` makes a plain
  directory-rooted workspace — no git involvement. `worktree create` makes a
  git worktree *and* a workspace rooted at it, and records the binding; one
  worktree ↔ one workspace. Creating a workspace never creates a worktree;
  creating a worktree always creates a workspace.
- **Caller context.** Herdr injects `HERDR_WORKSPACE_ID`, `HERDR_TAB_ID`,
  `HERDR_PANE_ID` into every managed pane (and `HERDR_ENV=1`). Prefer
  `--current` or an explicit ID; an omitted target may resolve to the
  UI-focused pane, which can be someone else's.

## Agent lifecycle states

Herdr classifies a pane's agent by watching its terminal:

- `working` — producing output / running tools.
- `blocked` — Herdr recognized an approval or question UI; it needs input.
- `idle` — ready for input, and its tab has been *seen* in the focused UI.
- `done` — the same underlying idle state after unseen background work
  finished. Focusing the tab or targeting the pane/agent with a focus command
  marks it seen; CLI reads do not. `done` is therefore the sidebar's
  "to-review" queue.
- `unknown` — an agent is present but Herdr cannot classify it confidently.
  It does **not** mean finished.

`herdr agent explain <target>` shows which detection rule fired and on what
evidence — the first thing to run when a state looks wrong.

## Everyday workflows

**One agent, one repo (the default).** Open or attach with `herdr`, create a
workspace for the repo if it is not there, start the agent in the root pane
(or just run `claude` in the shell — Herdr recognizes it either way). Use
tabs for parallel *contexts* (a second agent on a different task, a shell for
logs), panes within a tab for things you want side by side.

**A second pane for a command or a helper agent, keeping your focus:**

```bash
herdr pane split --current --direction right --cwd "$PWD" --no-focus
#   → read .result.pane.pane_id
herdr pane run <id> "task verify && echo VERIFY-OK-7f3a || echo VERIFY-FAILED-7f3a"
herdr pane wait-output <id> --regex "VERIFY-(OK|FAILED)-7f3a" --timeout 600000
herdr pane read <id> --source recent-unwrapped --lines 120
```

Split a wide pane right and a tall one down; avoid repeated same-direction
splits that leave unusable slivers. `pane run` sends text plus Enter
atomically; `wait-output` matches the current snapshot immediately, so output
that already exists counts. Wait on a marker *you* append (unique per run, one
alternative per outcome, as above) — most tasks print no stable "done" line of
their own, and a wait that only matches success sits silent through a failure.

**Starting and steering an agent in that pane:**

```bash
herdr agent start reviewer --kind codex --pane <id> -- <native args…>
herdr agent prompt reviewer "Review the current diff; report only actionable findings." --wait --timeout 600000
herdr agent read reviewer --source recent-unwrapped --lines 120
```

Native agent arguments go after `--`. `agent prompt --wait` returns at the
first settled `idle`/`done`/`blocked`; `--until STATE` is for state-specific
waits. A prompt sent from a non-working state must produce an observed state
change within about five seconds or Herdr returns `agent_prompt_stalled`
rather than waiting forever. If a wait returns `blocked`, `agent get` /
`agent read` first, then `agent send-keys` (logical keys — `esc`, `ctrl+c`,
`enter`) or `agent attach` to take the pane over yourself.

**Reading long answers.** Many harnesses render on the alternate screen, and
rows that leave it never enter Herdr's scrollback — raising `--lines` cannot
recover them. Ask the agent to write its full answer to a file and reply with
the path, then read the file.

## Worktrees

Herdr's `worktree create` is `git worktree add` plus a workspace, checked out
under `[worktrees] directory` (default `~/.herdr/worktrees/<repo>/<branch>`);
`worktree open` binds an *existing* checkout to a new workspace; `worktree
list` shows worktrees for the repo, including ones Herdr did not create;
`worktree remove --workspace ID [--force]` tears down the workspace — tabs,
panes, sessions — **and deletes the checkout** with a plain `git worktree
remove` (no ignored-file guard). There is **no post-create
hook**: a fresh tree has no dependencies installed, no local env, and no
hooks proof, which is the failure everyone hits first.

So for repos generated from this template, **the repo creates and Herdr
binds**:

```bash
task worktree:new -- feat-x --branch feat/x
herdr worktree open --path .worktrees/feat-x --label feat-x --no-focus
# …work…
herdr workspace close <id>                 # panes + sessions; checkout stays
task worktree:rm -- feat-x                 # guarded removal, gitlink prune
```

Order matters: `herdr worktree remove` would delete the checkout before
`task worktree:rm` could refuse on ignored local state such as a `.env`, so a
repo-created tree is closed on the Herdr side and removed by the repo task.
Reserve `herdr worktree remove` for throwaway trees Herdr itself created.

If you use `herdr worktree create` directly, provision before any agent
starts: `herdr pane run <root-pane> "task install"` and `wait-output` for it,
then `agent start`. Environment variables are the only "setup" Herdr itself
offers — `workspace create`, `tab create`, and `pane split` take
`--env KEY=VALUE` (`worktree create` does **not**; give a worktree-backed
workspace its variables on the tabs/panes you create inside it) — and they
are the right place for gate variables an orchestrator sets under explicit
human authorization (never in the worker's prompt). When to reach for a worktree at all is [worktrees.md](worktrees.md).

The orchestrator can keep a lane's worktree current with the default branch
without a prompt: the `git-merge-guard` hook permits literal merges and non-rebasing
pulls in a verified feature checkout. Fast-forward-only catch-ups also support
`git -C /absolute/lane merge --ff-only --no-edit <sha>`, a preceding `cd /absolute/lane &&`,
and `git fetch origin && git merge --ff-only --no-edit <sha>`. Every merge segment is
verified; unknown companions, `git merge --abort` and `git pull --rebase` ask.
Feature checks need a resolvable remote HEAD (usually
`git remote set-head origin --auto`). Default branches permit only proven
`--ff-only` syncs from their own configured remote-tracking branch with an
unambiguous operand; a merge beside any other git segment must name the full
`refs/remotes/<remote>/<branch>`. A default-branch pull must omit its source
or use `refs/heads/<branch>`; short branch names ask because a remote tag can
shadow them. The hook parses each command, so a
heredoc commit message or PR body that merely mentions `merge` or `pull` is
data and stays silent; text a shell runs (`bash -c`, `$(...)`, a heredoc fed
to a shell) is checked like any other command. All of this applies in the dev
profile: with `FOREMAN_DEVCONTAINER` set to `bot` or `agent` the hook makes no
merge checks at all, and the "Protect Main" ruleset is the boundary there.

## Fan-out: orchestrating many workers from one session

A Claude Code (or any) session running inside a Herdr pane can act as an
**orchestrator**: it shells out to `herdr` to create panes, start workers,
prompt them, wait, and harvest. The orchestrator is just another agent in
another pane; Herdr has no parent/child concept — the topology is conversational.

**Subagents versus pane workers.** These are different things and the words
matter:

- A **subagent** (Claude Code's `Agent` tool, `.claude/agents/*.md`) runs
  *inside* the parent session's process: its own context window, no terminal,
  one structured return value, dies when done. Only the parent can talk to
  it, and Herdr cannot see it — there is no pane to watch.
- A **pane worker** (a "worker session", "sibling agent", "teammate") is a
  full independent session in its own pane, with its own harness, login, and
  permissions. Herdr sees it, you can click into it, steer it, or take it
  over, and it can outlive or ignore the orchestrator. Results come back as
  terminal text and files, not a typed return.

Use subagents for cheap, fast, structured fan-outs you do not need to watch;
use pane workers when you want visibility, steerability, longer-running work,
or a **different harness** than the orchestrator's.

**Panes are not a security boundary.** Every pane worker runs as the same OS
user in the same Herdr session: any of them can read, type into, or close any
other pane by explicit ID, and they share the filesystem and every credential
on it. "Its own permissions" means each harness's own tool-approval settings,
not isolation. Fan out only mutually trusted workers over trusted inputs;
work that chews on untrusted content (third-party repos, inbound issue text)
belongs in a separate user, container, or VM, not a sibling pane.

**Launching a worker needs a permission grant.** `agent start` is an ordinary
Bash call, so a Claude Code orchestrator meets its own tool-approval layer
before Herdr ever runs — and in auto mode the classifier reads a launch line
carrying `-s danger-full-access` or `--dangerously-skip-permissions` as
creating an unsafe agent and denies it. The shipped project-scope settings
therefore allow it outright:

```json
"Bash(herdr agent start:*)"
```

Claude Code judges a compound command segment by segment, and this grant covers
only the launch segment: anything else on the line is decided on its own (for
example by another allow rule, by Claude Code's read-only auto-approval, or by
an ask or deny rule), and whenever that decision is left to the auto-mode
classifier, the classifier sees the whole line and denies a skip-permissions
launch. In practice, launch bare
and literal: `herdr agent start …` as the whole command, with the lane name,
pane ID, model and paths written out. A variable set in an earlier Bash call
does not exist in a later one (each call is its own shell), so there is nothing
to reference, and the pane's working directory was set when the tab or pane was
created (`tab create --cwd` / `pane split --cwd`), so there is nothing to `cd`
into:

```bash
herdr agent start lane-1 --kind agy --pane w1:p2 -- --dangerously-skip-permissions --model gemini-3.8-flash-high
```

The prefix form is deliberate: the flags after `--` vary per harness and per
policy, and a rule that has to be re-edited per flag defeats its purpose. It
reaches named sessions too: `--session` is accepted **after** the subcommand as
well as before it, so `herdr agent start … --session NAME` matches the grant
and targets that session's server. Only the leading form,
`herdr --session NAME agent start …`, falls outside the prefix and still
prompts — an artifact of prefix matching, not a control. Do not rely on it as
one. It
is ungated because herdr has no copier answer — the devcontainer installs it
unconditionally — and an allow rule for a command that is not installed is
inert.

Be precise about what the grant concedes, because it is not nothing. The
launch line decides the *worker's* gate, and the lines this rule exists to
permit start a child with no approval layer at all — so an orchestrator that
can launch a worker can reach anything its own `ask` rules would have stopped
(the `git-merge-guard` hook is the primary local gate: API calls require a
proved read or an explicitly safe write; unknown writes ask. `gh pr merge`,
remote `gh repo sync` targets, protected/mirror pushes and merge/pull forms
outside the branch-aware allowlist also ask. Verified feature pushes stay
silent. `permissions.ask` rules remain a prefix-matching backstop) simply by asking a child to do it. That is accepted here for two
reasons, neither of which is "it is safe": the orchestrator already holds
`Bash(task:*)`, an unconditional grant over a checked-out Taskfile, so no new
capability class is created; and the fan-out brief is trusted by construction
(§ Panes are not a security boundary). A repo that tightens its orchestrator's
`ask`/`deny` list should revisit this rule in the same change, and a repo that
fans out over untrusted input should not be using this surface at all.

The other concession is that lane workers run **unsandboxed**, which for Codex
is not a preference: `workspace-write` re-protects a *linked worktree's*
git-dir (`.git/worktrees/<lane>`) even with the git common dir in
`sandbox_workspace_write.writable_roots`, so a sandboxed Codex lane can
neither commit nor push without a per-command escalation on every git write.

**The loop** (each step is a `herdr` command the orchestrator runs; for Dev Loop
lane runs, `orchestrate` § Herdr lifecycle governs lane layout — one tab per
PR-owning lane — and § Lane teardown governs when a lane may be retired):

1. **Lay out** — a fresh tab for the fan-out, one pane per unit, each with
   its cwd (a worktree for work that edits the repo; the checkout itself for
   pane jobs): `tab create --workspace … --label … --no-focus`, then
   `pane split --pane <id> --direction <right|down> --cwd <dir> --no-focus`,
   each with `--env GIT_MERGE_AUTOEDIT=no --env GIT_EDITOR=true` so a merge,
   or the commit that finishes a conflicted one, can never open an editor
   nobody in a headless pane will answer; `--env` too for any authorized gate
   variables.
2. **Start** — `agent start <name> --kind <kind> --pane <id> -- <native args>`
   with a distinctive name per unit (`triage-omator`, `prune-site`).
3. **Prompt** — one self-contained brief per worker, ending with a
   **file-based report** at a known path and a **sentinel line** printed
   last. Make both unique per *attempt*, not just per worker — a nonce such
   as `TRIAGE-DONE omator 7f3a` in the sentinel and the report filename —
   because `pane wait-output` matches the existing snapshot immediately, so
   a reused pane's previous sentinel satisfies the next wait and hands you
   the old report. Then confirm delivery with
   `agent prompt <name> "<brief>" --wait --until working --timeout 30000`
   (milliseconds: 30 seconds), and only then wait for the settle in step 4 —
   a settle taken without that confirmation can return on the idle state the
   worker was in before the prompt landed. If it returns
   with the worker still `idle`, delivery may have silently missed — Herdr
   before 0.8.2 could report `agent start` ready before the pane's first-run
   prompts have settled (fixed in 0.8.2, which the devcontainer image now
   pins), and a harness mid-render swallows input the same way — but before
   re-sending, check the pane and the report path: a fast worker can finish
   and return to
   `idle` inside the window, and re-sending a brief that performs side
   effects (GitHub writes, deploys) is at-least-once delivery. Re-send only
   when the pane shows the prompt never landed; make briefs idempotent where
   you can.
   Never compose that brief from memory: render a template. For any pane or
   session that will own a PR, the base contract is the implement skill's
   `assets/implementer-brief.md` — it carries the repository's gate commands
   with real time bounds per repo tier (and the strongest-signal-wins procedure
   that decides the tier), the hard rules (never `gh pr ready`, never merge,
   never rewrite pushed history, never bypass a hook or a stop-gate), the
   proposal-only clause (a proposal-only unit still runs gates, commits, pushes,
   and opens the draft PR — it stops there), the claim-handoff override, the
   report-file and sentinel contract, the PR-body profile line, and the one
   delegation contract. Fill every input from its source catalog in
   `implement/SKILL.md`, scan the rendered file for surviving double-brace
   tokens, and dispatch only when there are none. For Dev flow lanes, render the
   orchestrate skill's `assets/lane-brief.md` instead — the superset, which adds
   the schema-bound envelope, the active run identity, the resolved policy
   projection, and the confidence-stage decision handshake, and whose
   § "Inherited base contract" names the four base sections and supplies their
   per-lane values rather than restating them. Neither template is a work
   contract for a bounded role subagent: both finish at a published draft PR,
   which those agents are forbidden to reach. Select the rendered brief's
   harness-specific procedure, require zero unreplaced placeholders, and keep
   sentinel values only in the rendered reporting section; later steering refers
   to that contract indirectly so it cannot replay a completion signal. Because
   the initial brief itself contains those tokens, never treat a raw
   pane-history substring match as completion: require
   the token as the final nonblank line of fresh worker output and as the
   identical final nonblank line of the nonce-scoped report file.
4. **Wait** — `agent wait <name> --timeout <ms>` per worker (background it;
   rounds run minutes), or `pane wait-output --match <sentinel> --timeout
   <ms>` where detection is weak. Always bound the wait: a worker whose
   detection stays `unknown` or whose harness hangs would otherwise block
   the orchestrator forever. On timeout, `agent get` / `agent read` /
   `agent explain` it and decide — nudge, take over, or retire — rather than
   waiting again blind. `--timeout` is milliseconds; an orchestrated run
   settles with the orchestrate skill's
   `assets/settle-wait.sh agent <name> --timeout-seconds <s>`, which takes
   seconds, converts, waits on herdr's default settled set, then reads the
   state with `agent get` and exits 0 only for `idle` or `done` — `blocked`,
   `unknown`, or an unreadable state exits 5, and expiry is herdr's own
   non-zero exit — never followed by `; echo` or `|| true` (`--until <state>`
   is for a state-specific wait). For multi-lane Dev Loop runs, use only the
   orchestrate skill's `assets/lane-watch.sh`, invoked as that file. Prefer
   the harness streaming monitor (Claude Code: `Monitor`) only when its
   command can reach both `gh` and `herdr`. If it is sandboxed from either
   CLI, run finite background Bash passes outside that sandbox with
   `--iterations <n>`, capture their output, and reuse the same
   `<git-common-dir>/dev-flow-v2/slates/<slate>/lane-watch.state` on every
   re-arm. Events surface at pass end, so the pass length bounds how long a
   lane can wait on an approval. On every watcher expiry or nonterminal pass
   exit, re-arm first, before any other tool call, with the same state file;
   then check lane staleness before other work. Never inline the watcher loop
   or write a substitute.
   On every other wakeup, first compare the current time with each lane's last
   observed change; read and act on any lane silent past the stall threshold
   before other work. Keep exactly one watcher per slate. Replace a streaming
   watcher by letting its monitor expire on the harness's own schedule (Claude
   Code: within 30 minutes) and re-arming; bounded Bash passes exit naturally
   after their iteration limit. For an early harness monitor-stop (Claude
   Code: `TaskStop` on that monitor's task), follow the orchestrate skill's
   process-ending convention.
   The state file deduplicates report-first sentinels across re-arms, and the
   watcher continues watching PRs until merge or close. `PROMPT`
   means inspect and approve or deny the request; `STALL` means read the pane
   and act. `OBSERVATION-DEGRADED` means a Herdr or `gh` read is failing:
   investigate it, and never read the silence as health. An exhausted timed-spec read retires that spec for the current process;
   other specs continue. Exit 1 means no active spec remains: surface stderr
   and re-arm only after the failing read is reconciled.
   Periodic `HEARTBEAT` summaries cover all lanes; a missing heartbeat means
   re-arm the watcher and investigate its exit, rather than assuming the lanes
   are healthy. Prompt/stall episodes and heartbeat timing
   persist across re-arms. Fallback detection derives `blocked` from a visible
   approval prompt and otherwise `unknown`, with a `(fallback)` tag. Cloud
   lanes receive heartbeat summaries and GitHub events without pane-derived
   prompts or stalls.
   Never paste the
   loop inline, because the primitive may execute it under a non-Bash login
   shell. Its PR transition grammar is `PR <lane>: #<n> draft=<bool> <STATE>
   head=<sha8>`. `done`/`idle` means *stopped*, not *succeeded*: the sentinel and the
   report file are the success signals.
5. **Harvest and verify** — `agent read` / read the report files, then
   **verify ground truth yourself** (the diff, the labels on GitHub, the test
   run). Never trust a transcript's claim of success.
6. **Review** — anything `blocked`, `unknown`, or surprising: `agent focus`
   to mark it seen and look, `agent attach` to take over, or prompt it again
   with its context intact (the reason to keep a pane alive).
7. **Retire** — close what you created: `tab close` (which closes its panes
   and kills their processes), or for worktree-backed units `workspace close`
   followed by `task worktree:rm` — the guarded path from § Worktrees.
   `worktree remove --workspace` is only for throwaway trees Herdr itself
   created, since it deletes the checkout unguarded. Never close panes,
   tabs, or workspaces you did not create unless asked; never
   `herdr server stop` from a live session.
8. **Sweep** — the durable leftovers Herdr does not remove: worktrees
   (`worktree list` + `task worktree:rm`), branches (`task clean:branches`
   to review, then `task clean:branches -- --delete` — the bare form is a
   dry run),
   scratch files and sidecars, and anything a worker deliberately detached.
   `herdr notification show` can announce the result.

What is mechanical: closing a tab/pane/workspace terminates everything running
in it (verified — no orphaned agent processes); `worktree remove` removes the
checkout with the workspace. What is on you: steps 5 and 8.

## Multiple harnesses — supported and sanctioned

The orchestration surface is harness-agnostic. `--kind` accepts every agent
the installed Herdr can recognize — run `herdr agent` to see the exact list for
your version; `claude`, `codex`, `copilot`, `pi`, `omp`, `agy` (Antigravity),
and `opencode` are in the 0.8.2 image the devcontainers pin, newer releases
add more — and
nothing about the loop above changes except the kind and the native arguments
after `--`. A Claude Code orchestrator can
therefore drive Codex, Antigravity, or OpenCode workers — each a separate,
official client running under **its own provider login and subscription**.

That is the permitted shape, and it is worth being precise about why. Each
worker is the vendor's **official CLI**, authenticated as you, driven through
its terminal by a multiplexer that never touches tokens or APIs — the same as
typing into it yourself. What vendors prohibit is using one product's
subscription credentials *inside a different product*: Anthropic's consumer
terms forbid Claude Free/Pro/Max OAuth tokens in any third-party tool or
harness (enforced by token blocking since early 2026); Google and OpenAI keep
similar lines. Running the official `claude`, `codex`, `agy`, or `opencode`
binaries side by side, each on its own plan, is on the right side of every
one of those lines; pointing OpenCode at a Claude subscription is not. The
practical constraint is quota: parallel workers spend each plan's 5-hour and
weekly pools faster, not differently — watch each harness's own usage
indicator, and move genuinely unattended, high-volume work to that vendor's
API billing.

Per-harness notes that shape the launch line:

- **`claude`** — `-- --model <m> --tools '<exact list>' --allowedTools '<the
  same list>'`. The two flags do different halves of least privilege:
  `--tools` restricts which tools *exist* in the session, `--allowedTools`
  pre-approves them so no prompt blocks an unattended worker. `--allowedTools`
  alone is not a restriction — every other tool is still there behind a
  prompt, and the repo's and devcontainer's `settings.json` permissions
  (often broad `Bash(git:*)`/`Bash(gh:*)` allows) merge in. Detection is
  clean; gate variables belong on the pane (`--env`).
- **`codex`** — `-- -a never -s workspace-write -c sandbox_workspace_write.network_access=true`
  for unattended runs, **plus** rules for exactly the commands Codex's policy
  would otherwise prompt on (typically network-touching writes like
  `gh issue edit`) — nothing more. Ordinary build/test commands run inside
  `workspace-write` without any rule, and an `allow` rule executes its
  matches *outside* the sandbox, so blanket-allowing the task's whole command
  set trades the sandbox away. The failure mode to know: with `-a never`,
  any command a rule marks as prompt-worthy is rejected before a shell spawns (`Rejected("approval required by policy, but
  AskForApproval is set to Never")`) with no stderr. Rules match a leading
  prefix of the argv — `["gh"]` matches every `gh` invocation, `["git",
  "status"]` matches `git status …` — so keep `allow` patterns argument-level
  and narrow (an `allow` also runs its matches outside the sandbox), and note
  that a script invoking `gh` internally has the script as `argv[0]` and
  bypasses a bare-command rule entirely. Detection is clean (`osc_title_working`); always confirm
  `working` after a prompt.
- **`agy`, `opencode`, others** — same loop; check detection with
  `agent explain` on first use, and fall back to the file report + sentinel
  where it is `unknown`.

Worker briefs should also say: never set gate or approval variables yourself;
if a script refuses, stop and report. A capable model will otherwise export
the variable to get unstuck.

## Sandbox and permission settings (maintainer step)

A sandboxed Claude Code session on macOS cannot run `gh` at all (Go TLS
verification fails under Seatbelt: `x509: OSStatus -26276`) and cannot reach
Herdr's control socket, so an orchestrator retries each `herdr`, `gh` and gate
call unsandboxed and the maintainer answers a prompt per call. What the
repository ships and what it cannot:

| Prompt | Shipped | Not shipped (why) |
| --- | --- | --- |
| `gh api` read in a lane | The merge guard approves one literal GET/HEAD `gh api` call ([security.md](../architecture/security.md#claude-code-permission-prompts-what-the-merge-guard-approves)). `gh issue view`/`pr view`/`pr checks`/`run view`/`search` were already allowed. | A `Bash(gh api:*)` rule admits `-X POST`, `-f` and `--input`. |
| `git merge --ff-only --no-edit <full OID>` | Nothing: the guard is already silent on a feature branch and asks on `main` (decision-matrix cases pin both). | Silence is "no opinion", so the normal permission rules still decide. |
| `herdr`, `gh` (Keychain), `task verify`/`security`/`challenge`/`review` | Nothing. | `sandbox.excludedCommands` and `sandbox.network.allowUnixSockets` apply to every session that loads the file, lane workers included, so a shipped entry runs a lane outside its sandbox. |
| Public fetch (`curl`, tarballs) | `WebFetch` for documentation. | No `curl` rule can exclude `-X POST`, `-d`, `-o`. |

Give the orchestrator, and only the orchestrator, the escapes it needs by
launching it with `--settings`, which applies to that session alone and above
user and project settings. An excluded command still goes through the regular
permission flow (allow rules, ask rules, the merge guard, the auto-mode
classifier), and every command in a chained call must match an entry for the
call to leave the sandbox:

```sh
claude --settings '{
  "sandbox": {
    "network": { "allowUnixSockets": ["<value of $HERDR_SOCKET_PATH>"] },
    "excludedCommands": ["gh *", "task verify", "task security", "task challenge *", "task review *"]
  }
}'
```

Check the key spellings against the Claude Code settings reference before
relying on them. `allowUnixSockets` keeps the orchestrator sandboxed and opens
only Herdr's socket; if it does not take effect, add `"herdr *"` to
`excludedCommands` instead. The `gh *` entry runs `gh` with the operator's full
credentials, which is why it belongs in this session and not in a shared file.
To let lane workers download public upstream source, launch each lane with
`--settings '{"sandbox":{"network":{"allowedDomains":["codeload.github.com","raw.githubusercontent.com"]}}}'`:
the sandbox proxy then admits any method to those hosts, with no credentials.

## Cheat sheet

```bash
herdr workspace list
herdr tab list --workspace W
herdr pane list --workspace W
herdr agent list
herdr pane split --current --direction right --cwd "$PWD" --no-focus
herdr agent start NAME --kind KIND --pane ID --timeout MS -- ARGS…
herdr agent prompt NAME "…" --wait --until working --timeout MS
herdr agent wait NAME --timeout MS            # add --until STATE for a specific state
herdr agent read NAME --source recent-unwrapped --lines 120
herdr agent explain NAME                      # why Herdr thinks it is in that state
herdr agent send-keys NAME esc                # logical keys, validated before writing
herdr tab close T                             # closes panes, kills their processes
herdr workspace close W                       # same, for a whole workspace; files and detached processes stay
herdr worktree open --path P --label L --no-focus
herdr worktree remove --workspace W           # ALSO deletes the checkout — Herdr-created trees only
herdr notification show "title" --body "…"
```
