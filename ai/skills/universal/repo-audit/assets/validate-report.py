#!/usr/bin/env python3
"""Check an audit report and its JSON index against the named Git commit.

The report uses one standalone HTML comment per revision and finding:
    <!-- audit-revision: FULL_COMMIT_SHA -->
    <!-- audit-finding: 2026-12-10/F01 -->

The index has revision, coverage and findings fields. Each coverage entry
has a status and reason. Each finding has id, priority, evidence and paths.
P0/P1 and additional serious_priorities require an originator and an
independent_review with status "confirmed", a different reviewer and evidence.
Keep disputed candidates in the report's leads. See the skill for the
investigative procedure.
"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

REQUIRED_AREAS = {
    "correctness",
    "security",
    "architecture",
    "maintainability",
    "tests",
    "performance",
    "delivery",
    "reliability",
}
COVERAGE_STATES = {"examined", "sampled", "unverified", "inapplicable"}
FINDING_ID = r"[A-Za-z0-9][A-Za-z0-9._/-]*"
FULL_SHA = r"(?:[a-f0-9]{40}|[a-f0-9]{64})"


def fail_on_duplicate_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def text_field(record, field):
    value = record.get(field) if isinstance(record, dict) else None
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"expected nonempty text in {field!r}")
    return value


def string_list(value, field):
    if not isinstance(value, list) or any(
        not isinstance(item, str) or not item.strip() for item in value
    ):
        raise ValueError(f"expected a list of nonempty strings in {field!r}")
    return value


def source_files(repo, revision):
    # Ask Git about the audited tree. Do not open paths in the working copy,
    # follow symlinks, run filters, or require checkout of that commit.
    # Older Git versions do not honor GIT_NO_LAZY_FETCH. Disallow every
    # transport as well so a missing promisor object always fails offline.
    local_only = {
        key: value
        for key, value in os.environ.items()
        if not key.upper().startswith("GIT_")
    }
    local_only.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="")

    def git(*args):
        result = subprocess.run(
            ["git", "--no-replace-objects", "-C", str(repo), *args],
            env=local_only,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if result.returncode:
            raise ValueError(result.stderr.decode(errors="replace").strip())
        return result.stdout

    top_level = git("rev-parse", "--show-toplevel")
    if not repo.samefile(os.fsdecode(top_level[:-1])):
        raise ValueError("--repo must name the audited Git checkout root")
    if (
        git("rev-parse", "--verify", revision + "^{commit}").decode().strip()
        != revision
    ):
        raise ValueError(
            "revision must be the full object ID of a commit in the audited repository"
        )
    names = git("ls-tree", "--full-tree", "-rz", "--name-only", revision)
    return set(names.split(b"\0"))


def read_markers(report):
    revisions = []
    ids = set()
    fence = ""
    list_indent = 0
    # read_text normalizes CRLF and CR to LF. Unicode separators remain
    # characters within a Markdown line.
    for line in report.split("\n"):
        # Fenced examples can quote the marker syntax. Only declarations at
        # column one, outside an example, contribute to the report index.
        candidate = line.lstrip(" ")
        indent = len(line) - len(candidate)
        if fence:
            closing = candidate.rstrip(" \t")
            if (
                indent <= 3
                and closing.startswith(fence)
                and not closing.strip(fence[0])
            ):
                fence = ""
            continue
        # Markers belong at column one. A list item's nested blocks cannot
        # contain one, and their fence indentation is relative to the item.
        if list_indent and (not candidate or indent >= list_indent):
            continue
        list_indent = 0
        item = re.match(r" {0,3}(?:[-+*]|\d{1,9}[.)])( +|$)", line)
        if item:
            list_indent = item.start(1) + (
                len(item[1]) if 1 <= len(item[1]) <= 4 else 1
            )
            continue
        opener = re.match(r"(`{3,}|~{3,})(.*)$", candidate)
        if indent <= 3 and opener and (opener[1][0] == "~" or "`" not in opener[2]):
            fence = opener[1]
            continue
        if not line.startswith(("<!-- audit-revision:", "<!-- audit-finding:")):
            # Raw HTML blocks can quote a declaration at column one, including
            # in a multiline HTML comment. Use fenced examples in this format.
            if indent <= 3 and re.match(
                r"<(?:[!?]|/?[A-Za-z][A-Za-z0-9-]*(?:\s|/?>|$))", candidate
            ):
                raise ValueError(
                    "use a fenced code block for raw HTML in a validated report"
                )
            continue
        revision = re.fullmatch(r"<!-- audit-revision: (" + FULL_SHA + r") -->", line)
        if revision:
            revisions.append(revision[1])
            continue
        finding = re.fullmatch(r"<!-- audit-finding: (" + FINDING_ID + r") -->", line)
        if not finding:
            raise ValueError(f"malformed audit marker: {line!r}")
        if finding[1] in ids:
            raise ValueError(f"duplicate report finding marker: {finding[1]}")
        ids.add(finding[1])
    return revisions, ids


def validate(repo, index, report):
    revision = text_field(index, "revision")
    if not re.fullmatch(FULL_SHA, revision):
        raise ValueError("revision must be a full lowercase commit SHA")
    revisions, report_ids = read_markers(report)
    if revisions != [revision]:
        raise ValueError("expected one report revision marker matching the index")
    files = source_files(repo, revision)

    coverage = index.get("coverage")
    if not isinstance(coverage, dict):
        raise ValueError("coverage must be an object")
    missing = REQUIRED_AREAS.difference(coverage)
    if missing:
        raise ValueError("unanswered coverage areas: " + ", ".join(sorted(missing)))
    for area, entry in coverage.items():
        if not area.strip() or text_field(entry, "status") not in COVERAGE_STATES:
            raise ValueError(f"invalid coverage area or status: {area!r}")
        text_field(entry, "reason")

    serious = {"p0", "p1"}
    serious.update(
        item.strip().casefold()
        for item in string_list(
            index.get("serious_priorities", []), "serious_priorities"
        )
    )
    custom = "serious_priorities" in index or "other_priorities" in index
    ordinary = set() if custom else {"p2", "p3"}
    ordinary.update(
        item.strip().casefold()
        for item in string_list(index.get("other_priorities", []), "other_priorities")
    )
    if serious & ordinary:
        raise ValueError("a priority cannot be both serious and ordinary")
    if not isinstance(index.get("findings"), list):
        raise ValueError("findings must be a list")
    ids = set()
    for finding in index["findings"]:
        finding_id = text_field(finding, "id")
        if not re.fullmatch(FINDING_ID, finding_id) or finding_id in ids:
            raise ValueError(f"invalid or duplicated finding ID: {finding_id!r}")
        ids.add(finding_id)
        text_field(finding, "evidence")
        for path in string_list(finding.get("paths"), "paths"):
            if path.encode("utf-8", errors="surrogateescape") not in files or any(
                part in ("", ".", "..") for part in path.split("/")
            ):
                raise ValueError(
                    f"{finding_id}: path absent from audited tree: {path!r}"
                )
        priority = text_field(finding, "priority").strip().casefold()
        if priority not in serious | ordinary:
            raise ValueError(f"{finding_id}: undeclared priority {priority!r}")
        if priority in serious:
            originator = text_field(finding, "originator").strip().casefold()
            review = finding.get("independent_review")
            if text_field(review, "status") != "confirmed":
                raise ValueError(
                    f"{finding_id}: serious finding needs a confirmed independent review"
                )
            if text_field(review, "reviewer").strip().casefold() == originator:
                raise ValueError(f"{finding_id}: reviewer must differ from originator")
            text_field(review, "evidence")

    if ids != report_ids:
        raise ValueError(
            f"IDs differ: index only {sorted(ids - report_ids)}, report only {sorted(report_ids - ids)}"
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--repo",
        required=True,
        type=Path,
        help="local Git checkout containing the audited commit",
    )
    parser.add_argument(
        "--report", required=True, type=Path, help="dated Markdown report"
    )
    parser.add_argument("--index", required=True, type=Path, help="audit JSON index")
    args = parser.parse_args()
    try:
        index = json.loads(
            args.index.read_text(encoding="utf-8"),
            object_pairs_hook=fail_on_duplicate_keys,
        )
        validate(args.repo, index, args.report.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        print(f"validate-report: {error}", file=sys.stderr)
        return 1
    print("Report structure, coverage index, and source references passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
