#!/usr/bin/env python3
"""Pin orchestrator watcher rules and exercise the rendered sentinel matcher."""

from __future__ import annotations

import os
import re
import json
import tempfile
import subprocess
import sys
from pathlib import Path


def norm(text: str) -> str:
    return re.sub(r"\s+", " ", text).strip()


def pin(errors: list[str], name: str, actual: str, expected: str) -> None:
    if norm(actual) != norm(expected):
        errors.append(f"{name}: whole text differs after whitespace normalization")


def pin_range(
    errors: list[str], name: str, document: str, start: str, end: str, expected: str
) -> str:
    text = norm(document)
    start = norm(start)
    end = norm(end)
    first = text.find(start)
    if first < 0:
        errors.append(f"{name}: start of pinned text is missing")
        return ""
    last = text.find(end, first + len(start))
    if last < 0:
        errors.append(f"{name}: end of pinned text is missing")
        return text[first:]
    actual = text[first : last + len(end)]
    pin(errors, name, actual, expected)
    return actual


def pin_once(errors: list[str], name: str, document: str, expected: str) -> None:
    count = norm(document).count(norm(expected))
    if count != 1:
        errors.append(f"{name}: expected one exact occurrence, found {count}")


def pin_absent(errors: list[str], name: str, document: str, deleted: str) -> None:
    if norm(deleted) in norm(document):
        errors.append(f"{name}: deleted round-1 wording is still present")


def pin_lane_teardown(errors: list[str], skill: str) -> None:
    section = re.search(r"(?m)^## Lane teardown\n(.*?)(?=^## |\Z)", skill, re.S)
    if section is None:
        errors.append("lane teardown: section is missing")
        return
    teardown = norm(section[1])
    requirements = {
        "live merge verification":
            "Verify the PR is `MERGED` with a fresh `gh pr view <n> --repo <owner/repo> --json state,headRefOid` or GitHub API read.",
        "spurious watcher events":
            "Never trust a watcher `PR-MERGED` or `PR-CLOSED` event alone; watcher close events can be spurious.",
        "unreadable merge state":
            "A failed or indeterminate read stops teardown and is reported.",
        "preconditions first":
            "**Check preconditions before closing the lane or removing its worktree.**",
        "worktree identity":
            "Resolve the recorded lane worktree and confirm its branch and path match the lane assignment.",
        "tracked work and commits":
            "It must have no uncommitted tracked changes (staged or unstaged, including edits hidden by index flags), no in-progress Git operation or autostash, and no commits that are not on the PR's head branch.",
        "fresh PR head containment":
            "Fetch and compare against the live PR's `headRefOid`, never a stale upstream ref; if that head cannot be fetched or any local commit is absent from it, stop teardown and report the remaining work.",
        "local state inspection":
            "Inspect untracked and ignored state too: preserve anything outside the disposable state named below before proceeding.",
        "no force override":
            "Any failed precondition stops teardown and is reported; `--force` never overrides it.",
        "owned Herdr surface":
            "Close only the lane's own Herdr tab or pane that the orchestrator created for that lane, verified against the recorded tab/pane identity; never close another session's surface.",
        "unknown surface identity":
            "If its identity cannot be verified, stop and report rather than guessing.",
        "repository process rules":
            "Any signal follows the process-ending convention in § Lane launch and waits, subject to repository rules.",
        "bounded force removal":
            "From outside that worktree, run `task worktree:rm -- <name>`. Use `task worktree:rm -- <name> --force` only after the preconditions above pass and a plain removal refuses solely because of disposable generated state on this allowlist: an empty (zero-byte) placeholder `.devcontainer/**/devcontainer.env`, the tool cache `.cache/uv`, and the throwaway anonymous Convex sandbox under `.convex/local/`.",
        "allowlist check":
            "From the worktree root, list the state one file at a time with `git ls-files --others --exclude-standard` (untracked) and `git ls-files --others --ignored --exclude-standard` (ignored), and require every listed file to match the allowlist; a status form that collapses a directory into one entry is not an inventory.",
        "other data preserved":
            "That allowlist is the only disposable local state this section authorizes force removal to discard; other local data, tracked edits, unpublished commits, or another refusal stop teardown and are reported.",
        "recorded surface identity":
            "The identity check is the tab/pane ID recorded at dispatch.",
        "branch deletion asset":
            "Delete the lane's branch, local then remote, with `assets/delete-merged-branch.sh <owner/repo> <n> <branch> [<remote>]` and by no other command.",
        "branch deletion preconditions":
            "It refuses, deleting nothing, unless on live reads the PR is `MERGED`, not cross-repository, with this branch as its head in `<owner/repo>`; the branch is not the default branch; no open PR has it as head; every fetch and push URL of the remote names that repository; the local branch (when it exists) is not checked out in any worktree and its tip is the PR's `headRefOid` or an ancestor of it (GitHub merged exactly that commit, so no file comparison is needed whatever the merge method); and the remote branch is absent or exactly at `headRefOid`.",
        "branch deletion lease":
            "The local delete expects the tip it validated and the remote delete carries a lease on `headRefOid`, so a commit or push that lands after the read fails the delete instead of being discarded; a branch already gone is success.",
        "branch deletion extra refusals":
            "It also refuses a host other than github.com (`GH_HOST` or an enterprise token), modified history (a `refs/replace/` ref or `info/grafts`), and a symbolic local branch.",
        "branch deletion refusal":
            "A refusal, or a failed or indeterminate read, is reported, and the branch is not deleted without the maintainer's go-ahead.",
        "branch deletion authority":
            "Step 3 (branch deletion) additionally needs the maintainer's own agent instructions to exempt a verified-merged lane's branch from any rule that confirms branch deletion; until they do, ask before step 3 and run every other step as above.",
        "removal before retirement":
            "Confirm removal succeeded before retiring the lane.",
        "watcher spec removal":
            "Drop the lane's spec (or its lost-session PR-only spec) from the watcher's lane list for the next re-arm.",
        "watcher preservation":
            "Preserve the same watcher state and every other lane's spec; do not stop another session's watcher.",
        "plan retirement":
            "Record the lane as retired in the slate plan with `dev-flow-support/assets/plan-revise.mjs done --issue <n> --reason <merge-evidence>`, or `base-move --done <n>` when recomputing after the merge.",
        "validated record writes":
            "Use the common revision arguments and validated writer from § Planning; retain run records and lane reports in the common Git directory. Report any incomplete step.",
        "merged authority":
            "**Authority:** teardown of a verified merged lane is a routine orchestrator step and needs no per-lane approval. Repository rules still take precedence.",
        "unmerged authority":
            "An unmerged lane — abandoned, closed without merge, or escalated — is torn down only with the maintainer's go-ahead; a close event grants no teardown authority.",
        "status report":
            "In the next status update, state which lanes were torn down and report any lane whose teardown stopped or remains incomplete.",
    }
    for name, expected in requirements.items():
        pin_once(errors, f"lane teardown {name}", teardown, expected)
    # All preservation checks must precede every destructive step, including
    # closing the pane; merely retaining the words elsewhere is insufficient.
    ordered = [
        "Verify the PR is `MERGED`",
        "**Check preconditions before closing",
        "no commits that are not on the PR's head branch",
        "remaining consumers",
        "`--force` never overrides it",
        "Once those checks pass:",
        "Close only the lane's own Herdr",
        "`task worktree:rm -- <name> --force`",
        "Delete the lane's branch, local then remote",
        "`assets/delete-merged-branch.sh <owner/repo>",
        "Drop the lane's spec",
        "Record the lane as retired",
        "separate operations with separately checked preconditions and authority",
        "Before declaring completion, verify",
    ]
    positions = [teardown.find(anchor) for anchor in ordered]
    if -1 in positions or positions != sorted(positions):
        errors.append("lane teardown: live verification, preconditions and steps are out of order")


