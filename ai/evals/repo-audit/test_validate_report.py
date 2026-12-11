"""Exercise the shipped validator with a real disposable Git snapshot."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from fixture_git import git


VALIDATOR = Path(__file__).resolve().parents[2] / "skills/universal/repo-audit/assets/validate-report.py"
AREAS = "correctness security architecture maintainability tests performance delivery reliability".split()


class ReportTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.repo = self.root / "subject"
        self.repo.mkdir()

        git(self.repo, "init", "--quiet")
        original = self.repo / "source file.txt"
        original.write_text("published=true\n", encoding="utf-8")
        git(self.repo, "add", "source file.txt")
        git(self.repo, "commit", "-qm", "snapshot")
        revision = git(self.repo, "rev-parse", "HEAD").stdout.strip()
        original.unlink()
        (self.repo / "untracked").touch()
        self.index = {
            "revision": revision,
            "coverage": {area: {"status": "sampled", "reason": "Examined the consumer path."} for area in AREAS},
            "findings": [{
                "id": "run/F01", "priority": "P1", "originator": "first reader", "paths": ["source file.txt"],
                "evidence": "The consumer exits during startup.",
                "independent_review": {"status": "confirmed", "reviewer": "second reader",
                                       "evidence": "Traced the shipped file to its caller."},
            }],
        }
        self.report = f"# Audit\n\n<!-- audit-revision: {revision} -->\n\n<!-- audit-finding: run/F01 -->\n"

    def check(self, succeeds, expected_text=None):
        report = self.root / "report.md"
        index = self.root / "index.json"
        report.write_text(self.report, encoding="utf-8")
        index.write_text(json.dumps(self.index), encoding="utf-8")
        result = subprocess.run([sys.executable, str(VALIDATOR), "--repo", str(self.repo),
                                 "--report", str(report), "--index", str(index)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0 if succeeds else 1, result.stderr)
        if expected_text:
            self.assertIn(expected_text, result.stderr)

    def test_historical_snapshot_and_literals(self):
        self.report += "\nPrevious run/F02.\n\n~~~~markdown\n<!-- audit-finding: run/F03 -->\n~~~~\n"
        self.check(True)

    def test_markers_follow_markdown_line_and_list_boundaries(self):
        marker = "<!-- audit-finding: run/F01 -->"
        report = self.report
        self.report = report.replace(marker, "text\u2028" + marker)
        self.check(False, "index only")
        self.report = report.replace(marker, "- Evidence\n\n  ~~~\n  example\n    ~~~\n\n" + marker)
        self.check(True)

    def test_raw_html_cannot_supply_a_finding_marker(self):
        marker = "<!-- audit-finding: run/F01 -->"
        for example in (f"<pre>\n{marker}\n</pre>", f"<!-- example\n{marker}\n-->"):
            with self.subTest(example=example):
                self.report = f"<!-- audit-revision: {self.index['revision']} -->\n\n{example}"
                self.check(False, "raw HTML")

    def test_source_path_must_exist_at_named_revision(self):
        for path in ["untracked", "../index.json", "/tmp/file", "missing", "a/../source file.txt"]:
            with self.subTest(path=path):
                self.index["findings"][0]["paths"] = [path]
                self.check(False, "path absent")

    def test_partial_clone_stays_offline(self):
        git(self.repo, "config", "uploadpack.allowFilter", "true")
        partial = self.root / "partial"
        git(self.root, "clone", "--quiet", "--no-checkout", "--filter=tree:0",
            self.repo.as_uri(), str(partial), allow_file_transport=True)
        self.repo = partial
        packs = partial / ".git/objects/pack"
        original_objects = set(packs.iterdir())
        self.check(False)
        self.assertEqual(original_objects, set(packs.iterdir()))

    def test_external_evidence_and_empty_findings(self):
        self.index["findings"][0]["paths"] = []
        self.index["findings"][0]["evidence"] = "Documented runtime output in the operator transcript."
        self.check(True)
        self.index["findings"].clear()
        self.report = self.report.replace("<!-- audit-finding: run/F01 -->", "No confirmed findings.")
        self.check(True)

    def test_bidirectional_ids_and_duplicates(self):
        marker = "<!-- audit-finding: run/F01 -->"
        original = self.report
        for replacement, reason in [("", "index only"), (marker + "\n<!-- audit-finding: run/F02 -->", "report only"),
                                    (marker + "\n" + marker, "duplicate report finding")]:
            with self.subTest(replacement=replacement):
                self.report = original.replace(marker, replacement)
                self.check(False, reason)
        self.report = original
        self.index["findings"] *= 2
        self.check(False, "duplicated finding ID")

    def test_unanswered_coverage(self):
        self.index["coverage"]["tests"]["reason"] = ""
        self.check(False, "reason")
        self.index["coverage"]["tests"]["status"] = "passed"
        self.check(False, "invalid coverage")
        del self.index["coverage"]["tests"]
        self.check(False, "unanswered coverage")

    def test_high_priority_and_custom_scale_need_review(self):
        finding = self.index["findings"][0]
        finding["independent_review"]["status"] = "disputed"
        self.check(False, "confirmed independent review")
        finding["priority"] = "High"
        self.index["serious_priorities"] = ["High"]
        self.check(False, "confirmed independent review")
        finding["independent_review"]["status"] = "confirmed"
        del finding["independent_review"]["reviewer"]
        self.check(False, "reviewer")

    def test_revision_must_match(self):
        self.report = self.report.replace(self.index["revision"], "1" * 40)
        self.check(False, "revision marker")

    def test_caller_git_directory_does_not_select_snapshot(self):
        with patch.dict(os.environ, {"GIT_DIR": str(self.root / "unrelated.git")}):
            self.check(True)

    def test_repository_directory_is_the_checkout_root(self):
        root = self.repo
        alias = root.with_name(root.name.upper())
        if alias.exists() and alias.samefile(root):
            self.repo = alias
            self.check(True)
        (root / "nested").mkdir()
        for subdir in ("nested", ".git"):
            with self.subTest(subdir=subdir):
                self.repo = root / subdir
                self.check(False)

    def test_paths_use_utf8_even_in_an_ascii_locale(self):
        name = "caf\N{LATIN SMALL LETTER E WITH ACUTE}.txt"
        # Pass the filename as ASCII source with a Unicode escape. The child
        # creates it in UTF-8 even when the parent uses an ASCII filesystem locale.
        subprocess.run([sys.executable, "-E", "-X", "utf8", "-c",
                        "from pathlib import Path; Path(" + ascii(name) + ").touch()"],
                       cwd=self.repo, check=True)
        git(self.repo, "add", "--", "*.txt")
        git(self.repo, "commit", "-qm", "add UTF-8 path")
        revision = git(self.repo, "rev-parse", "HEAD").stdout.strip()
        self.report = self.report.replace(self.index["revision"], revision)
        self.index["revision"] = revision
        self.index["findings"][0]["paths"] = [name]
        with patch.dict(os.environ, {"LC_ALL": "C", "PYTHONUTF8": "0", "PYTHONCOERCECLOCALE": "0"}):
            self.check(True)

    def test_full_id_matches_repository_object_format(self):
        self.repo = self.root / "sha256"
        self.repo.mkdir()
        if git(self.repo, "init", "--quiet", "--object-format=sha256", check=False).returncode:
            self.skipTest("installed Git lacks SHA-256 repository support")
        (self.repo / "source file.txt").write_text("marker", encoding="utf-8")
        git(self.repo, "add", "source file.txt")
        git(self.repo, "commit", "-qm", "snapshot")
        full = git(self.repo, "rev-parse", "HEAD").stdout.strip()
        self.report = self.report.replace(self.index["revision"], full)
        self.index["revision"] = full
        self.check(True)
        self.report = self.report.replace(full, full[:40])
        self.index["revision"] = full[:40]
        self.check(False, "full object ID")

    def test_unknown_and_conflicting_priorities(self):
        finding = self.index["findings"][0]
        del finding["independent_review"]
        finding["priority"] = "[P1]"
        self.check(False, "undeclared priority")
        finding["priority"] = "Low"
        self.check(False, "undeclared priority")
        self.index["other_priorities"] = ["Low"]
        self.check(True)
        finding["priority"] = "P2"
        self.check(False, "undeclared priority")
        finding["priority"] = "Low"
        self.index["serious_priorities"] = ["low"]
        self.check(False, "both serious and ordinary")
        self.index["serious_priorities"] = ["P2"]
        finding["priority"] = "P2"
        self.check(False, "status")

    def test_independent_review_attribution(self):
        finding = self.index["findings"][0]
        for originator in ["", " SECOND READER "]:
            with self.subTest(originator=originator):
                finding["originator"] = originator
                self.check(False, "originator")
        del finding["originator"]
        self.check(False, "originator")


if __name__ == "__main__":
    unittest.main()
