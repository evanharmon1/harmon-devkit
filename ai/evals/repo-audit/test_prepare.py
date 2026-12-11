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


class FixtureTests(unittest.TestCase):
    def test_export_is_bound_to_committed_files_and_preserves_caller(self):
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp)
            source = scratch / "devkit"
            suite = source / "ai/evals/repo-audit"
            fixture = suite / "fixture"
            original = prepare.fixture_contents()
            # An inherited Git "ident" attribute would shorten this on commit.
            original["README.md"] += b"\n$Id: synthetic release $\n"
            for name, data in original.items():
                target = fixture / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)
            for script in ("prepare.py", "fixture_git.py"):
                shutil.copyfile(Path(__file__).with_name(script), suite / script)
            git(source, "init", "-q")
            git(source, "add", ".")
            git(source, "commit", "-qm", "baseline")
            head = git(source, "rev-parse", "HEAD").stdout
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


if __name__ == "__main__":
    unittest.main()
