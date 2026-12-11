# Validate a report

Keep the dated Markdown report as the readable record. Use a sibling JSON
index in the same access-controlled location to reconcile the confirmed
findings collected during review with the report that will be delivered.
Record leads and refutations in the report. Exclude them from the confirmed
inventory. Use synthetic or redacted evidence in both files.

Put one standalone marker near the report title and one immediately before
each confirmed finding. Replace the example values with the actual full
commit SHA and stable finding ID. Keep ordinary references to earlier
findings as plain text.

Use Markdown for the report body. Put raw HTML blocks and examples in fenced
code blocks so quoted declarations cannot be counted as confirmed findings.

```markdown
<!-- audit-revision: FULL_COMMIT_SHA -->

<!-- audit-finding: 2026-12-10/F01 -->
**2026-12-10/F01 · P1 · Published bundle omits a required file**
```

The JSON index has these fields.

| Field | Contents |
| --- | --- |
| `revision` | The same full lowercase commit SHA. |
| `coverage` | An object keyed by `correctness`, `security`, `architecture`, `maintainability`, `tests`, `performance`, `delivery`, and `reliability`. Add applicable specialized checks. Each entry has a `status` of `examined`, `sampled`, `unverified`, or `inapplicable` and a nonempty `reason`. Mirror these results in the report's coverage table. |
| `serious_priorities`, `other_priorities` | Omit both fields for the default P0–P3 scale. For a custom scale, list serious labels in `serious_priorities` and all other permitted labels in `other_priorities`. P0 and P1 always require review. An unknown label or one explicitly assigned to both lists fails validation. |
| `findings` | Array of confirmed findings, empty for a run with none. Each entry carries `id`, `priority`, a short `evidence` statement, and `paths` as repository-relative file paths at the audited revision. Use an empty array for exclusively external or runtime evidence and cite its source in `evidence`. |

Encode paths as UTF-8. For a Git name containing non-UTF-8 bytes, use
Python's UTF-8 `surrogateescape` representation in JSON (for example,
byte FF becomes `\udcff`). Path matching uses the committed bytes.

For each serious finding, record the `originator` and the separate reader's
disposition. An excerpt from a finding might look like this.

```json
{
  "originator": "delivery reviewer",
  "independent_review": {
    "status": "confirmed",
    "reviewer": "consumer-path reviewer",
    "evidence": "Checked both public install paths. Both read the same manifest and neither supplies the missing file."
  }
}
```

Run the installed skill's helper from any directory, using the checkout that
contains the audited commit and the actual report and index paths.
The helper reads local objects with Git transports disabled. Missing tree
objects in a partial clone leave the check unverified until a complete
snapshot is available.

```sh
python3 "$skill_dir/assets/validate-report.py" \
  --repo "$checkout" --report "$report" --index "$index"
```

Resolve a failed check before delivery or report exactly what remains
unverified. The helper checks the inventory, markers, coverage entries,
review fields and cited paths. The auditor still checks the prose against
the index, reads the source, and accounts for every candidate from the lens
notes. A successful structural check cannot establish a finding's truth.