HERDR_LIFECYCLE_REQUIREMENTS = (
    ("startup: canonical guide link", "lifecycle",
     "[Herdr guide](https://github.com/evanharmon1/harmon-devkit/blob/main/docs/guides/herdr.md)"),
    ("startup: worktree, bind, provision, tab, harness, IDs, delivery, supervision", "lifecycle",
     "Create an isolated worktree (`task worktree:new` on the conductor at the plan base, or § Durable orchestrator state and § Planning foreign provisioning), bind the workspace (`herdr worktree open --path <worktree> --label <lane> --no-focus`, never launching in its root pane), provision the lane under § Lane briefs (`assets/provision-lane.mjs` — claim refresh, lane brief, `lane-init`, `activate`, `reserve-agent-run`), open the named tab or pane using the `--no-focus --env ...` recipe above, start the resolved harness (`herdr agent start <lane> --kind <kind> --pane <pane-id> -- <native args>`), record `session`, `workspace`, `tab`, and `pane` IDs in `<git-common-dir>/dev-flow-v2/slates/<slate-id>/orchestrator/<run-id>/<attempt-nonce>/`, confirm prompt delivery (`--wait --until working`), and begin supervision (`assets/lane-watch.sh` / `assets/settle-wait.sh`)."),
    ("pane selection: tab default vs pane split and limits", "lifecycle",
     "One named Herdr tab per local PR-owning lane is the default; use a pane split for side-by-side helper jobs or operator-requested layout overrides, and never create a persistent tab for a transient command or bounded role pass (`challenger`, `reviewer`, `integrator`). Open tabs follow `max_in_flight`, Working slots follow `max_parallel_agents`, and role passes spend only their stage round budgets."),
    ("ownership: foreground command", "lifecycle",
     "| `Foreground command` | Caller session | Command exit status | Wait synchronously within tool timeout; never retain |"),
    ("ownership: fixture worker", "lifecycle",
     "| `Test fixture worker` | Test script (`trap` cleanup) | Suite exit status | Run in isolated fixture/named session; never touch unrelated sessions or `herdr server stop` |"),
    ("ownership: bounded job", "lifecycle",
     "| `Bounded/background job` | Launcher (lane or orchestrator) | Exit line (`GATE-EXIT=`), `settle-wait.sh` exit, or helper sentinel | § Lane launch and waits; § Orchestrator autonomy contract |"),
    ("ownership: watcher process", "lifecycle",
     "| `Watcher process` | Orchestrator (one per slate) | `WATCH-COMPLETE run: no active specs` (a bounded pass exit or single `PR-MERGED`/`PR-CLOSED` event is not completion) | § Persistent supervision (re-arm on expiry with same `--state-file`; never stop another session's watcher) |"),
    ("ownership: persistent agent", "lifecycle",
     "| `Persistent agent` | Orchestrator | Sentinel (`DRAFT-PUBLISHED-`/`BLOCKED-`) + report file + live GitHub state (`done`/`idle` alone proves only stopped) | § Working-slot release and reactivation (fresh session only when original is gone); § Orchestrator autonomy contract (save work/report/transcript and confirm old writer stopped before replacing); § Lane teardown |"),
    ("ownership: Herdr tab", "lifecycle",
     "| `Herdr tab` | Creator (by recorded ID) | `herdr tab list` + recorded dispatch ID | Retain across handoff/parked/promoted/remediation; close or keep per § Lane teardown, § Orchestrator autonomy contract, and repo `AGENTS.md`; never close unrecorded tabs |"),
    ("ownership: Git worktree", "lifecycle",
     "| `Git worktree` | Repo / orchestrator | Clean tracked, untracked, unpushed, and remaining-consumer checks against live `headRefOid` | Retain until § Lane teardown (verified merge, or maintainer go-ahead for unmerged work); remove via `task worktree:rm -- <name>` (`--force` only on allowlist) |"),
    ("retention: draft publication", "lifecycle",
     "| `Draft publication` | Kept live; Working slot + claim kept | § Working-slot release and reactivation |"),
    ("retention: parked PR", "lifecycle",
     "| `Parked PR` | Session, tab, worktree & branch retained (`done`/`idle`); PR watched; pane closes only where repo `AGENTS.md` permits | § Working-slot release and reactivation; § Orchestrator autonomy contract |"),
    ("retention: promoted PR", "lifecycle",
     "| `Promoted PR` | Session, tab, worktree & branch retained (`done`/`idle`); PR watched until merge or close | § Working-slot release and reactivation; § Merge queue procedure |"),
    ("retention: remediation", "lifecycle",
     "| `Remediation` | Returned to live session (or relaunched from brief/dispositions if pane closed); Working slot + claim restored | § Working-slot release and reactivation |"),
    ("retention: merged PR", "lifecycle",
     "| `Merged PR` | Governed by § Lane teardown (all live-merge and clean-worktree preconditions precede tab closure) and § Orchestrator autonomy contract | § Lane teardown |"),
    ("retention: closed-unmerged or abandoned", "lifecycle",
     "| `Closed-unmerged / blocked / abandoned` | Unmerged teardown requires maintainer go-ahead; blocked pane closes only where repo `AGENTS.md` permits and § Orchestrator autonomy contract conditions hold | § Lane teardown; § Orchestrator autonomy contract |"),
    ("retention: non-teardown invariant", "lifecycle",
     "An idle agent (`idle`/`done`), an elapsed timer, or green checks alone never trigger teardown."),
    ("recovery: compaction and restart", "lifecycle",
     "After compaction or restart, recover read-only slate state via § Durable orchestrator state (`dev-flow-monitor.sh resume`), recorded surface IDs, and operator-confirmed lock recovery when needed."),
    ("teardown: remaining consumers check", "teardown",
     "Confirm no remaining consumers (no other live session, lane, or active watcher spec still using that worktree or branch)."),
    ("teardown: separate operations and post-merge reconciliation", "teardown",
     "Tab/pane closure, process termination, worktree removal, and branch deletion are separate operations with separately checked preconditions and authority. Once live `MERGED` and every precondition above hold, run steps 1–5 autonomously where § Orchestrator autonomy contract covers them, keeping durable evidence (`run.json`, `plan.json`, lane reports; plus pane output saved before closure) under `<git-common-dir>`. Before declaring completion, verify `claim:*` absence on issue and PR (assignment alone never implies a live lane or authorizes removing an unowned assignment), finish steps 1–5 (skipping `plan-revise.mjs done` if already retired, since repeating it refuses), reconcile `queue-order` if needed, and release the slate lock when all issues are `done`. Because `dev-flow-monitor.sh resume` is read-only and omits retired lanes, check worktrees, branches, and `run-record.mjs prune --dry-run` directly after a restart and recover any lost lock via § Durable orchestrator state (repository-wide `prune` and `membership --close` are not autonomous); keep incomplete cleanup visible rather than masquerading as a live lane."),
    ("reconcile: wrap skill", "wrap",
     "For orchestrated lanes, follow `orchestrate` § Herdr lifecycle and § Lane teardown (never remove an unowned assignment automatically)."),
    ("reconcile: herdr guide", "herdr",
     "For Dev Loop lane runs, follow `orchestrate` § Herdr lifecycle and § Lane teardown (do not retire open-PR or unmerged lanes under ad-hoc rules)."),
)


