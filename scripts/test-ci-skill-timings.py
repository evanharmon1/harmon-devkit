#!/usr/bin/env python3
"""Tests for scripts/ci-skill-timings.py and its Build workflow wiring (harmon-devkit#2358).

Run by scripts/test-verify-ci-parity.sh (task test:verify-ci-parity). Covers:
  - the live workflow: test-skills pipes the single `task test:project:skills`
    invocation through the timing filter under `shell: bash` (pipefail), with
    TASK_CONCURRENCY 4 and a 60-minute timeout — removing the timing fails here;
  - a real tiny concurrent Taskfile run under bash pipefail: original output
    streams through, a failing task fails the pipeline, durations are per
    group, the slowest group is named, and the invoked aggregate is excluded;
  - a synthetic variable reaches a child task under --verbose;
  - colored marker lines, and names that are not plain identifiers ignored.
Standard library only.
"""

from __future__ import annotations

import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FILTER = ROOT / "scripts" / "ci-skill-timings.py"
WORKFLOW = ROOT / ".github" / "workflows" / "build.yml"
PIPE = "task test:project:skills --verbose 2>&1 | python3 -u scripts/ci-skill-timings.py"

spec = importlib.util.spec_from_file_location("ci_skill_timings", FILTER)
timings = importlib.util.module_from_spec(spec)
spec.loader.exec_module(timings)


def job_block(text: str, job: str) -> list[str]:
    lines, on = [], False
    for line in text.splitlines():
        if re.match(rf"^  {re.escape(job)}:\s*$", line):
            on = True
            continue
        if on and re.match(r"^  [^ #]", line):
            break
        if on:
            lines.append(line)
    return lines


class WorkflowWiring(unittest.TestCase):
    def setUp(self) -> None:
        self.block = job_block(WORKFLOW.read_text(encoding="utf-8"), "test-skills")
        self.assertTrue(self.block, "build.yml has no test-skills job")

    def test_single_invocation_through_the_filter(self) -> None:
        runs = [line.strip() for line in self.block if re.match(r"^\s+(- )?run: task ", line)]
        self.assertEqual(runs, [f"- run: {PIPE}"], "test-skills must run the skills group once, through the timing filter")

    def test_pipefail_shell_concurrency_and_timeout(self) -> None:
        self.assertIn("        shell: bash", self.block, "without shell: bash the pipe loses pipefail and hides failures")
        self.assertIn('          TASK_CONCURRENCY: "4"', self.block)
        self.assertIn("    timeout-minutes: 60", self.block)


@unittest.skipUnless(shutil.which("task"), "the task binary is required for the live fixture")
class ConcurrentFixture(unittest.TestCase):
    # Paths reach bash as positional arguments ($1 interpreter, $2 filter),
    # never spliced into the command text.
    TIMED = 'task "$3" --verbose 2>&1 | "$1" -u "$2"'

    def run_fixture(self, taskfile: str, command: str, target: str, env: dict | None = None) -> subprocess.CompletedProcess:
        directory = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, directory, True)
        (directory / "Taskfile.yml").write_text(taskfile, encoding="utf-8")
        # A fixture never writes to the real step summary it may run under.
        inherited = {key: value for key, value in os.environ.items() if key != "GITHUB_STEP_SUMMARY"}
        return subprocess.run(
            ["bash", "-eo", "pipefail", "-c", command, "bash", sys.executable, str(FILTER), target],
            cwd=directory, capture_output=True, text=True,
            env={**inherited, "TASK_CONCURRENCY": "2", **(env or {})},
        )

    def test_failure_propagates_and_groups_are_timed(self) -> None:
        result = self.run_fixture(
            'version: "3"\noutput: group\ntasks:\n  all:\n    deps: [slow, broken]\n'
            '  slow:\n    cmds: ["sleep 2", "echo SLOW-OUT"]\n'
            '  broken:\n    cmds: ["echo BROKEN-OUT", "exit 3"]\n',
            self.TIMED, "all",
        )
        self.assertNotEqual(result.returncode, 0, "a failing task must fail the pipeline")
        out = result.stdout
        for original in ("SLOW-OUT", "BROKEN-OUT", 'task: "broken" failed'):
            self.assertIn(original, out, "original output must stream through")
        report = out[out.index("== test-skills groups:"):]
        # Wall-clock sleeps get only an ordering and a lower bound, never an
        # upper one; exact arithmetic is tested on a fake clock below.
        self.assertRegex(report, r"slowest: slow \d+m\d\ds, broken \d+m\d\ds ==")
        self.assertNotRegex(report, r"slowest: slow 0m00s")
        self.assertRegex(report, r"\s+finished\s+slow\n")
        self.assertRegex(report, r"\s+failed\s+broken\n")
        self.assertNotRegex(report, r"\sall\n", "the invoked aggregate is not a group")

    def test_success_and_step_summary(self) -> None:
        summary_file = Path(tempfile.mkdtemp()) / "summary.md"
        self.addCleanup(shutil.rmtree, summary_file.parent, True)
        result = self.run_fixture(
            'version: "3"\ntasks:\n  all:\n    deps: [one, two]\n  one:\n    cmds: ["echo ONE"]\n  two:\n    cmds: ["echo TWO"]\n',
            self.TIMED, "all", env={"GITHUB_STEP_SUMMARY": str(summary_file)},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("ONE", result.stdout)
        table = summary_file.read_text(encoding="utf-8")
        self.assertIn("| `one` |", table)
        self.assertNotIn("| `all` |", table)

    def test_verbose_passes_a_child_variable_through(self) -> None:
        taskfile = 'version: "3"\ntasks:\n  probe:\n    cmds: [\'printf "%s" "$CI_TIMINGS_PROBE"\']\n'
        sentinel = {"CI_TIMINGS_PROBE": "probe-value"}
        plain = self.run_fixture(taskfile, 'task "$3"', "probe", env=sentinel)
        timed = self.run_fixture(taskfile, self.TIMED, "probe", env=sentinel)
        self.assertEqual(plain.returncode, 0, plain.stderr)
        self.assertEqual(timed.returncode, 0, timed.stderr)
        self.assertIn("probe-value", plain.stdout)
        self.assertIn("probe-value", timed.stdout)


class Parsing(unittest.TestCase):
    def test_colored_markers_identifiers_and_monotonic_ordering(self) -> None:
        ticks = iter([0.0, 0.5, 1.0, 1.5, 9.0, 9.5, 12.0])
        recorder = timings.Timings(clock=lambda: next(ticks))
        recorder.observe('task: "test:project:skills" started')
        recorder.observe('\x1b[32mtask: "a" started\x1b[0m')
        recorder.observe('task: "b" started')
        recorder.observe('\x1b[1;31mtask: "b" failed: exit status 1\x1b[0m')
        recorder.observe('task: "a" finished')
        recorder.observe('task: "x|`](evil)" started')
        recorder.observe('task: [a] echo task: "c" started')
        rows = recorder.rows()
        self.assertEqual([(name, event) for name, _, event in rows], [("a", "finished"), ("b", "failed")])
        self.assertEqual([seconds for _, seconds, _ in rows], [8.5, 7.5])


if __name__ == "__main__":
    unittest.main(verbosity=1)
