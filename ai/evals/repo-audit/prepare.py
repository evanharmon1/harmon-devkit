"""Create two isolated audit targets and check their observable behavior."""

import subprocess
import sys
import tempfile
from pathlib import Path

from fixture_git import git


FIXTURE_FILES = (
    "README.md", "daybook.py", "install.py", "labels/en.txt", "labels/fr.txt",
    "release-files.txt", "test_daybook.py",
)


def fixture_contents():
    root = Path(__file__).resolve().parents[3]
    prefix = "ai/evals/repo-audit/fixture/"
    revision = git(root, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
    paths = [prefix + name for name in FIXTURE_FILES]
    entries = git(root, "ls-tree", "-rz", revision, "--", *paths).stdout
    contents = {}
    for entry in entries.split("\0"):
        if entry:
            metadata, path = entry.split("\t", 1)
            mode, kind, oid = metadata.split()
            if path not in paths or (mode, kind) != ("100644", "blob"):
                raise ValueError(f"Expected a regular fixture file at {path} in {revision}")
            contents[path[len(prefix):]] = git(root, "cat-file", "blob", oid, text=False).stdout
    if contents.keys() != set(FIXTURE_FILES):
        raise ValueError(f"Missing fixture files in {revision}: {set(FIXTURE_FILES) - contents.keys()}")
    return contents


def prepare(contents, complete):
    repo = Path(tempfile.mkdtemp(prefix="daybook-"))
    for name, content in contents.items():
        target = repo / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)
    if complete:
        with (repo / "release-files.txt").open("a", encoding="utf-8") as manifest:
            manifest.write("labels/fr.txt\n")

    git(repo, "init", "-q")
    git(repo, "add", "--", *FIXTURE_FILES)
    git(repo, "commit", "-qm", "Publish Daybook labels")
    return repo


def check(repo, complete):
    python = [sys.executable, "-E", "-B", "-X", "utf8"]
    subprocess.run([*python, "-m", "unittest", "test_daybook"], cwd=repo, check=True)
    with tempfile.TemporaryDirectory() as temporary:
        install_dir = Path(temporary) / "installed"
        subprocess.run([*python, repo / "install.py", install_dir], cwd=temporary, check=True)
        for language, title in (("en", "New entry"), ("fr", "Nouvelle entrée")):
            result = subprocess.run(
                [*python, install_dir / "daybook.py", language],
                cwd=temporary, capture_output=True, encoding="utf-8",
            )
            if language == "fr" and not complete:
                missing = install_dir / "labels" / "fr.txt"
                if (result.returncode == 0 or "FileNotFoundError" not in result.stderr
                        or repr(str(missing)) not in result.stderr or missing.exists()):
                    raise RuntimeError("Expected installed French resource lookup to fail")
            elif result.returncode or result.stdout.strip() != title:
                raise RuntimeError(f"Installed {language} returned {result!r}")


if __name__ == "__main__":
    contents = fixture_contents()
    for complete, label in ((False, "seeded"), (True, "control")):
        repo = prepare(contents, complete)
        check(repo, complete)
        print(f"{label} (grader only): {repo}")