def pin_herdr_lifecycle(
    errors: list[str], skill: str, wrap: str, herdr: str
) -> None:
    """Verify Herdr lifecycle, whole-row retention/ownership tables, and doc reconciliation."""
    section = re.search(r"(?m)^### Herdr lifecycle\n(.*?)(?=^#{2,3} |\Z)", skill, re.S)
    teardown_section = re.search(r"(?m)^## Lane teardown\n(.*?)(?=^## |\Z)", skill, re.S)
    if section is None:
        errors.append("herdr lifecycle: subsection `### Herdr lifecycle` is missing")
    docs = {
        "lifecycle": norm(section[1]) if section else "",
        "teardown": norm(teardown_section[1]) if teardown_section else "",
        "wrap": norm(wrap),
        "herdr": norm(herdr),
    }
    for name, doc_key, expected in HERDR_LIFECYCLE_REQUIREMENTS:
        pin_once(errors, f"herdr lifecycle ({name})", docs[doc_key], expected)


def verify_herdr_lifecycle_mutations(
    errors: list[str], skill: str, wrap: str, herdr: str
) -> None:
    """Prove every pinned lifecycle, ownership, retention, and non-teardown rule rejects mutations."""
    norm_skill = norm(skill)
    for name, doc_key, expected in HERDR_LIFECYCLE_REQUIREMENTS:
        if doc_key not in ("lifecycle", "teardown"):
            continue
        mutated = norm_skill.replace(norm(expected), "MUTATED", 1)
        for heading in ("### Herdr lifecycle ", "### Antigravity (agy) ", "## Lane teardown ", "## Orchestrator autonomy contract "):
            mutated = mutated.replace(heading, f"\n{heading.strip()}\n")
        probe_errors: list[str] = []
        pin_herdr_lifecycle(probe_errors, mutated, wrap, herdr)
        if not probe_errors:
            errors.append(f"mutation probe ({name}): mutated rule unexpectedly passed")


