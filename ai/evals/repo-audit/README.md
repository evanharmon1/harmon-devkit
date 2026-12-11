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
