#!/usr/bin/env bash
# Offline behavior tests for renovate-health.sh with stubbed gh and template fixtures.
set -euo pipefail
asset_dir="$(cd "$(dirname "$0")" && pwd)"
python3 -B - "$asset_dir" <<'PY'
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ASSETS = Path(sys.argv.pop())
spec = importlib.util.spec_from_file_location("fleet_report", ASSETS / "fleet-report.py")
report = importlib.util.module_from_spec(spec)
spec.loader.exec_module(report)

GH_STUB = r"""#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path

args = sys.argv[1:]
log = os.environ.get("TEST_GH_LOG")
if log:
    with Path(log).open("a") as handle:
        handle.write(json.dumps(args) + "\n")

if (args[:2] in (["issue", "edit"], ["issue", "create"])
        or any(arg.startswith(("-f", "-F", "--field", "--raw-field")) for arg in args)
        or any(arg in ("-X", "--method") and args[i + 1:i + 2] != ["GET"] for i, arg in enumerate(args))
        or any(arg.startswith(("-X", "--method=")) and arg not in ("-X", "-XGET", "--method=GET") for arg in args)):
    write_flag = os.environ.get("TEST_GH_WRITE_FLAG")
    if write_flag:
        Path(write_flag).touch()
    sys.exit(99)

mode = os.environ.get("TEST_GH_FAIL")
if mode == "no-cred":
    print("gh: not logged in", file=sys.stderr)
    sys.exit(1)
if mode == "403":
    print("gh: HTTP 403 Forbidden", file=sys.stderr)
    sys.exit(1)
if mode == "429":
    print("gh: HTTP 429 Too Many Requests", file=sys.stderr)
    sys.exit(1)
if mode == "bad-json":
    print("{broken")
    sys.exit(0)
if mode == "bad-shape":
    print('{"items": []}')
    sys.exit(0)
if mode == "empty-output":
    sys.exit(0)
if mode == "repo-view" and args[:2] == ["repo", "view"]:
    sys.exit(1)

if args == ["repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"]:
    print("demo/app")
    sys.exit(0)

if args[:3] == ["api", "--method", "GET"] and "--paginate" in args and "--slurp" in args:
    print(Path(os.environ["TEST_GH_ISSUES"]).read_text())
    sys.exit(0)

sys.exit(98)
"""

COPIER_STUB = r"""#!/usr/bin/env python3
import os
import pathlib
import sys

args = sys.argv[1:]
if os.environ.get("TEST_COPIER_FAIL"):
    sys.exit(1)
out = pathlib.Path(args[2])
out.mkdir(parents=True, exist_ok=True)
if not os.environ.get("TEST_COPIER_OMIT_RENOVATE"):
    (out / "renovate.json").write_text(pathlib.Path(os.environ["TEST_EXPECTED_JSON"]).read_text())
"""


class RenovateHealthTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.checkout = self.root / "repo"
        self.checkout.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.real_git = shutil.which("git")
        self.template = self.root / "template"
        self.template.mkdir()
        (self.template / "copier.yml").write_text("project_name: demo\n")
        (self.template / "renovate.json").write_text("{}\n")
        self.run_git(self.template, "init", "-q", "-b", "main")
        self.run_git(self.template, "add", ".")
        self.run_git(self.template, "commit", "-qm", "baseline")
        self.commit = self.run_git(self.template, "rev-parse", "HEAD").strip()
        self.run_git(self.template, "tag", "v1.2.3")
        self.run_git(self.template, "tag", "v3.0.0")

        self.expected = {
            "customManagers": [{"managerFilePatterns": ["x"]}],
            "schedule": ["before 4am"],
            "enabled": True,
        }
        (self.root / "expected.json").write_text(json.dumps(self.expected))
        (self.checkout / "renovate.json").write_text(json.dumps(self.expected))
        (self.checkout / ".copier-answers.yml").write_text(
            f"_commit: {self.commit}\n_src_path: https://github.com/evanharmon1/harmon-init\nproject_name: demo\n"
        )
        self.gh_path = self.write_exec(self.bin / "gh", GH_STUB)
        self.write_exec(self.bin / "copier", COPIER_STUB)
        self.issues_file = self.root / "issues.json"
        self.set_issues([[{"number": 42, "title": "Dependency Dashboard", "user": {"login": "renovate[bot]"}}]])
        self.gh_log = self.root / "gh-calls.log"
        self.write_flag = self.root / "write-attempt"

        self.env = {
            key: value for key, value in os.environ.items()
            if key not in ("HARMON_INIT", "HARMON_INIT_RECORDED_COMMIT", "ACCEPT_LEGACY_BASELINE")
        }
        self.env.update({
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "HARMON_INIT": str(self.template),
            "TEST_EXPECTED_JSON": str(self.root / "expected.json"),
            "TEST_GH_ISSUES": str(self.issues_file),
            "TEST_GH_LOG": str(self.gh_log),
            "TEST_GH_WRITE_FLAG": str(self.write_flag),
        })

    def run_git(self, repo, *args):
        return subprocess.check_output(
            [self.real_git, "-C", str(repo), "-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", *args],
            text=True, stderr=subprocess.PIPE,
        )

    def write_exec(self, path, content):
        path.write_text(content)
        path.chmod(0o755)
        return path

    def set_issues(self, payload):
        self.issues_file.write_text(json.dumps(payload))

    def run_probe(self, *extra_args, extra_env=None, repo="demo/app", cwd=None, checkout_arg=None):
        target = self.checkout if checkout_arg is None else checkout_arg
        cmd = [str(ASSETS / "renovate-health.sh"), "--gh", str(self.gh_path)]
        if target != "":
            cmd.extend(["--checkout", str(target)])
        if repo is not None:
            cmd.extend(["--repo", repo])
        cmd.extend(extra_args)
        env = dict(self.env)
        if extra_env:
            env.update(extra_env)
        result = subprocess.run(cmd, env=env, cwd=cwd, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = json.loads(result.stdout)
        self.assertEqual(len(rows), 1)
        data = {
            "version": 1,
            "run": {"release": "v1.0.0", "epic": {"repo": "demo/fleet", "number": 1}},
            "repositories": [{
                "repository": "demo/app",
                "tracking_issue": {"repo": "demo/app", "number": 2},
                "state": "working",
                "reconcile": rows,
            }],
        }
        report.validate(data)
        self.assertFalse(self.write_flag.exists(), "renovate-health must never issue mutating gh calls")
        return rows[0]

    def test_healthy_dashboard_authors_pagination_and_no_writes(self):
        for login, issues in [
            ("renovate[bot]", [[{"number": 42, "title": "Dependency Dashboard", "user": {"login": "renovate[bot]"}}]]),
            ("renovate-bot", [[{"number": 42, "title": "Dependency Dashboard", "user": {"login": "renovate-bot"}}]]),
            ("app/renovate", [
                [{"number": 99, "title": "Dependency Dashboard", "user": {"login": "renovate[bot]"}, "pull_request": {}}],
                [{"number": 42, "title": "Dependency Dashboard", "author": {"login": "app/renovate"}}],
            ]),
        ]:
            with self.subTest(login=login):
                self.gh_log.unlink(missing_ok=True)
                self.set_issues(issues)
                row = self.run_probe()
                self.assertEqual(row["item"], "renovate-health")
                self.assertTrue(row["probe"].startswith("pass:"))
                self.assertIn("healthy", row["probe"])
                self.assertIn("dashboard present (#42)", row["probe"])
                self.assertIn("renovate.json matches", row["probe"])
                self.assertEqual(row["action"], "none")
                self.assertEqual(row["class"], "observation")
                self.assertNotIn("task", row)
                calls = [json.loads(line) for line in self.gh_log.read_text().splitlines()]
                self.assertEqual(calls, [["api", "--method", "GET", "--paginate", "--slurp", "repos/demo/app/issues?state=open&per_page=100"]])

    def test_repo_resolution_without_flag_and_cwd_isolation(self):
        self.run_git(self.checkout, "init", "-q", "-b", "main")
        self.addCleanup(shutil.rmtree, self.checkout / ".git", ignore_errors=True)
        shadow = self.checkout / "json.py"
        shadow_flag = self.root / "shadow-json-ran"

        cases = [
            ("scp-origin", "git@github.com:org-one/app-one.git", {}, False, False, "pass:",
             [["api", "--method", "GET", "--paginate", "--slurp", "repos/org-one/app-one/issues?state=open&per_page=100"]]),
            ("https-origin", "https://github.com/org-two/app-two.git", {}, False, False, "pass:",
             [["api", "--method", "GET", "--paginate", "--slurp", "repos/org-two/app-two/issues?state=open&per_page=100"]]),
            ("ssh-origin", "ssh://git@github.com/org-three/app-three.git", {}, False, False, "pass:",
             [["api", "--method", "GET", "--paginate", "--slurp", "repos/org-three/app-three/issues?state=open&per_page=100"]]),
            ("gh-repo-view-fallback", None, {}, False, False, "pass:",
             [["repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
              ["api", "--method", "GET", "--paginate", "--slurp", "repos/demo/app/issues?state=open&per_page=100"]]),
            ("gh-repo-view-failure", None, {"TEST_GH_FAIL": "repo-view"}, False, False, "unknown: dashboard unknown",
             [["repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"]]),
            ("target-root-json-py-isolated", "git@github.com:org-four/app-four.git", {}, True, True, "pass:",
             [["api", "--method", "GET", "--paginate", "--slurp", "repos/org-four/app-four/issues?state=open&per_page=100"]]),
        ]
        for name, remote_url, extra_env, from_target, write_shadow, prefix, expected_calls in cases:
            with self.subTest(case=name):
                self.gh_log.unlink(missing_ok=True)
                shadow.unlink(missing_ok=True)
                shadow_flag.unlink(missing_ok=True)
                try:
                    self.run_git(self.checkout, "remote", "remove", "origin")
                except subprocess.CalledProcessError:
                    pass
                if remote_url is not None:
                    self.run_git(self.checkout, "remote", "add", "origin", remote_url)
                if write_shadow:
                    shadow.write_text(
                        f"import pathlib\npathlib.Path({str(shadow_flag)!r}).touch()\n"
                        "raise RuntimeError('shadowed json.py executed')\n"
                    )
                try:
                    row = self.run_probe(
                        repo=None,
                        extra_env=extra_env,
                        cwd=self.checkout if from_target else None,
                        checkout_arg="" if from_target else self.checkout,
                    )
                finally:
                    shadow.unlink(missing_ok=True)
                self.assertTrue(row["probe"].startswith(prefix), row["probe"])
                self.assertFalse(shadow_flag.exists(), "target root json.py must not be imported")
                calls = [json.loads(line) for line in self.gh_log.read_text().splitlines()]
                self.assertEqual(calls, expected_calls)

    def test_absent_dashboard_and_drift_class_precedence(self):
        cases = [
            (
                "absent-matching",
                [[{"number": 11, "title": "Dependency Dashboard", "user": {"login": "someone-else"}},
                  {"number": 12, "title": "Dependency Dashboard", "user": {"login": "renovate[bot]"}, "pull_request": {}}]],
                self.expected,
                "fail:",
                "dashboard absent",
                "renovate.json matches",
                "human-only",
                "pending",
                [],
            ),
            (
                "present-drifting",
                [[{"number": 42, "title": "Dependency Dashboard", "user": {"login": "renovate[bot]"}}]],
                dict(self.expected, customManagers=[{"fileMatch": ["x"]}], schedule=["at any time"]),
                "fail:",
                "dashboard present (#42)",
                "renovate.json drifts",
                "agent-apply",
                "pending",
                ["fileMatch", "managerFilePatterns", "schedule"],
            ),
            (
                "absent-and-drifting-human-only-wins",
                [[]],
                dict(self.expected, schedule=["at any time"]),
                "fail:",
                "dashboard absent",
                "renovate.json drifts",
                "human-only",
                "pending",
                ["schedule"],
            ),
        ]
        for name, issues, config, prefix, dash_sub, cfg_sub, expected_class, expected_action, keys in cases:
            with self.subTest(case=name):
                self.set_issues(issues)
                (self.checkout / "renovate.json").write_text(json.dumps(config))
                row = self.run_probe()
                self.assertTrue(row["probe"].startswith(prefix), row["probe"])
                self.assertIn(dash_sub, row["probe"])
                self.assertIn(cfg_sub, row["probe"])
                for key in keys:
                    self.assertIn(key, row["probe"])
                self.assertEqual(row["class"], expected_class)
                self.assertEqual(row["action"], expected_action)
                if expected_class == "human-only":
                    self.assertTrue(row.get("task"))
                else:
                    self.assertNotIn("task", row)

    def test_multiple_and_retitled_dashboards(self):
        cases = [
            (
                "multiple-exact",
                [[{"number": 10, "title": "Dependency Dashboard", "user": {"login": "renovate[bot]"}},
                  {"number": 42, "title": "Dependency Dashboard", "user": {"login": "renovate[bot]"}}]],
                "observation",
                "none",
                "dashboard present with multiple/retitled issues (#10, #42)",
            ),
            (
                "exact-plus-retitled",
                [[{"number": 127, "title": "(deps): Dependency Dashboard", "user": {"login": "renovate[bot]"}},
                  {"number": 561, "title": "Dependency Dashboard", "user": {"login": "renovate[bot]"}}]],
                "observation",
                "none",
                "dashboard present with multiple/retitled issues (#127, #561)",
            ),
            (
                "retitled-only-is-absent",
                [[{"number": 127, "title": "(deps): Dependency Dashboard", "user": {"login": "renovate[bot]"}}]],
                "human-only",
                "pending",
                "dashboard absent (retitled: #127)",
            ),
        ]
        for name, issues, expected_class, expected_action, expected_sub in cases:
            with self.subTest(case=name):
                self.set_issues(issues)
                row = self.run_probe()
                self.assertTrue(row["probe"].startswith("fail:"), row["probe"])
                self.assertIn(expected_sub, row["probe"])
                self.assertEqual(row["class"], expected_class)
                self.assertEqual(row["action"], expected_action)

    def test_config_structural_failures_are_drift(self):
        (self.checkout / "renovate.json").unlink()
        row = self.run_probe()
        self.assertTrue(row["probe"].startswith("fail:"), row["probe"])
        self.assertEqual(row["class"], "agent-apply")
        self.assertEqual(row["action"], "pending")

        (self.checkout / "renovate.json").write_text("{broken")
        row = self.run_probe()
        self.assertTrue(row["probe"].startswith("fail:"), row["probe"])
        self.assertEqual(row["class"], "agent-apply")

        (self.checkout / "renovate.json").unlink()
        (self.checkout / "external.json").write_text("{}")
        (self.checkout / "renovate.json").symlink_to("external.json")
        row = self.run_probe()
        self.assertTrue(row["probe"].startswith("fail:"), row["probe"])
        self.assertEqual(row["class"], "agent-apply")

    def test_unknown_dashboard_and_config_causes(self):
        for fail_mode in ("no-cred", "403", "429", "bad-json", "bad-shape", "empty-output"):
            with self.subTest(dashboard_fail=fail_mode):
                row = self.run_probe(extra_env={"TEST_GH_FAIL": fail_mode})
                self.assertTrue(row["probe"].startswith("unknown: dashboard unknown"), row["probe"])
                self.assertNotIn("healthy", row["probe"])
                self.assertEqual(row["class"], "observation")

        # Dashboard unknown + config drift -> unknown prefix, agent-apply (never human-only).
        (self.checkout / "renovate.json").write_text(json.dumps(dict(self.expected, schedule=["later"])))
        row = self.run_probe(extra_env={"TEST_GH_FAIL": "403"})
        self.assertTrue(row["probe"].startswith("unknown:"))
        self.assertEqual(row["class"], "agent-apply")
        self.assertEqual(row["action"], "pending")
        (self.checkout / "renovate.json").write_text(json.dumps(self.expected))

        # Missing required tools -> unknown.
        for tool in ("copier", "jq", "yq", "git"):
            with self.subTest(missing_tool=tool):
                restricted = self.root / f"no-{tool}"
                restricted.mkdir(exist_ok=True)
                for candidate in (
                    "bash", "python3", "git", "dirname", "grep", "awk", "cmp",
                    "cat", "chmod", "rm", "mkdir", "mktemp", "head", "printf",
                    "sed", "tr", "copier", "jq", "yq",
                ):
                    if candidate == tool:
                        continue
                    src = self.bin / candidate
                    if not src.exists():
                        found = shutil.which(candidate)
                        if found:
                            src = Path(found)
                    if src.exists() and not (restricted / candidate).exists():
                        (restricted / candidate).symlink_to(src)
                row = self.run_probe(extra_env={"PATH": str(restricted)})
                self.assertTrue(row["probe"].startswith("unknown:"), row["probe"])
                self.assertIn(f"required tool '{tool}' missing", row["probe"])
                self.assertEqual(row["class"], "observation")

        # Missing answers, missing _commit, tag without approval, non-canonical source, render failure, missing template config.
        answers = self.checkout / ".copier-answers.yml"
        answers.write_text("project_name: demo\n")
        self.assertTrue(self.run_probe()["probe"].startswith("unknown:"))
        answers.unlink()
        self.assertTrue(self.run_probe()["probe"].startswith("unknown:"))

        # Missing renovate.json + no _commit -> unknown.
        (self.checkout / "renovate.json").unlink()
        answers.write_text("project_name: demo\n")
        self.assertTrue(self.run_probe()["probe"].startswith("unknown:"))
        (self.checkout / "renovate.json").write_text(json.dumps(self.expected))

        answers.write_text("_commit: v1.2.3\n_src_path: https://github.com/evanharmon1/harmon-init\nproject_name: demo\n")
        env_no_local = {k: v for k, v in self.env.items() if k != "HARMON_INIT"}
        row = subprocess.run(
            [str(ASSETS / "renovate-health.sh"), "--checkout", str(self.checkout), "--repo", "demo/app", "--gh", str(self.gh_path)],
            env=env_no_local, text=True, capture_output=True,
        )
        self.assertEqual(row.returncode, 0, row.stderr)
        parsed = json.loads(row.stdout)[0]
        self.assertTrue(parsed["probe"].startswith("unknown:"), parsed["probe"])

        answers.write_text(f"_commit: {self.commit}\n_src_path: https://example.test/other/template\nproject_name: demo\n")
        parsed = json.loads(subprocess.run(
            [str(ASSETS / "renovate-health.sh"), "--checkout", str(self.checkout), "--repo", "demo/app", "--gh", str(self.gh_path)],
            env=env_no_local, text=True, capture_output=True, check=True,
        ).stdout)[0]
        self.assertTrue(parsed["probe"].startswith("unknown:"), parsed["probe"])

        answers.write_text(f"_commit: {self.commit}\n_src_path: https://github.com/evanharmon1/harmon-init\nproject_name: demo\n")
        env_no_local = {k: v for k, v in self.env.items() if k != "HARMON_INIT"}
        config_unknown_cases = [
            (
                "unreachable-canonical-clone",
                f"_commit: {self.commit}\n_src_path: https://github.com/evanharmon1/harmon-init\nproject_name: demo\n",
                dict(
                    env_no_local,
                    GIT_CONFIG_COUNT="1",
                    GIT_CONFIG_KEY_0="url.file:///nonexistent-canonical-harmon-init/.insteadOf",
                    GIT_CONFIG_VALUE_0="https://github.com/evanharmon1/harmon-init",
                ),
                "cannot snapshot canonical harmon-init",
            ),
            (
                "missing-harmon-init-dir",
                f"_commit: {self.commit}\n_src_path: https://github.com/evanharmon1/harmon-init\nproject_name: demo\n",
                dict(self.env, HARMON_INIT=str(self.root / "missing-harmon-init")),
                "prepared HARMON_INIT checkout is missing",
            ),
            (
                "unresolvable-template-ref",
                "_commit: 0000000000000000000000000000000000000000\n_src_path: https://github.com/evanharmon1/harmon-init\nproject_name: demo\n",
                self.env,
                "cannot resolve recorded template ref to a commit",
            ),
        ]
        for case_name, answers_text, case_env, expected_detail in config_unknown_cases:
            with self.subTest(config_unknown=case_name):
                answers.write_text(answers_text)
                proc = subprocess.run(
                    [str(ASSETS / "renovate-health.sh"), "--checkout", str(self.checkout), "--repo", "demo/app", "--gh", str(self.gh_path)],
                    env=case_env, text=True, capture_output=True,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                parsed = json.loads(proc.stdout)[0]
                self.assertTrue(parsed["probe"].startswith("unknown:"), parsed["probe"])
                self.assertIn(expected_detail, parsed["probe"])

        answers.write_text(f"_commit: {self.commit}\n_src_path: https://github.com/evanharmon1/harmon-init\nproject_name: demo\n")
        self.assertTrue(self.run_probe(extra_env={"TEST_COPIER_FAIL": "1"})["probe"].startswith("unknown:"))
        self.assertTrue(self.run_probe(extra_env={"TEST_COPIER_OMIT_RENOVATE": "1"})["probe"].startswith("unknown:"))

        # Dashboard known absent + config unknown -> unknown prefix, human-only preserved.
        self.set_issues([[]])
        row = self.run_probe(extra_env={"TEST_COPIER_FAIL": "1"})
        self.assertTrue(row["probe"].startswith("unknown:"))
        self.assertEqual(row["class"], "human-only")
        self.assertTrue(row.get("task"))


unittest.main()
PY