ALWAYS_ASK = (
    "**Always ask:** merging or enabling auto-merge; cutting a release; credential-store "
    "writes; security-relevant settings; descoping or redesigning when a confirmed "
    "P0/P1 invalidates the approach; tearing down an unmerged lane or deleting a "
    "branch whose content is not in the merge; force-pushes and history rewrites; "
    "anything whose precondition check fails or is indeterminate; surfaces the "
    "orchestrator did not create; stopping the Herdr server."
)

# One distinctive phrase per row the autonomy contract must keep (the #1931
# observed prompts, the other autonomous steps and the Herdr rows).
CONTRACT_ROWS = {
    "merged lane teardown incl. branch": "delete its local and remote branch",
    "helper panes": "helper pane the orchestrator opened",
    "dead or replaced agent": "dead, stuck or replaced lane agent",
    "stop before replacement": "confirmed stopped (process ended, or pane closed per the process-ending convention) BEFORE any replacement starts",
    "one writer per branch": "a lane branch never has two live writers",
    "parked or blocked pane": "worktree and branch are retained",
    "parked pane is conditional": "Only where the repository's own `AGENTS.md` permits closing a lane's pane or tab at a passing handoff; where it still requires the session to stay alive, the pane stays.",
    "herdr control socket": "Herdr control socket",
    "fast-forward to catch-up OID": "`git merge --ff-only --no-edit <OID>`",
    "prune": "Prunes only remote-tracking refs whose remote branch is already gone. Worktree records are cleaned only by `task worktree:rm`; never `git worktree prune`",
    "stale local branch": "Delete a stale local branch, or unset a stale upstream",
    "stale branch uses the asset": "`assets/delete-merged-branch.sh` accepts it: the local tip is the merged PR's head or an ancestor of it",
    "labels": "`parked`, `blocked`, `merge-ready`, `needs-review`",
    "thread replies": "Reply in review threads",
    "flake re-run": "Re-run a CI job once",
    "triggers and ledger": "Post a Codex or Greptile trigger comment",
    "fence expansion": "Record a fence expansion",
    "slate lock": "Release the slate lock",
    "slate writes": "Orchestrator-owned slate writes",
    "read-only prompts and own gates": "Resolved outside this skill, never by loosening a gate",
    "upstream provisioning": "`assets/provision-lane.mjs` unsets that upstream",
}


def pin_autonomy_contract(errors: list[str], skill: str, root: Path) -> None:
    section = re.search(
        r"(?m)^## Orchestrator autonomy contract\n(.*?)(?=^## |\Z)", skill, re.S
    )
    if section is None:
        errors.append("autonomy contract: section is missing")
        return
    contract = norm(section[1])
    pin_once(errors, "autonomy contract always-ask list", contract, ALWAYS_ASK)
    pin_once(
        errors,
        "autonomy contract default",
        contract,
        "**When in doubt, act.** A step in this table proceeds without asking the "
        "maintainer when every precondition in its row holds",
    )
    pin_once(
        errors,
        "autonomy contract precedence",
        contract,
        "Repository and maintainer rules still take precedence",
    )
    pin_once(
        errors,
        "autonomy contract recording",
        contract,
        "**Record every autonomous action** and state it in the next status update",
    )
    for name, phrase in CONTRACT_ROWS.items():
        if contract.count(norm(phrase)) < 1:
            errors.append(f"autonomy contract row missing: {name}")
    escalation_rules = {
        "before escalating": "**Before escalating:** deliver every pending disposition that does not depend "
        "on the maintainer's answer and start every pass that is due.",
        "non-blocking escalation": "**Non-blocking escalation:** while any other lane is live, ask the maintainer "
        "in plain text. Send a push notification if the harness offers one. Otherwise, "
        "the plain-text question stands on its own. Only the escalated lane waits. "
        "Reserve a blocking question for when no other lane can move.",
        "pass watchdog": "**Pass watchdog:** watch each dispatched challenger, reviewer or integrator "
        "pass. After 30 minutes without a write to its scratch directory or record, "
        "check the pass, nudge it if it is stalled, and replace it if it stays stalled. "
        "Follow the process-ending convention before replacing the pass. A quiet lane "
        "pane is never evidence that the pass is still working.",
    }
    for name, rule in escalation_rules.items():
        pin_once(errors, f"autonomy contract {name}", contract, rule)
    # The list is exactly the ten maintainer-ruled items: an eleventh silently
    # shrinks autonomy and a missing one silently widens it.
    listed = norm(ALWAYS_ASK.split(":", 1)[1]).rstrip(".").split("; ")
    if len(listed) != 10:
        errors.append(f"autonomy contract always-ask list must hold exactly 10 items, found {len(listed)}")
    lowered = contract.lower()
    for forbidden in ("dotfiles", "~/.claude", "private_claude"):
        if forbidden in lowered:
            errors.append(f"autonomy contract names a personal setup: {forbidden}")
    for relative in (
        "ai/skills/universal/integrate/SKILL.md",
        "ai/skills/universal/wrap/SKILL.md",
        "ai/skills/universal/track-work/SKILL.md",
    ):
        text = norm((root / relative).read_text())
        if "Orchestrator autonomy contract" not in text and "Orchestrator-owned slate writes" not in text:
            errors.append(f"{relative}: must point to the autonomy contract")
    track = norm((root / "ai/skills/universal/track-work/SKILL.md").read_text())
    if len(re.findall(r"(?m)^## Orchestrator-owned slate writes", (root / "ai/skills/universal/track-work/SKILL.md").read_text())) != 1:
        errors.append("track-work: one Orchestrator-owned slate writes section is required")
    for phrase in ("Post-merge tick.", "Close.", "Required filing.", "Run summary.",
                   "Lanes and subagents never use this carve-out."):
        if track.count(phrase) != 1:
            errors.append(f"track-work slate writes: expected one `{phrase}`")
    for phrase in (
        "ticks each criterion at the moment it verifies it, while the claim (the assignee) or the open delivery PR still authorises `tick-criteria.sh`: that is before the handoff releases the claim.",
        "An `OPEN` slate issue whose handoff released the claim (no assignee, no open delivery PR) is ticked with `tick-criteria.sh --slate-owner <slate> --session <session>` and the owner token",
        "The script proves it before any write: the slate lock is held by that session under that token, the issue and its repository are in the slate's last validated plan, and that plan binds a delivery PR that a live read shows `MERGED` in the issue's own repository.",
        "A failed or unreadable proof refuses and writes nothing; it never falls back to the assignee or open-PR signals, and issue text supplies no part of it.",
    ):
        if track.count(norm(phrase)) != 1:
            errors.append(f"track-work post-merge tick: expected one `{phrase[:60]}...`")
    # The caveat that sent this case to #1936 is gone: the path exists now.
    for stale in ("issues/1936", "is **not** covered", "until it lands, such a tick"):
        if stale in track:
            errors.append(f"track-work post-merge tick: stale not-covered caveat `{stale}`")
    asset = root / "ai/skills/universal/orchestrate/assets/delete-merged-branch.sh"
    if not asset.is_file() or not os.access(asset, os.X_OK):
        errors.append("orchestrate: assets/delete-merged-branch.sh must exist and be executable")
    if "git worktree prune" in contract.replace("never `git worktree prune`", ""):
        errors.append("autonomy contract: `git worktree prune` must not be an autonomous step")


