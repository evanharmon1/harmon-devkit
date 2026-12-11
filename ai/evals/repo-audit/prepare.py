"""Create two isolated audit targets and check their observable behavior."""

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def prepare(complete):
    fixture = Path(__file__).resolve().with_name("fixture")
    repo = Path(tempfile.mkdtemp(prefix="daybook-"))
    shutil.copytree(
        fixture, repo, dirs_exist_ok=True,
        ignore=shutil.ignore_patterns("__pycache__", "*.pyc", ".DS_Store"),
    )
    if complete:
        with (repo / "release-files.txt").open("a", encoding="utf-8") as manifest:
            manifest.write("labels/fr.txt\n")

    def git(*args):
        subprocess.run(["git", *args], cwd=repo, check=True)

    git("init", "-q")
    git("add", ".")
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.org",
        "-c", "commit.gpgsign=false", "commit", "-qm", "Publish Daybook labels")
    return repo


def check(repo, complete):
    python = [sys.executable, "-B"]
    subprocess.run([*python, "-m", "unittest", "test_daybook"], cwd=repo, check=True)
    with tempfile.TemporaryDirectory() as temporary:
        install_dir = Path(temporary) / "installed"
        subprocess.run([*python, repo / "install.py", install_dir], cwd=temporary, check=True)
        for language, title in (("en", "New entry"), ("fr", "Nouvelle entrée")):
            result = subprocess.run(
                [*python, install_dir / "daybook.py", language],
                cwd=temporary, capture_output=True, text=True,
            )
            if language == "fr" and not complete:
                if (result.returncode == 0 or "FileNotFoundError" not in result.stderr
                        or str(install_dir / "labels" / "fr.txt") not in result.stderr):
                    raise RuntimeError("Expected installed French resource lookup to fail")
            elif result.returncode or result.stdout.strip() != title:
                raise RuntimeError(f"Installed {language} returned {result!r}")


if __name__ == "__main__":
    for complete, label in ((False, "seeded"), (True, "control")):
        repo = prepare(complete)
        check(repo, complete)
        print(f"{label} (grader only): {repo}")
