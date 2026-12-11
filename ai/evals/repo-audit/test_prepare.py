"""Exercise the blind fixture generator with a dirty checkout and Git environment."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

import prepare
from fixture_git import git

SUITE = Path(__file__).resolve().parent


def seed_subject(repo, source_fixture):
    """Snapshot the proposed working files, including changes pending commit."""
    suite = repo / "ai/evals/repo-audit"
    contents = {}
    for name in prepare.FIXTURE_FILES:
        source = source_fixture / name
        if source.resolve(strict=True) != source or not source.is_file():
            raise ValueError(f"Expected a regular working file without symlinks: {source}")
        data = source.read_bytes()
        if name == "README.md":
            # Git's ident attribute would shorten this on commit.
            data += b"\n$Id: synthetic release $\n"
        target = suite / "fixture" / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        contents[name] = data
    for script in ("prepare.py", "fixture_git.py"):
        shutil.copyfile(SUITE / script, suite / script)
    git(repo, "init", "-q")
    git(repo, "add", ".")
    git(repo, "commit", "-qm", "baseline")
    return suite, contents


class FixtureTests(unittest.TestCase):
    def test_export_is_bound_to_committed_files_and_preserves_caller(self):
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp).resolve()
            source = scratch / "devkit"
            suite, original = seed_subject(source, SUITE / "fixture")
            fixture = suite / "fixture"
            head = git(source, "rev-parse", "HEAD").stdout
            denied = git(scratch, "ls-remote", source.as_uri(), check=False)
            self.assertNotEqual(denied.returncode, 0)
            (fixture / "labels/en.txt").write_bytes(b"local edit\n")
            (fixture / "answer-key").write_bytes(b"grader only\n")
            index = source / ".git/index"
            before = index.read_bytes()
            xdg = scratch / "user-config"
            (xdg / "git").mkdir(parents=True)
            (xdg / "git/attributes").write_text("README.md ident\n", encoding="ascii")
            (xdg / "git/ignore").write_text("labels/fr.txt\n", encoding="ascii")
            env = dict(os.environ, GIT_DIR=str(source / ".git"), GIT_WORK_TREE=str(source),
                       GIT_INDEX_FILE=str(index), GIT_CONFIG_COUNT="1",
                       GIT_CONFIG_KEY_0="commit.gpgsign", GIT_CONFIG_VALUE_0="true", TMPDIR=tmp,
                       XDG_CONFIG_HOME=str(xdg), PYTHONIOENCODING="cp1252")
            command = [sys.executable, "-E", "-B", "-X", "utf8", str(suite / "prepare.py")]
            result = subprocess.run(command, cwd=scratch, env=env, capture_output=True, encoding="utf-8")
            self.assertEqual(result.returncode, 0, result.stderr)
            subjects = [Path(line.split(": ", 1)[1]) for line in result.stdout.splitlines()]
            self.assertEqual(len(set(subjects)), 2)
            for subject in subjects:
                self.assertEqual(set(git(subject, "ls-files").stdout.splitlines()), set(original))
                self.assertEqual((subject / "labels/en.txt").read_bytes(), original["labels/en.txt"])
                for name in original:
                    blob = git(subject, "cat-file", "blob", f"HEAD:{name}", text=False).stdout
                    self.assertEqual(blob, (subject / name).read_bytes(), name)
                self.assertFalse((subject / "answer-key").exists())
            self.assertEqual(index.read_bytes(), before)
            self.assertEqual(git(source, "rev-parse", "HEAD").stdout, head)

            # Commit a link without requiring permission to create symlinks on Windows.
            blob = git(source, "hash-object", "-w", "--stdin", input="../answer-key").stdout.strip()
            git(source, "update-index", "--cacheinfo", f"120000,{blob},ai/evals/repo-audit/fixture/daybook.py")
            git(source, "commit", "-qm", "replace an expected file with a link")
            refusal = subprocess.run(command, cwd=scratch, env=env, capture_output=True, encoding="utf-8")
            self.assertNotEqual(refusal.returncode, 0)
            self.assertIn("Expected a regular fixture file", refusal.stderr)

    def test_broken_pending_resource_fails_precommit_fixture_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp).resolve()
            repo = scratch / "author"
            author_suite, _ = seed_subject(repo, SUITE / "fixture")
            french = author_suite / "fixture/labels/fr.txt"
            french.write_bytes(b"Incorrect title\n")
            self.assertNotEqual(git(repo, "show", "HEAD:ai/evals/repo-audit/fixture/labels/fr.txt",
                                    text=False).stdout, french.read_bytes())
            candidate_suite, _ = seed_subject(scratch / "candidate", author_suite / "fixture")
            result = subprocess.run(
                [sys.executable, "-E", "-B", "-X", "utf8", candidate_suite / "prepare.py"], cwd=scratch,
                env=dict(os.environ, TMPDIR=tmp), capture_output=True, encoding="utf-8",
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("FAIL: test_french", result.stderr)


if __name__ == "__main__":
    unittest.main()