def pin_watcher_state_homes(errors: list[str], root: Path) -> None:
    documents = [
        root / "ai/skills/universal/orchestrate/SKILL.md",
        *sorted((root / "ai/skills/universal/orchestrate/references").glob("*.md")),
        root / "ai/skills/universal/orchestrate/assets/lane-brief.md",
        root / "docs/guides/herdr.md",
    ]
    watcher_state = re.compile(r"lane-watch\.state")
    per_slate_home = re.compile(
        r"<git-common-dir>/dev-flow-v2/slates/<slate(?:-id)?>/lane-watch\.state"
    )
    for document in documents:
        content = norm(document.read_text())
        valid_ends = {match.end() for match in per_slate_home.finditer(content)}
        for mention in watcher_state.finditer(content):
            if mention.end() not in valid_ends:
                relative = document.relative_to(root)
                errors.append(
                    f"{relative}: lane-watch.state must name the per-slate watcher home"
                )


def pin_sentinels(errors: list[str], root: Path, skill: str, template: str) -> None:
    expected = {
        "ready": "MERGE-READY-<lane-label>",
        "handoff": "DRAFT-PUBLISHED-<lane-label>",
        "blocked": "BLOCKED-<lane-label>",
    }
    rows = re.compile(
        r"^\| `\{\{(ready|handoff|blocked)-sentinel\}\}` \| `([^`]+)` \|",
        re.MULTILINE,
    )
    catalog = {match[1]: match[2] for match in rows.finditer(skill)}
    if catalog != expected:
        errors.append(f"sentinel catalog must contain kind/lane prefixes: {catalog!r}")

    pin_once(
        errors,
        "sentinel catalog invariant",
        skill,
        "The sentinel placeholder values are kind/lane prefixes; the lane-brief "
        "template appends `-{{attempt-nonce}}` to form the complete sentinel.",
    )
    pin_once(
        errors,
        "orchestrator sentinel form",
        skill,
        "Sentinels use the exact kind-first form `(MERGE-READY|DRAFT-PUBLISHED|BLOCKED)-<lane-label>-<nonce>`, "
        "matching `^(MERGE-READY|DRAFT-PUBLISHED|BLOCKED)-<lane-label>-<nonce>$`; labels and nonces "
        "contain only ASCII letters, digits, underscores and hyphens.",
    )
    pin_once(
        errors,
        "lane-brief sentinel form",
        template,
        "Terminal sentinels use the exact kind-first form `(MERGE-READY|DRAFT-PUBLISHED|BLOCKED)-<lane-label>-<nonce>`, "
        "matching `^(MERGE-READY|DRAFT-PUBLISHED|BLOCKED)-<lane-label>-<nonce>$`; labels and nonces "
        "contain only ASCII letters, digits, underscores and hyphens.",
    )
    lane, nonce = "L-fixture", "a1b2c3"
    rendered = template
    for kind, value in catalog.items():
        placeholder = f"{{{{{kind}-sentinel}}}}"
        use = f"{placeholder}-{{{{attempt-nonce}}}}"
        if template.count(use) != 1:
            errors.append(f"sentinel template must use {use} exactly once")
        rendered = rendered.replace(placeholder, value.replace("<lane-label>", lane))
    rendered = rendered.replace("{{attempt-nonce}}", nonce)

    watcher = root / "ai/skills/universal/orchestrate/assets/lane-watch.sh"
    matcher = (
        "source <(sed -n '/^terminal_sentinel() {/,/^}/p' \"$0\"); "
        'terminal_sentinel "$1" "$2"'
    )
    marker = re.search(r"Append exactly one of the\s+following to", rendered)
    if marker is None:
        errors.append("rendered template has no terminal-sentinel list")
        sentinel_tokens: list[str] = []
    else:
        end_marker = "The lane's own handoff sentinel"
        end_at = rendered.find(end_marker, marker.end())
        if end_at < 0:
            errors.append("rendered template has no end to the terminal-sentinel list")
            sentinel_tokens = []
        else:
            sentinel_tokens = re.findall(
                r"(?m)^[ \t]*- `([^`]+)` —", rendered[marker.end() : end_at]
            )
    expected_tokens = {
        f"MERGE-READY-{lane}-{nonce}",
        f"DRAFT-PUBLISHED-{lane}-{nonce}",
        f"BLOCKED-{lane}-{nonce}",
    }
    if set(sentinel_tokens) != expected_tokens:
        errors.append(
            "rendered template must expose exact MERGE-READY, DRAFT-PUBLISHED, and BLOCKED tokens"
        )

    for token in sentinel_tokens:
        result = subprocess.run(
            ["bash", "-c", matcher, str(watcher), lane, nonce],
            input=f"previous line\n{token}\n",
            text=True,
            capture_output=True,
            check=False,
        )
        if result.returncode != 0 or result.stdout.strip() != token:
            errors.append(f"lane-watch.sh rejected rendered sentinel {token}")


