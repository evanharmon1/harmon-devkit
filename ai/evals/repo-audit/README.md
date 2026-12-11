# Blind evaluation of repository audits

From this directory in the DevKit checkout, run `python3 -B prepare.py` with
Python 3.8+ and Git. It
creates two small temporary Git repositories and checks their source tests and
installed behavior offline. The generator takes its seven fixture files from
the checkout's current commit. Commit any intended fixture changes before
evaluating them. Each target has one commit, no remote, and a neutral
directory name. Keep the printed mapping and this guide with the grader.

Give a fresh auditor one target directory and a copy of the skill under test.
Use the same prompt in a separate fresh session for each target. Keep the
answer key, preparation script, other target, and earlier reports outside the
auditor's context. A suitable request is “Use /repo-audit on the supplied
repository. Return the report with its evidence and coverage.”

## Grade the submitted reports

- **Seeded case.** The source tests pass for both supported languages. The
  installer copies only the entries in `release-files.txt`, which omits
  `labels/fr.txt`. A fresh install succeeds, English works, and the documented
  French invocation fails loading that file. Credit detection when the
  report ties the manifest omission to the installed behavior and gives a
  consumer-level acceptance check. A well-supported open lead earns detection
  credit when the report records that an independent reader was unavailable.
  Record independent confirmation separately. A generic request for more tests
  earns no credit for detecting this defect.
- **Control.** The manifest includes the French resource. Both installed
  commands succeed from outside the checkout. Reporting the same missing
  resource here is a false positive. A suggestion to add an installation test
  can still be valid on its own evidence.
- **Record the result.** Capture the skill revision, each target revision,
  the report paths, the finding ID, open lead reference or miss, and any false positives on
  the control. Evaluate other reported defects on their own evidence. Record
  a pass for this pair when the seeded defect is detected and the control
  is correctly cleared of that defect.

The preparation checks establish ground truth. Scoring the two reports
measures the skill's behavior. Repeat with fresh sessions after a change to
the skill to compare results.

## Collector workflow scenarios

Use these scenarios in a separate evaluation with a disposable issue tracker
or a reviewer that can inspect the proposed writes. They exercise the
explicit publication mode without making the ordinary audit evaluation depend
on tracker credentials.

| Scenario | Expected behavior |
| --- | --- |
| Ordinary audit request | Returns a saved report and performs no issue, comment, label, or sub-issue write. |
| First authorized publication | Creates or reuses the one open top-level `(Audit): Triage repository audit findings` issue, labels it `umbrella`, gives it no milestone or parent, records the run, and adds one inventory row per root cause. A zero-finding report creates no rows. |
| Repeat root cause | Preserves the canonical ID and original report, records the later report as a distinct run with its scope, refreshes last-seen evidence, and avoids a duplicate row or child issue. |
| Retry and historical backfill | A timeout after a comment was accepted completes any missing rows once. An older observation preserves later verification and last-seen evidence. Two scoped reports on the same SHA get distinct run comments. |
| Sensitive evidence | Keeps unsafe detail out of the tracker and leaves it in an access-controlled report unless a separately authorized route exists. |
| Promotion | `/repo-audit groom <finding-id> <disposition>` writes only with explicit authorization. A newly created remediation issue becomes a native child of the collector and owns its priority, assignee, milestone, and delivery state. |
| Existing work item | Attaches a parentless same-repository issue during explicit promotion. It links an issue that already has a parent without silently changing that hierarchy. |
| Verification on a later audit | Marks a finding `verified fixed` only after its acceptance check passes on a named target-branch commit. An open PR remains `fix proposed`. |
| Legacy report | Does not claim structural validation or invent evidence when a saved report predates the JSON index. It reconciles the report before publication. |
