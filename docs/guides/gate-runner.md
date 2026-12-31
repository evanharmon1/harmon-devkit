# Gate runner — starting a gate only when the machine has room

Several sessions on one machine each run `task verify`, and together they can
take more memory and CPU than the machine has. The gate runner is one command
that sits in front of a gate: it waits until the machine has room, runs
`task <gate>`, and ends the way the gate did. It is
`ai/skills/universal/dev-flow-support/assets/gate-runner.mjs`, and it travels
with the vendored skills.

**Every heavy gate that the dev-flow skills start goes through the runner**
(since [harmon-devkit#2541](https://github.com/evanharmon1/harmon-devkit/issues/2541)):
the lane's full gate, the round-push broker's gate for a code push, and the
`task verify` that standardize-repo's `verify-applied.sh` runs in the
repository it checks. Who runs which command is stated once, in
`ai/skills/universal/dev-flow-support/SKILL.md` § "Starting a gate". By hand:

```sh
node ai/skills/universal/dev-flow-support/assets/gate-runner.mjs run verify
```

In a repository that vendors the skills, the same file is under
`.claude/skills/dev-flow-support/assets/` or `.agents/skills/dev-flow-support/assets/`.
What follows `--` goes to the gate as its own arguments
(`task <gate> -- <arguments>`), so it cannot name a second gate. To see what
the runner would do on this machine without running anything:

```sh
node ai/skills/universal/dev-flow-support/assets/gate-runner.mjs status
```

The runner is cooperative. It protects sessions that use it from each other;
it does not stop anyone from running `task verify` directly.

## The two modes

The runner reports which mode it is in, on every run and in `status`. The
orchestrator's opening announcement reads the `statement` of `status --json`.

- **Reserved.** Runners that share one directory each take a slot in it before
  their gate starts, so two gates are never admitted into the same room. The
  mode is reserved only when the operator named the directory in
  `DEVFLOW_GATE_DIR` or the machine file and the directory works.
- **Best effort.** Without a named directory the runner cannot know what other
  containers are doing. It still takes a slot in a directory of its own user
  (`~/.local/state/dev-flow/gates`), so clones inside one container queue
  behind each other, and it waits while the machine's memory or load says the
  machine is busy. Two runners in different containers can still start at the
  same moment. This mode reduces overload and does not rule it out.

A named directory that cannot be used never counts as reserved: the mode is
best effort and the runner says why.

## Optional machine file

To share settings across checkouts, put **`~/.config/dev-flow/machine.toml`**
in the runner user's home directory on each host or container. The runner
never searches the checkout. Without the file, detection and defaults stay
the same. Every key is optional. Use one assignment per line.

```toml
gate_dir = "/var/lib/dev-flow-gates"
cores = 4
memory_mb = 8192
keep_free = 0.25
cost_runs = 5
```

- `gate_dir` names an absolute path to the existing shared directory.
  The mount and lock checks below still apply.
- `cores` and `memory_mb` are positive integer limits on slot capacity.
  `cores` also caps each gate's `TASK_CONCURRENCY` and `DEVFLOW_GATE_WORKERS`.
  Memory is in MiB after the free share is set aside. These limits can
  only lower detected capacity. They leave live load and memory checks,
  missing readings, control group limits and slate ceilings in force.
- `keep_free` sets the share of detected memory to keep free, from 0 up
  to but excluding 1 (default 0.25).
- `cost_runs` sets the number of green runs required to lower the memory
  estimate, an integer from 1 to 32 (default 5).

`DEVFLOW_GATE_DIR`, `DEVFLOW_GATE_KEEP_FREE` and `DEVFLOW_GATE_COST_RUNS`
override their respective file values. A smaller positive `TASK_CONCURRENCY`
still limits workers. Use the same effective directory for all lanes.

**During rollout, keep `DEVFLOW_GATE_DIR` set to the shared directory**
until every participating runner supports the file. This includes the
merge-base copy used by the round-push broker. Older copies would otherwise
use a private directory and miss slots counted toward the slate ceiling.
Wait until all copies support the file before relying on `cores` to limit
workers. Older copies ignore that cap and share the same cost history.

`run` and machine `status` read the file once per invocation and validate
even overridden keys. An unknown, repeated or invalid setting stops the
command with exit 125 and identifies the key and line. An unreadable file
also stops the command. The home path must be absolute. A file symlink
must resolve to a regular file, and links at `.config` or `dev-flow` must
resolve to directories.
Use `status --json` to check `directory.path` and
`machine.capacity` before starting a gate.

Tests that set `DEVFLOW_GATE_PROBE_ROOT` read `.config/dev-flow/machine.toml`
under that simulated root alongside `proc` and `sys`. They never fall back
to the caller's machine file.

## Mounting a shared directory

A host that runs orchestrations in more than one container should mount one shared directory
into each of them and name it in the machine file or `DEVFLOW_GATE_DIR`. For a devcontainer:

```jsonc
"mounts": ["source=/srv/dev-flow-gates,target=/var/lib/dev-flow-gates,type=bind"],
"containerEnv": { "DEVFLOW_GATE_DIR": "/var/lib/dev-flow-gates" }
```

The directory must:

- exist before a gate runs. The runner never creates a named directory.
- be on a local filesystem of the one kernel every container shares. The slots
  are kernel file locks. A network share, or a Windows path under WSL, may not
  carry them.
- be writable by every user that runs gates in it, the `slots` directory
  inside it included. Create both on the host so that every user can use
  them:

  ```sh
  install -d -m 1777 /srv/dev-flow-gates /srv/dev-flow-gates/slots
  ```

  A directory that root made with the usual mode cannot be written by the
  users in the containers, and the runner then reports best-effort mode and
  says why.
- stay in place while a gate runs. Do not remove or remake it then: a runner
  that takes a lock in the new directory does not see the gates that hold
  their locks in the old one.

**The runner cannot tell that the directory is really shared.** It tests that
a lock in the directory excludes a second one, which shows that locks work
there. It does not show that another container sees the same directory: when
the mount is missing and the image has a directory of that name, each
container reports reserved mode and counts only its own gates. Prove the mount
once, by hand. Start a gate in one container and, while it runs, ask the other:

```sh
node ai/skills/universal/dev-flow-support/assets/gate-runner.mjs status --json
```

The gate of the first container has to be listed under `slots.held`. If the
list is empty, the two containers do not share the directory.

The runner reads and removes only its own slot files in `slots`
(`<id>.slot.json`). The attempts of a counted gate are not kept here: they
are in the git directory of each repository (see "Counted gates").

On a host that is not a container, name any directory of your own the same
way. The runner needs `flock` from util-linux; without it no slots are taken.

## What admission checks

A gate is admitted when all of these hold.

1. **The slots.** The cores and memory of the gates that hold a slot, plus this
   gate, fit inside this machine's cores and the memory left after the kept
   share. A slot states the gate's reservation at admission, and every runner counts
   that against the machine it sees itself.
2. **Memory.** Available memory, less what is taken off, less what the gate
   asks for, still leaves the kept share.
3. **Load.** The whole part of the 1 minute load average, plus what is taken
   off, plus what the gate asks for, does not exceed the machine's processors.
   The load belongs to the whole machine, so it is set against the machine's
   processors and never against a container's quota.

Memory and load are what see work that took no slot. Two rules say what a gate
asks for and what is taken off:

- **A gate asks for its reservation, but never for more than half of the
  machine.** For memory the machine is what is left after the kept share; for
  the load it is the machine's processors. No machine is ever found all free,
  so a class that fills a small machine can still start on it. The slots are
  not changed by this: they count the full need, so such a class still runs
  alone. The price: on a machine below about 22 GB a heavy gate may use up
  part of the kept share, and below about 13 GB it can start with less
  memory available than it reserved.
- **Every gate takes off what all held slots reserve.** Gates that start
  together have not used what they reserved yet, so it is not free, whatever
  the classes are: a `security` started right after a `verify` waits for what
  the `verify` reserved. A gate that already uses what it reserved is counted
  twice this way, once in the slots and once in the reading. That errs on the
  safe side, and it has a price too: a light gate can wait beside a running
  `verify` although there is room. The runner is for heavy gates. A light
  gate, such as `check` or the secret scan, can be started with `task`
  directly, and nothing requires it to go through the runner.

With initial estimates, nothing held and the default share, here is the least available
memory a gate starts with, and the load it starts below.

| Machine | light | medium | heavy |
|---|---|---|---|
| 2 processors, 3900 MB | 1999 MB, load below 2 | 2438 MB, 2 | 2438 MB, 2 |
| 4 processors, 11000 MB | 3774 MB, 4 | 5822 MB, 3 | 6875 MB, 3 |
| 4 processors, 15900 MB | 4999 MB, 4 | 7047 MB, 3 | 9938 MB, 3 |
| 6 processors, 15900 MB | 4999 MB, 6 | 7047 MB, 5 | 9938 MB, 4 |
| 8 processors, 7900 MB | 2999 MB, 8 | 4938 MB, 7 | 4938 MB, 5 |
| 28 processors, 48128 MB | 13056 MB, 28 | 15104 MB, 27 | 20224 MB, 25 |

The kept share of memory is 25%. `DEVFLOW_GATE_KEEP_FREE` sets another share,
from 0 up to but not including 1. A value outside that range is refused; it is
never replaced by the default. Where the memory of the table is rarely
available on a machine, a lower share is the way out; the wait line shows the
numbers.

### What is read

- Memory comes from `/proc/meminfo` and is lowered to a control group limit
  (version 2) when one applies. Use under a limit is counted without
  inactive file cache. Active file cache counts as use.
- The machine's processors come from `/sys/devices/system/cpu/online`.
- The cores that count for the slots are the processors of the runner's
  control group, lowered by its CPU quota.
- Load is the first field of `/proc/loadavg`.

Under WSL 2 these are the numbers of the Linux virtual machine. A value that
cannot be read is reported as unread; the runner then takes no slots, stays in
best-effort mode and checks only what it can read. Memory, load or processors
that were read when a wait began and cannot be read later are a reason to keep
waiting. A limit or a quota is read anew at every look, so one that is lifted
during a wait no longer holds the gate up.

## Cost classes

These are first estimates. In this repository the runner recorded a peak
of 5,052 MiB for `check` (light, 1 GiB). On the same machine a separate
observer measured 8,132 MiB for `verify` (heavy, 8 GiB) using the same fields.

| Class | Cores | Memory |
|---|---|---|
| light | 1 | 1 GiB |
| medium | 2 | 3 GiB |
| heavy | 4 | 8 GiB |

The class of a gate comes from the policy file `.devflow.toml` of the
directory the runner is started in, never from an option:

- Under schema version 3, from `[gates.cost]`.
- Under schema version 2, which has no cost table, from the role the `[gates]`
  table gives the target: `round_code` is heavy, `pre_pr` is medium,
  `round_docs` and `secret_scan` are light. When two roles name one target,
  the heavier class counts.
- A gate that no table names is heavy, and so is every gate where there is no
  policy file or where the file has another schema version than 2 or 3. The
  runner marks that class as assumed.

The runner prints the class, its source, the reservation and the worker count,
rereading history while waiting.
`status` shows initial classes and the unchanged reservations of held slots.

### Worker counts

At admission the runner sets `TASK_CONCURRENCY` and `DEVFLOW_GATE_WORKERS`
for the gate and its children. Both get the smallest of the class's cores,
the machine's known cores, the configured `cores` limit and the caller's
positive whole `TASK_CONCURRENCY`. If CPU detection fails, the configured
limit still applies to workers and slot capacity remains unknown.
An empty, zero or malformed value adds no limit. A caller can request serial
execution with `TASK_CONCURRENCY=1`. The runner does not read `.taskrc.yml`,
so set `TASK_CONCURRENCY` to preserve a lower limit from that file inside a gate.
The slot still reserves the class's full cores. Nested gates inherit the outer
counts.

Task limits how many tasks it runs at once. The handoff test limits its
own pool to the smaller of `DEVFLOW_GATE_WORKERS` and `HANDOFF_TEST_JOBS`
(by default up to four available processors). It honors a positive whole
`DEVFLOW_GATE_WORKERS` even when started directly. With neither variable set
it keeps its usual default. These limits apply separately. A task's pool
can run alongside other tasks, and tools can start their own threads.
There is no CPU quota for the whole gate.

### Measured memory

Start with the larger of the estimate and 1.2 times the highest recorded peak.
The margin is only 20% because the kept share already covers what sampling misses.
After N green runs (`DEVFLOW_GATE_COST_RUNS`, default 5), use 1.2 times the
highest peak among the newest max(8, N) greens and all newer reds, or all
retained runs if fewer. Round up to MiB and keep at least half the class
estimate and 1 GiB. SIGKILL and exit 137 count as red when sampled.

On Linux, each sweep sums RssAnon and RssShmem in `/proc` across the gate's session and
descendants. Sweeps wait at least 250 ms, longer to stay within 2% of one processor.
Unreadable processes contribute zero. Failed sweeps are skipped. Shared mappings can
count twice. Peaks between sweeps, detached orphans and unmapped tmpfs files in `/tmp`
can escape the count. File cache is excluded. The runner prints and records CPU time
from waited child ticks. Cores follow the class because averages hide bursts.

Only outer gates without extra arguments that finish on their own with two or more
samples contribute. Stopped or unknown runs do not. If the caller reduced the
worker count below what the class and machine allow, the runner prints the
measurement but leaves it out of history. The same applies whenever the
machine file sets `cores` below the class count, so a runner without the
cap cannot lower its reservation based on those peaks. Earlier peaks, including those from
uncapped runs, stay in the same window. Each saved run gets a private JSON file.
Only the newest 32 remain, so even a red run can displace a peak. Damaged files are
ignored. Without readable process data or usable history the class estimates apply.

Linked worktrees and clones reusing the same physical Git common directory path share history.
Set the target below to print its folder. When no affected gate is running, remove that folder
or all of `costs` to restore class estimates without touching slots, attempts or repository files.
After moving a gate to a class with more cores or giving the machine or container
more cores, remove that gate's folder because the old peaks were measured with
fewer workers.

```sh
target=check
common=$(git rev-parse --path-format=absolute --git-common-dir)
digest=$(printf '%s\0%s' "$(realpath "$common")" "$target" | sha256sum)
printf '%s\n' "$HOME/.local/state/dev-flow/gates/costs/${digest%% *}"
```

A gate whose reservation is as large as the whole machine, or larger, is not
refused. It takes the whole machine in the slots, so it runs alone, and the
runner says so. Its memory and load checks ask for half of the machine, as
described under "What admission checks".

## Waiting

While a gate waits, the runner prints the reason with its numbers, and again
when the reason changes or once a minute. A wait has a deadline, fixed when it
starts: four hours by default, `--wait-max SECONDS` for another. At the
deadline the runner ends with status 124 and the gate does not start. The
first look always decides, also with `--wait-max 0`; another runner that is
deciding at that moment is waited out first, for about five seconds at most.
Waiting runners have no order, so a heavy gate can be passed by light ones.

| Exit status | Meaning |
|---|---|
| the gate's own | The gate ran. A gate that died by a signal ends the runner by that signal. |
| 124 | The deadline passed. The gate never started. For a counted gate: its hold expired. |
| 125 | The runner could not run: wrong usage, a refused setting, or a `flock` that failed for another reason than a held lock. For a counted gate also: the budget is spent, an attempt of the issue is running, another runner took the attempt, the checkout is not on the run's branch, is not one clean commit or changed while the gate waited, an attempt file is damaged, or the gate ran and ended 0 but its attempt does not read as green (see "How an attempt ended"). Except in that last case the gate never started. |
| 126, 127 | `task` could not be started. |

A gate can itself exit 124 or 125. The lines the runner prints on stderr, each
starting with `gate-runner:`, tell the two apart. The runner keeps going when
nobody reads its stderr.

## Counted gates: the budget of an issue and the ceiling of a slate

A repository's policy, or an operator for one slate, can set two limits: how
often the full gate may run for one issue (`[rounds.*].full_gate_runs`), and
how many full gates of one slate may run at once
(`[gates].max_concurrent_full_gates`). The runner enforces both for a gate
that belongs to a run. Such a gate is told one thing, the record directory of
its run:

```sh
node ai/skills/universal/dev-flow-support/assets/gate-runner.mjs run verify \
  --record <git-common-dir>/dev-flow-v2/runs/<run id>
```

**The runner reads the rest.** The run-record writer puts the record there
when the run begins, and the slate's plan lies in the same root:

| Read from | What | What the runner does with it |
|---|---|---|
| the record, `policy.json` | `gates.round_code` | The full gate. `--record` with another gate is refused. A counted gate is heavy, whatever a policy file in the worktree says. |
| the record, `policy.json` | `rounds.full_gate_runs` | The budget of this run: at most that many full gate runs for the issue. Absent means the runs are written down and not bounded. |
| the record, `branch.json` | `branch` | The branch of the run. A counted gate starts only in a checkout that is on it. |
| the record, `owner-slate` | the slate | Every counted slot carries it. |
| the plan, `slates/<slate>/plan.json` | the lane that names this run, in the newest revision that has one | The issue the attempts are counted for, with its repository: the lane's, else the plan's, as the plan's own writer reads it. Only where the plan names none, the one in the issue's address. |
| the plan | the profiles of the lanes in the newest revision | The slate's ceiling: the lowest `max_concurrent_full_gates` among them, read when the runner is called and again before each look. Absent everywhere means no ceiling; a value that is no number from 1 to 100 makes the plan one that the runner does not know. |

No option and no environment variable gives an issue, a limit, a slate, a
branch or a gate's class, so neither a branch nor a caller can choose them.
Each value has one source: the budget is the run's own, the ceiling is the
slate's. A directory that is not the record of a run, a `policy.json` without
its `rounds` and `gates` tables or with another shape, and a plan that does
not name the run with its issue and repository are refused with 125: the
runner guesses nothing. Without `--record` nothing here applies: the runner
behaves as described above and writes no attempt file.

### The attempts of an issue

The runner that waits for and runs a gate also writes the attempt down. There
is no request, finish or release command, and no other program writes these
files. They are in `<git-common-dir>/dev-flow-v2/gate-attempts/<key>/`, beside
the `runs` directory the record is in, so every worktree of one clone shares
them, and neither the directory the runner is started in nor `GIT_DIR` has a
say. `<key>` is one directory each for the owner, the repository and the
number, in lower case, for example `evanharmon1/harmon-devkit/2541`. The files
of attempt `k`:

| File | Written | Holds |
|---|---|---|
| `<k>.hold.<g>.json` | at the first request for attempt `k`, and again after a reopen, with the next `g` | the deadline of the wait |
| `<k>.reopen.<g>.json` | by `reopen`, for the expired hold `g` | that this hold was set aside |
| `<k>.start.json` | when the gate starts | an id of its own, the gate, the branch, the commit and whether the tree was clean, all as the runner read them when it was called, the slate, and the operator's words for an attempt over the budget; the runner keeps a kernel lock on it while the gate runs |
| `<k>.result.json` | when the gate ends | the id of its start, the exit status or the signal, a stop signal the runner sent on to the gate, the commit and whether the tree was clean |

- **They are a history.** Nothing in them is held or released, and they are
  never read for concurrency: the ceiling is counted from the slots.
- **Each file is created complete and once, and none is ever removed or
  renamed.** It is written under another name and then linked to its own, and
  it is never opened for writing again. A crash can leave a file named
  `.<id>.tmp`, which is ignored.
- **The count is the highest start number, read from the file names.** A
  budget is the total for the issue, over every run, session and worktree. No
  command lowers the count.
- **Another clone counts for itself.** A second clone of the repository, in
  another container or a cloud VM, has its own git directory and its own
  count. The orchestrator counts a cloud lane's full gate by hand, and gives
  the budget of the local fix-round push with that in mind.

### One process asks for one attempt, once

When it is called, before any lock, the runner reads the checkout: its branch,
its commit and whether the tree is clean. A checkout that is not on the run's
branch is refused there, so a gate started by mistake in the conductor's
checkout, or with `GIT_DIR` pointing elsewhere, counts nothing. That commit is
what the attempt is bound to. No git command runs under the admission lock.

**A gate that cannot become green does not start, and spends nothing.** A
checkout without a commit, or with changes that are not committed, is refused
when the runner is called, before a hold is made. While the runner waits it
looks at the plan and the checkout once more before each time it asks for
room, outside the admission lock. A waiting runner ends, like at the call,
when no revision of the plan names its run any more. For the checkout: when the branch or the commit is another one, or the tree is
no longer clean, it ends with 125 and writes no start. The next request on a
clean commit gets the same attempt. What changes while the gate runs is seen
at its end, and that attempt is unknown.

**One issue has one full gate at a time.** While an attempt of the issue is
running, a request is refused with 125, whatever budget is left. Nothing is
spent and no hold is made. One case is not covered: after a SIGKILL of the
runner its gate can go on, while the attempt reads as unknown and a new one
may start.

Then the runner asks for one attempt: the next one, with its hold. It asks
once. While it waits it only looks whether that attempt is still free. When
another runner has started it, this one ends with 125 and says so. It never
goes on to a later attempt, so it leaves no hold behind for one.

### How an attempt ended

**A counted run ends 0 only when its attempt then reads as green.** When the
gate has ended, the runner writes the result, reads its own attempt back the
way `status` does, and says in its last line how it ended. If the gate ended
0 and the attempt is not green, the runner ends with 125 and that line gives
the reason. So the exit status 0 of a counted run and a green attempt in the
files are one fact, and a caller needs no check of its own.

`status --record DIR` reads the files and changes nothing; anyone may run it,
from any checkout. It always says how the last attempt ended, also while
budget is left, and names an open hold with its deadline. With `--json` it
prints the count, the last attempt, the hold, the issue, the full gate, the
branch, the slate, the ceiling and one of four states.

| The last attempt | When |
|---|---|
| green | All of: the start names the record's full gate; the result repeats the id of that start and holds the exit status 0, no signal and no stop signal; the start and the result name the same commit with a clean tree; both files have the format this runner writes. |
| red | The result holds another exit status, or a signal. |
| running | There is no result, and the runner that wrote the start is alive. A reader asks with a shared lock, so one reader never makes an attempt look running to another. |
| unknown | Everything else: no result and no live runner (the runner died or its session ended), a file that cannot be read or has another format, a gate under another name, a result that belongs to no start or to another one, an exit status 0 on a tree that was not clean or on a commit that moved between the call and the end, an exit status 0 after the runner sent a stop signal on to the gate, or a result that could not be written down. |

| State | Meaning |
|---|---|
| `available` | The next attempt may start. |
| `running` | The last attempt is running. `spent` says whether it was the last of the budget. |
| `spent-green` | The budget is spent and the last attempt was green. |
| `blocked` | The budget is spent and the last attempt was not green, or the hold of the next attempt has expired. |

A gate is green only by an explicit 0. The status of the gate comes from its
own exit, never from an argument, and unknown is never read as green.

### The way out of a spent budget

The budget is in the run's record, and nothing rewrites a record. So no
command raises a budget, and nobody edits one. The way out is the operator's
word for one more attempt:

```sh
node ai/skills/universal/dev-flow-support/assets/gate-runner.mjs run verify \
  --record <record directory> --spent-budget-permission '<the instruction in words>'
```

- The lane runs it, when the orchestrator passes on the operator's instruction
  in words.
- It is accepted only when the budget is spent and no attempt is running. With
  budget left it is refused, and so is a text without a printed character or
  of more than one line.
- The start file of that attempt keeps the words, and `status` shows them.
- The count goes on. The attempt after that one needs the operator's word
  again.

### The ceiling and the hold

Every slot that a counted gate takes carries its slate: the name, and the
root it lies in, so two repositories with a slate of one name do not count
for each other. Under the admission
lock the runner counts the held slots of that slate before it looks at the
machine. At the ceiling the gate waits, and the wait line says so. Two lanes
of one slate that ask at the same moment are two runners at one lock: the
second lists the slot of the first. The ceiling is the slate's, read from the
newest revision of its plan when the runner is called and again before each
look: the lowest among the profiles of its lanes. So no lane can raise it for itself, and a lane whose
profile has no ceiling is held like any other.

The wait of a counted gate is a hold, and its deadline is fixed once:

- The first request for attempt `k` writes `<k>.hold.1.json` with the
  deadline: that moment plus its `--wait-max`.
- Every later request for the same attempt reads that deadline. A retry, a new
  head or a longer `--wait-max` does not move it.
- After the deadline every request for that attempt ends with 124 at once,
  also when there is room, and `status` shows the issue as blocked.
- The runner's first look always decides, so `--wait-max 0` still means one
  look.

The deadline is a wall-clock time, because it has to outlive the process that
set it. The price: setting the machine's clock moves it. A process's own wait
stays on the monotonic clock. That clock stands still while the machine
sleeps, so a counted gate that waits also ends with 124 once the wall clock
has passed the deadline of its hold.

`reopen --record DIR` sets an expired hold aside by writing
`<k>.reopen.<g>.json` for the hold it read, and nothing else; the next request
then starts hold `g+1`. It touches no other hold: a second `reopen` of the same
hold finds the mark there and changes nothing, and it cannot reach a hold made
after it looked. It refuses a hold that has not expired. The orchestrator runs
it, after the operator's decision.

### Damaged files, and the way out

No file is ever repaired by writing over it. A file that cannot be read still
counts by its name: a start is a spent attempt, a result is unknown, a hold has
expired, and a reopen mark has set its hold aside. A name in the directory that is not one of the four kinds, and a
file of an attempt that never started, refuse every request, `status` and
`reopen`, and the runner names the file.

The way out is a person's: look at the named file and move it out of the
directory. Nothing else has to be reset, because every state is read from the
files that are there. The count itself is never edited.

### The round-push broker

`review/assets/round-push.sh` is always told the record of its run:
`push-fix-round.sh` passes it by itself, and a push without it is a usage
error. So there is no uncounted way through the broker, and a run without
limits is counted as well.

- Before any gate, for every diff, the broker refuses the push when the record
  names another full gate than the merge base's policy, or another branch than
  the one that is pushed.
- It starts the policy's full gate through the merge base's copy of the runner
  whenever that gate is the target of the push, also where a policy names it
  for a docs diff. Because a counted run ends 0 only on a green attempt, the
  broker needs no check of its own after the gate; when the runner ends with
  another status it repeats what `status` says.
- When the budget is spent the broker never runs the full gate. After a green
  last gate on a commit of this change, where the push adds no merge, it runs the lighter
  gate (`[gates].round_docs`) and the secret scan by itself, and says so in its
  evidence line. In every other case it refuses, runs nothing and names the way
  out: most often one more full gate on that commit, with the operator's word.
- After the gate it runs the tests that the fix names (`--fix-test <target>`),
  prints them as `ROUND-TESTS-<sha>`, and refuses the push when one fails. Before
  any gate it refuses a name that is no target of the pushed tree or is one of the
  `[gates]`, and, where the lighter gate stands in, code without a name that neither
  the last full gate nor the remote branch has. The line says that the target ended
  0. The broker cannot tell whether it tested the fix, or anything (it may be up to
  date, or have no commands here), or that one such as `ci` holds the full gate.
- That required CI will run the full gate on the head the pull request publishes
  and on each later push, and that the pull request says so stays with whoever pushes.
- A merge base from before the gate runner has a broker that cannot count.
  `push-fix-round.sh` then refuses a run that has a budget or a ceiling, and
  says that the branch has to be brought up to date with the default branch
  first. A run without a limit pushes as before, with a warning.
- With a merge base whose broker does not know `--fix-test`, `push-fix-round.sh`
  refuses the option before it reserves anything: bring the branch up to date, or
  run the tests yourself and start again without it.

With a budget of 1, the lane's own green gate spends the attempt, and every
later broker push, of that very commit too, runs the lighter gate.

### Limits of counting

- **A ceiling needs slots.** Where no slots are taken (a reading cannot be
  made, or `flock` is missing) a gate of a slate with a ceiling is refused
  with 125, because the ceiling could not be kept. A gate of a slate without
  one still runs there and is still counted, but an attempt that is running
  reads as unknown there, because the lock that shows a live runner cannot be
  taken.
- **A ceiling spans containers only in reserved mode.** Lanes of one slate in
  different containers see each other's slots only in a shared directory.
- **A ceiling spans one slot directory.** Two lanes using different
  effective directories do not see each other, even in one container.
  Start every lane of a slate the same way.
- **A counted gate does not start inside another gate.** A nested gate takes
  no slot, so its slate could not count it; the runner refuses it with 125. A
  gate without `--record` nests as before.
- **The checkout is bound by the branch's name.** Another clone of the
  repository that is on a branch of that name is not told apart from the
  run's own checkout.
- **The broker resolves no named run profile.** It gates a push on the merge
  base's policy as its reader resolves it, with the rigor and strategy it is
  given. That is older than counting. What the broker compares with the
  record is the full gate and the branch that is pushed. So a lane whose own
  profile names another full gate than the merge base's policy cannot push
  through the broker: it is refused.
- **The full gate that `verify-applied.sh` starts is not counted.** It goes
  through the runner, without a record. A standardize lane with a budget
  counts that run itself.
- **A record of another shape is refused.** The runner knows the policy file
  that the run-record writer leaves today. Until it is taught another shape,
  a run with such a record cannot start a counted gate or push through the
  broker.
- **A sandbox that may not write the git directory cannot count.** The
  attempts lie in the common git directory, which a sandboxed agent in a
  linked worktree may not write; the runner then refuses with 125 and names
  the directory, and nothing is spent. Such a lane runs the brief's command
  outside its sandbox, with the approval it also needs for a commit.
- **The runner is cooperative here too.** A gate's own commands can write into
  the git directory, and nothing stops anyone from running `task verify`
  directly. The count binds the sessions that use the runner.
- **The entry of a green full gate alone opens the lighter gate.** Whoever can
  write into the git directory can fake it. The secret scan does not depend on
  it, and required CI decides whether the pull request is ready.
- **The broker does not see a full gate that ran without the run's record**, as in
  a session without a slate or in a cloud lane. It counts against the session's
  budget all the same, but the first fix push runs another one.

## Signals and nested gates

The gate runs in its own process group. An interrupt or a termination sent to
the runner, or to the runner's whole process group, is passed on to the gate's
group once, so `task` and its commands see it one time. A runner that still
waits for room ends by the signal and starts nothing.

`nohup` does not protect a gate started through the runner: the runner passes
a hangup on to the gate, and the gate starts with every signal at its default.
To keep a gate running after the terminal closes, start the runner with
`setsid`. On a system without it (macOS), start the gate in a terminal session
that stays open.

A gate that itself starts a gate through the runner does not wait for a second
slot: the inner runner sees that it was started inside a gate that was already
admitted and runs at once. The inner gate is not checked against the class of
the outer one, and it leaves no slot record of its own.

## Limits

- **One at a time is not guaranteed by the machine's room.** By the first
  estimates, a machine with 28 cores and 47 GiB has room for two to four heavy
  gates. Running `verify` strictly one at a time needs a slate's ceiling of 1
  (see "Counted gates"), and that binds the lanes of that slate only.
- **A runner killed with SIGKILL frees its room at once**, even while its gate
  is still running. Memory and load are then the only checks that see that
  gate.
- **A SIGKILL sent to the runner's whole process group leaves the gate
  running**, because the gate has a process group of its own. A plain
  `task verify` would not survive that. `task` leads the gate's group, so its
  process id is the group's id. To find such a gate and stop it with
  everything it started:

  ```sh
  ps -eo pid,pgid,etime,args | grep '[t]ask verify'
  kill -TERM -- -<pgid>
  ```

  A stop sent straight to the gate's group like this does not pass through
  the runner, so a runner that is still alive cannot know of it. If the gate
  then ends 0, a counted attempt reads as green. Only a stop that the runner
  itself sent on is written down.

- **After a stop signal the slot is free as soon as `task` has ended.** A
  command that the gate started can still be cleaning up then, and a gate that
  waits may start beside it. That is the stated choice: a process that a gate
  leaves behind cannot hold the room. Memory and load still see it.
- A slot whose owner died is freed by the kernel. No process id and no clock
  is involved. A slot record that cannot be read blocks admission for as long
  as someone holds it, and the runner names the file.
- A limit on a scope inside the machine is not read. The runner reads the
  memory limit, the CPU quota and the processor set at the root of the control
  group tree it sees, which is the container's own. A limit, a quota or a
  processor set that systemd or another manager puts on a group below that
  root does not lower the memory or the cores the runner counts.
- Processor affinity set on the runner alone, as with `taskset`, is not read.
- **Slots are counted against the container's own CPU quota and memory
  limit**, also the slots of another container on a shared directory. While
  one container runs a heavy gate, a container with a quota of four cores
  starts nothing, because the four cores of that slot already fill its own
  four. A container limited to 8 GB of memory starts nothing either, because
  an initial 8 GiB reservation already fills what it may count. Containers without a
  quota or a limit of their own are not affected. A slot that says which
  container it belongs to would settle this; it is an addition to the slot
  record that later work can make.
- Under a memory limit the kept share is a share of that limit, not of the
  machine. A container with a limit does read the machine's available memory,
  but it keeps only that smaller share free, so a gate can start in it on a
  machine that is short of memory.
- macOS is untested. It has neither `/proc` nor, by default, `flock`, so the
  runner would report memory, load and processors as unread and take no slots.
  Its test prints one SKIP line there.
- One lock seen from two containers is untested. It rests on the containers
  sharing one kernel.

## Settings

| Setting | Meaning |
|---|---|
| `DEVFLOW_GATE_DIR` | The shared directory the operator names. Gives reserved mode when it works. |
| `DEVFLOW_GATE_KEEP_FREE` | Share of memory kept free. Default `0.25`. |
| `DEVFLOW_GATE_COST_RUNS` | Green runs needed to reduce the memory estimate. Integer from 1 to 32, default 5. |
| `DEVFLOW_GATE_SLOT` | Set by the runner for its gate. Do not set it by hand. |
| `TASK_CONCURRENCY` | The caller can lower the worker count with a positive whole number. The runner sets it to the admitted count. |
| `DEVFLOW_GATE_WORKERS` | The runner sets this to the admitted worker count for test pools, overwriting any value from the caller. |
| `--wait-max SECONDS` | The wait deadline. Default 14400. For a counted gate, the first request's value is the deadline of the hold. |
| `--record DIR` | A counted gate: see "Counted gates". |
| `--spent-budget-permission TEXT` | With `--record`: the operator's word for one more attempt over a spent budget. See "The way out of a spent budget". |
| `--poll SECONDS` | How often a waiting runner looks again, from 0.05 to 60. Default 5. |