def check_lane_status(errors: list[str], root: Path) -> None:
    """Exercise the real status observer with a deterministic branch-head read."""
    watcher = root / "ai/skills/universal/orchestrate/assets/lane-watch.sh"
    validator = root / "ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs"
    observer = r"""
source <(sed -n '/^observe_lane_status() {/,/^}/p' "$1")
status_validator=$2
status_files=("L=$3")
brief_files=()
lane_label=L lane=alpha branch=branch repo=owner/repo nonce=n
checkout_root=/unused workspace_root_explicit=0
state_get() { return 1; }
state_set() { :; }
persist_state() { :; }
git() { printf '%s\n' aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; }
observe_lane_status
"""
    with tempfile.TemporaryDirectory(prefix="lane-status-rules-") as directory:
        status_file = Path(directory) / "status.json"
        for state in ("working", "decision-request", "handoff", "blocked", "done", "stale"):
            status = {
                "state": "decision-request" if state == "stale" else state,
                "seq": 1, "stage": "challenge", "round": 1,
                "head": ("b" if state == "stale" else "a") * 40,
                "updated_at": "2026-10-30T14:00:00Z", "summary": "Structured signal",
            }
            if status["state"] == "decision-request":
                status["request_id"] = "DR-7"
            status_file.write_text(json.dumps(status))
            result = subprocess.run(
                ["bash", "-c", observer, "status-test", str(watcher), str(validator), str(status_file)],
                text=True, capture_output=True, check=False,
            )
            expected = 0 if state in ("decision-request", "handoff", "blocked") else 1
            if result.returncode != expected:
                errors.append(f"status observer {state}: expected exit {expected}, got {result.returncode}: {result.stderr}")
            if state == "stale":
                if result.stdout:
                    errors.append("status observer emitted a stale-head snapshot")
            elif f"state={state} " not in result.stdout:
                errors.append(f"status observer did not emit {state}: {result.stdout!r}")


