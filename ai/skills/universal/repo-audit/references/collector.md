# Evergreen repository audit collector

Use this workflow when a maintainer asks to publish a specific saved report or
groom a named finding. Use the target repository's issue workflow, including
`/track-work` where available. A plain audit ends with its report.

## Find the standing parent

Keep one open, top-level issue per repository named
**(Audit): Triage repository audit findings**, labeled `umbrella`. It has no
parent or milestone of its own. Keep it open when the queue is empty. New
remediation issues become native sub-issues when a maintainer promotes a finding.

Before publishing, search all issue states for the exact title in the target
repository. Reuse the canonical open issue. Follow a closed duplicate to its
canonical issue. If the only collector was closed, confirm its intended
disposition before reopening or replacing it. Resolve ambiguous matches,
incomplete reads, or conflicting metadata before writing. On the first
authorized publication, create the parent through the repository's issue
authoring and classification workflow.

## Publish a saved report

1. Identify the repository, audit date, report or run ID, full audited SHA,
   scope, and immutable report link. Check that the report belongs to that
   repository. Run the [report validator](report-validation.md) on the saved
   report and index against the audited revision. For a historical report
   known to predate the index, reconcile its IDs and evidence by hand and
   disclose that limitation. A missing current index or failed validation
   needs resolution before publication.
2. Check what the tracker audience can see. Use a durable, sanitized report
   when the original contains restricted information. Screen the link itself
   as well as its destination, scope, titles, and evidence. When no safe
   reference is available, leave that material in its approved location and
   tell the maintainer privately what could be published. Use only confirmed
   findings in the inventory. Leads and refutations stay in the report.
3. Find each confirmed root cause by its broken contract, earlier IDs and any
   issue already tracking its fix. On first capture, add a row with its
   original finding ID, audit severity, one-line consequence, original report
   link, last-seen evidence and disposition. New entries start **untriaged**
   unless an existing issue or verified disposition already applies. On a
   repeat, keep the canonical ID, original evidence and grooming decision.
   Link the new observation and its report-local ID. A historical backfill
   leaves a newer last-seen observation or verification intact.
4. Record one dated comment per run with its full SHA, scope, safe report link
   and captured IDs. Use the repository and immutable report identifier as the
   run key. Multiple runs on one revision need distinct report identifiers,
   even if they share a date. Replaying the same report later keeps its key.
   For a published run with zero findings, record the run and leave the rows
   as they were.
5. Before each write, read the current collector body and its paginated
   comments. Reconcile the exact run comment and each intended row
   independently. If the comment already exists, reuse it and finish any
   missing rows. If the rows are present, add only a missing comment. For an
   older entry without a run key, match its immutable report link, revision
   and scope. Stop on an ambiguous match. Preserve unrelated body text and
   serialize edits to the inventory. On a concurrent edit or uncertain write,
   reread and reconcile before retrying. Verify the final comment and rows.

## Groom one finding

A maintainer can leave an entry untriaged indefinitely. Record a deferral with
a reason or revisit trigger, an accepted risk with the decision maker and
revisit condition, or a dismissal with its evidence. Promote when the finding
needs priority, assignment, discussion, or scheduling. Its severity describes
the consequence in the audited revision. Priority belongs to the backlog.

For an explicit promotion, search open and closed issues for the root cause
and original finding ID before creating anything. Create an ordinary issue
only if needed, with the finding ID, impact, safe evidence and acceptance
check. Record its number. Attach a new issue or an existing parentless issue
in the same repository as a **native GitHub sub-issue**. Read its parent
before attaching and verify the relationship afterward. Preserve an existing
different parent or cross-repository hierarchy and link the issue directly in
the row. On partial failure, resume with the known issue and verify each
missing link before retrying. The collector row points to the delivery issue,
which owns current priority, assignee, milestone and delivery status. Add a
milestone to selected issues when the maintainer commits to a batch.

A later audit can verify a fix by running the original acceptance check on
a named target-branch commit. Record that commit against the original ID in
the saved report and, on explicit publication, the collector. Preserve that
evidence if a subsequent audit finds a regression. Link the new observation
and surface it for triage. A skipped surface keeps its earlier disposition.
An open PR is evidence of a proposed fix.
