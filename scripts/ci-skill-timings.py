#!/usr/bin/env python3
"""Stream a `task --verbose` run through unchanged and time each task (harmon-devkit#2358).

Each Build skills job invokes its own aggregate, for example

    task test:project:skills:tooling --verbose 2>&1 | python3 -u scripts/ci-skill-timings.py

under `shell: bash` (GitHub runs it with `-eo pipefail`), so the job still fails
exactly when the task fails: this filter never decides the exit status. Every
input line is written to stdout as it arrives.

Task's verbose mode announces `task: "NAME" started` as soon as a dependency is
scheduled, before it waits for a TASK_CONCURRENCY worker, so that line is not
when the work began (on a live run a group announced at 15:53:00 ran its first
command at 16:04:51). A group's time therefore runs from its first command line,
`task: [NAME] ...`, which Task prints unbuffered as the command starts, to its
`task: "NAME" finished` or `failed: ...` line; a later command never resets it.
Only a name Task announced and has not yet ended can start a timer, so nested
or grouped output replayed after a group finishes is not mistaken for a start,
and a task that never ran a command is not timed.

At end of input it prints the run's elapsed time and every timed group slowest
first, excluding the invoked aggregate (the first task announced), which spans
the whole run; with GITHUB_STEP_SUMMARY set, a brief table goes there too.
Only task names matching a plain identifier are recognized, so test output
cannot inject Markdown. Standard library only.
"""

from __future__ import annotations

import os
import re
import sys
import time

ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
NAME = r"[A-Za-z0-9:._-]+"
MARKER = re.compile(rf'^task: "(?P<name>{NAME})" (?P<event>started|finished|failed)\b')
COMMAND = re.compile(rf"^task: \[(?P<name>{NAME})\] ")


def duration(seconds: float) -> str:
    whole = int(round(seconds))
    return f"{whole // 60}m{whole % 60:02d}s"


class Timings:
    def __init__(self, clock=time.monotonic) -> None:
        self.clock = clock
        self.began = clock()
        self.announced: list[str] = []
        self.ran: dict[str, float] = {}
        self.ended: dict[str, tuple[float, str]] = {}

    def observe(self, line: str) -> None:
        text = ANSI.sub("", line).strip()
        marker = MARKER.match(text)
        if marker:
            name, event = marker["name"], marker["event"]
            if event == "started":
                if name not in self.announced:
                    self.announced.append(name)
            elif name in self.ran and name not in self.ended:
                self.ended[name] = (self.clock(), event)
            return
        command = COMMAND.match(text)
        if command:
            name = command["name"]
            if name in self.announced and name not in self.ran and name not in self.ended:
                self.ran[name] = self.clock()

    def rows(self) -> list[tuple[str, float, str]]:
        """Every timed group but the invoked aggregate, slowest first."""
        end = self.clock()
        aggregate = self.announced[0] if self.announced else None
        rows = []
        for name, start in self.ran.items():
            if name == aggregate:
                continue
            stop, event = self.ended.get(name, (end, "unfinished"))
            rows.append((name, stop - start, event))
        return sorted(rows, key=lambda row: (-row[1], row[0]))


def main(stdin=None, stdout=None, clock=time.monotonic) -> int:
    stdin = stdin or sys.stdin.buffer
    stdout = stdout or sys.stdout.buffer
    timings = Timings(clock)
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