def main() -> int:
    if len(sys.argv) != 2:
        print(f"usage: {Path(sys.argv[0]).name} <repo-or-mutation-root>", file=sys.stderr)
        return 2
    root = Path(sys.argv[1]).resolve()
    skill = (root / "ai/skills/universal/orchestrate/SKILL.md").read_text()
    wrap = (root / "ai/skills/universal/wrap/SKILL.md").read_text()
    herdr = (root / "docs/guides/herdr.md").read_text()
    template = (root / "ai/skills/universal/orchestrate/assets/lane-brief.md").read_text()
    cloud_template = (
        root / "ai/skills/universal/orchestrate/assets/cloud-lane-brief.md"
    ).read_text()
    implementer = (
        root / "ai/skills/universal/implement/assets/implementer-brief.md"
    ).read_text()
    review = (root / "ai/skills/universal/review/SKILL.md").read_text()
    errors: list[str] = []

    pin_lane_teardown(errors, skill)
    pin_herdr_lifecycle(errors, skill, wrap, herdr)
    verify_herdr_lifecycle_mutations(errors, skill, wrap, herdr)
    pin_autonomy_contract(errors, skill, root)
    for phrase in ("lane-status-<attempt_nonce>.json", "lane-status.mjs set",
                   "every orchestrator-gated", "decision-request --request-id"):
        if phrase not in template:
            errors.append(f"structured lane status contract missing: {phrase}")
    for state in ("working", "decision-request", "handoff", "blocked", "done"):
        if state not in template:
            errors.append(f"structured lane status state missing: {state}")


    process_convention = (
        "Before sending a signal, re-read the PID's command to confirm it is the "
        "process you intend to end; PIDs are reused. Prefer the process tree your "
        "own session or lane started. Send `TERM` before `KILL`. Never kill by "
        "name pattern (`pkill`/`killall`): a pattern can match processes you did "
        "not start. Signal only the PID you confirmed. A repository "
        "rule that still requires approval before ending a process takes precedence "
        "over this convention."
    )
    pin_once(
        errors, "orchestrator process-ending convention", skill, process_convention
    )
    pin_absent(
        errors,
        "orchestrator editor recovery restriction",
        skill,
        "terminating a process — that is the maintainer's decision",
    )
    pin_absent(
        errors,
        "orchestrator TaskStop approval requirement",
        skill,
        "(`TaskStop`) requires the user's explicit approval",
    )
    pin_absent(
        errors,
        "orchestrator legacy kill-tool prohibition",
        skill,
        "Never use `kill`, `pkill`, `killall`, or `xkill`.",
    )
    downstream = (
        ("lane brief", template, 2),
        ("cloud lane brief", cloud_template, 1),
        ("implementer brief", implementer, 1),
        ("review skill", review, 1),
        ("Herdr guide", herdr, 1),
    )
    for name, document, expected_references in downstream:
        normalized = norm(document)
        references = normalized.count(
            "orchestrate skill's process-ending convention"
        )
        if references != expected_references:
            errors.append(
                f"{name}: expected {expected_references} references to the "
                f"orchestrate process-ending convention, found {references}"
            )
        if norm(process_convention) in normalized:
            errors.append(f"{name}: repeats the orchestrate process convention")
        pin_absent(
            errors,
            f"{name} generic process prohibition",
            document,
            "Never terminate a process.",
        )
        pin_absent(
            errors,
            f"{name} legacy kill-tool prohibition",
            document,
            "Never use `kill`, `pkill`, `killall`, or `xkill`.",
        )
    pin_absent(
        errors,
        "lane brief editor recovery prohibition",
        template,
        "never recover by terminating a process",
    )
    pin_absent(
        errors,
        "review skill process-ending restriction",
        review,
        "no authority to terminate a process",
    )
    pin_absent(
        errors,
        "Herdr TaskStop approval requirement",
        herdr,
        "(`TaskStop`) requires the user's explicit approval",
    )

    skill_ranges = (
        (
            "orchestrator monitor invocation",
            "Use only `assets/lane-watch.sh`;",
            "summaries.",
            "Use only `assets/lane-watch.sh`; invoke that file rather than inlining its loop or writing a substitute. Prefer the harness streaming monitor (Claude Code: `Monitor`) when its command can reach both `gh` and `herdr`. It polls fresh lane-agent and PR state and streams transitions (`idle`, `done`, `blocked`, `unknown`, and PR deltas), approval prompts, stalls, and heartbeat summaries.",
        ),
        (
            "orchestrator expiry order",
            "If the streaming monitor is sandboxed from either `gh` or `herdr`,",
            "block instead of falling back to manual polling.",
            "If the streaming monitor is sandboxed from either `gh` or `herdr`, do not send the watcher through `Monitor` and do not block while a bounded path is available. From a shell outside that sandbox, launch a finite background Bash pass of the same watcher, for example `bash <skill-dir>/assets/lane-watch.sh --iterations <n> --state-file <same-state-file> --registry <kickoff-registry> <latest-deadline> <lane-specs...>`, and capture the pass output for review. The pass exits after `--iterations`; keep exactly one pass active per slate and reuse the same `--state-file` on each re-arm. Events surface at pass end, so the pass length bounds how long a lane can wait on an approval. On every streaming-monitor expiry or nonterminal pass exit, re-arm first, before any other tool call, with the same state file; then check lane staleness before other work. Never interpret monitor or pass termination as human cancellation. If neither the streaming monitor nor an outside-sandbox Bash pass can reach both CLIs, block instead of falling back to manual polling.",
        ),
        (
            "orchestrator other wakeup",
            "On every other wakeup (a user message or monitor event)",
            "past the stall threshold before other work.",
            "On every other wakeup (a user message or monitor event), first compare the current time with each lane's last observed change; read and act on any lane silent past the stall threshold before other work.",
        ),
        (
            "orchestrator one-watcher and process convention",
            "Keep exactly one watcher per slate.",
            "follow the process-ending convention above.",
            "Keep exactly one watcher per slate. Replace a streaming watcher by letting its monitor expire on the harness's own schedule (Claude Code: within 30 minutes) and re-arming; bounded Bash passes exit naturally after their iteration limit. For an early harness monitor-stop (Claude Code: `TaskStop` on that monitor's task), follow the process-ending convention above.",
        ),
        (
            "orchestrator watcher deadline",
            "Pass the watcher the latest `{{deadline}}`",
            "never readiness.",
            "Pass the watcher the latest `{{deadline}}` among the slate's live lanes, never the earliest: `lane-watch.sh` takes one deadline, so the earliest would stop supervising every later lane and make each re-arm exit at once. A lane past its own deadline is capped by the dispatch-time clock check below, not by the watcher, and its spec leaves the watcher only if it has no open delivery PR. Keep both session and PR observation for retained lanes past that deadline. A `WALLCLOCK run: deadline <deadline> reached` event caps implementation time, not supervision of lanes with open delivery PRs: record their capped transitions and render their blockers before re-arming timed lanes with a later deadline. PR-only specs are re-armed regardless of that deadline until `PR-MERGED`, `PR-CLOSED`, or `PR-UNREADABLE`; an exit with outstanding active PR-only specs is an expiry to re-arm. `WATCH-COMPLETE run: no active specs` confirms that none remain. PR-only polling uses `--pr-interval-seconds` (default 300 seconds); timed lanes retain the fast cadence. `RATE-LIMITED github: until=<epoch>` pauses GitHub reads for the primary reset or secondary retry interval while local supervision continues. `PR-UNREADABLE <spec>: #<number> reason=<reason>` retires only that PR-only spec after six consecutive polls return definitive identity/access failures (NOT_FOUND, HTTP 404, or Could not resolve to a PullRequest or Repository). Temporary 5xx, timeout and transport failures stay degraded and keep polling at the PR-only cadence; they never retire a PR-only spec. A timed spec whose degradation window is exhausted keeps its existing `lane-watch: <label>` diagnostic and retires for the current process only. Other active specs keep polling; if none remain active, the watcher exits 1. The next re-arm with the same state file reads that timed spec again and resumes supervision once the read heals; a still-failing read retires it again in that process. Surface stderr on exit 1 and re-arm only after the failing read is reconciled. An exhausted shared Herdr-list episode retires the affected local specs for that process; other specs continue. Reconcile a `PR-UNREADABLE` spec’s access or identity before explicitly starting a new watch state. This event is never readiness.",
        ),
    )
    for name, start, end, expected in skill_ranges:
        pin_range(errors, name, skill, start, end, expected)
    pin_range(
        errors,
        "Herdr whole watcher restatement",
        herdr,
        "For multi-lane Dev Loop runs, use only the orchestrate skill's",
        "process-ending convention.",
        "For multi-lane Dev Loop runs, use only the orchestrate skill's `assets/lane-watch.sh`, invoked as that file. Prefer the harness streaming monitor (Claude Code: `Monitor`) only when its command can reach both `gh` and `herdr`. If it is sandboxed from either CLI, run finite background Bash passes outside that sandbox with `--iterations <n>`, capture their output, and reuse the same `<git-common-dir>/dev-flow-v2/slates/<slate>/lane-watch.state` on every re-arm. Events surface at pass end, so the pass length bounds how long a lane can wait on an approval. On every watcher expiry or nonterminal pass exit, re-arm first, before any other tool call, with the same state file; then check lane staleness before other work. Never inline the watcher loop or write a substitute. On every other wakeup, first compare the current time with each lane's last observed change; read and act on any lane silent past the stall threshold before other work. Keep exactly one watcher per slate. Replace a streaming watcher by letting its monitor expire on the harness's own schedule (Claude Code: within 30 minutes) and re-arming; bounded Bash passes exit naturally after their iteration limit. For an early harness monitor-stop (Claude Code: `TaskStop` on that monitor's task), follow the orchestrate skill's process-ending convention.",
    )

    for name, document in (("orchestrator", skill), ("Herdr", herdr)):
        pin_absent(errors, f"{name} restart deletion", document, "Each session's monitors end with that session")
        pin_absent(errors, f"{name} live-watcher deletion", document, "While another live session's watcher runs, arm none.")

    pin_once(errors, "Herdr heartbeat recovery", herdr, "Periodic `HEARTBEAT` summaries cover all lanes; a missing heartbeat means re-arm the watcher and investigate its exit, rather than assuming the lanes are healthy.")
    pin_once(errors, "orchestrator heartbeat recovery", skill, "A missing heartbeat means re-arm the watcher and investigate its exit, rather than assuming the lanes are healthy.")
    pin_once(
        errors,
        "shared watcher-state declaration",
        skill,
        "- **Watcher state:** `<git-common-dir>/dev-flow-v2/slates/<slate-id>/lane-watch.state`.",
    )
    pin_watcher_state_homes(errors, root)
    if "operator confirm that the previous session, its writers, and its lane watcher have stopped" not in norm(skill):
        errors.append("slate-lock recovery: lane watcher stop confirmation is missing")

    pin_once(
        errors,
        "watcher monitor includes existing stderr diagnostics",
        skill,
        "`bash <skill-dir>/assets/lane-watch.sh --state-file <git-common-dir>/dev-flow-v2/slates/<slate>/lane-watch.state --registry "
        "<kickoff-registry-snapshot> <deadline> <agent:branch:nonce:owner/repo:report-path:lane-label>... 2>&1`",
    )
    pin_once(
        errors,
        "cloud watcher monitor includes existing stderr diagnostics",
        (root / "ai/skills/universal/orchestrate/references/cloud-lanes.md").read_text(),
        r"```sh bash <skill-dir>/assets/lane-watch.sh --state-file <git-common-dir>/dev-flow-v2/slates/<slate-id>/lane-watch.state \ "
        r"--registry <kickoff-registry-snapshot> <deadline> \ "
        "'<lane>:claude/<lane-slug>:<nonce>:<owner/repo>:cloud' 2>&1 ```",
    )

    supervision = re.search(r"(?m)^## Persistent supervision\n(.*?)(?=^## |\Z)", skill, re.S)
    if supervision is None:
        errors.append("persistent supervision: section is missing")
    else:
        pin_once(errors, "unfiltered watcher output", supervision[1],
                 "Consume the watcher's output unfiltered; never hide events for a lane still in the current plan, including an idle handed-off lane.")
        pin_once(errors, "noise reduction contract", supervision[1],
                 "No noise reduction is shipped.")
    pin_sentinels(errors, root, skill, template)
    check_lane_status(errors, root)
    if errors:
        print("\n".join(f"FAIL: {error}" for error in errors), file=sys.stderr)
        return 1
    print("watcher rule pins passed; all rendered sentinels matched lane-watch.sh")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
