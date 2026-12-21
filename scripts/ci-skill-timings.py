#!/usr/bin/env python3
"""Stream a `task --verbose` run through unchanged and time each task (harmon-devkit#2358).

The Build workflow's test-skills job runs

    task test:project:skills --verbose 2>&1 | python3 -u scripts/ci-skill-timings.py

under `shell: bash` (GitHub runs it with `-eo pipefail`), so the job still fails
exactly when the task fails: this filter never decides the exit status. Every
input line is written to stdout as it arrives. Task's verbose mode prints
`task: "NAME" started`, `task: "NAME" finished` and `task: "NAME" failed: ...`
around each task's actual execution (concurrent tasks interleave; grouped
command output only arrives at the end), so the time between a task's start
and end lines on a monotonic clock is its run time.

At end of input it prints the run's elapsed time and every group slowest
first, excluding the invoked aggregate (the first task to start), which always
spans the whole run; with GITHUB_STEP_SUMMARY set, a brief table goes there
too. Only task names matching a plain identifier are recognized, so test
output cannot inject Markdown. Standard library only.
"""

from __future__ import annotations

import os
import re
import sys
import time

ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
MARKER = re.compile(r'^task: "(?P<name>[A-Za-z0-9:._-]+)" (?P<event>started|finished|failed)\b')


def duration(seconds: float) -> str:
    whole = int(round(seconds))
    return f"{whole // 60}m{whole % 60:02d}s"


class Timings:
    def __init__(self, clock=time.monotonic) -> None:
        self.clock = clock
        self.began = clock()
        self.started: dict[str, float] = {}
        self.ended: dict[str, tuple[float, str]] = {}

    def observe(self, line: str) -> None:
        match = MARKER.match(ANSI.sub("", line).strip())
        if not match:
            return
        name, event, now = match["name"], match["event"], self.clock()
        if event == "started":
            self.started.setdefault(name, now)
        elif name in self.started and name not in self.ended:
            self.ended[name] = (now, event)

    def rows(self) -> list[tuple[str, float, str]]:
        """Every group but the invoked aggregate, slowest first."""
        end = self.clock()
        rows = [
            (name, self.ended.get(name, (end, ""))[0] - start, self.ended.get(name, (end, "unfinished"))[1])
            for name, start in list(self.started.items())[1:]
        ]
        return sorted(rows, key=lambda row: (-row[1], row[0]))


def main() -> int:
    timings = Timings()
    stdin, stdout = sys.stdin.buffer, sys.stdout.buffer
    for raw in iter(stdin.readline, b""):
        stdout.write(raw)
        stdout.flush()
        timings.observe(raw.decode("utf-8", "replace"))
    rows = timings.rows()
    elapsed = duration(timings.clock() - timings.began)
    slowest = ", ".join(f"{name} {duration(seconds)}" for name, seconds, _ in rows[:3]) or "none observed"
    report = ["", f"== test-skills groups: {elapsed} elapsed; slowest: {slowest} =="]
    report += [f"  {duration(seconds):>8}  {event:<10}  {name}" for name, seconds, event in rows]
    stdout.write(("\n".join(report) + "\n").encode())
    stdout.flush()
    summary_file = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_file:
        with open(summary_file, "a", encoding="utf-8") as handle:
            handle.write(f"### test-skills groups ({elapsed})\n\n| Group | Elapsed | Result |\n| --- | --- | --- |\n")
            handle.writelines(f"| `{name}` | {duration(seconds)} | {event} |\n" for name, seconds, event in rows)
    return 0


if __name__ == "__main__":
    sys.exit(main())
