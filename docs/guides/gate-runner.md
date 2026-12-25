# Gate runner — starting a gate only when the machine has room

Several sessions on one machine each run `task verify`, and together they can
take more memory and CPU than the machine has. The gate runner is one command
that sits in front of a gate: it waits until the machine has room, runs
`task <gate>`, and ends the way the gate did. It is
`ai/skills/universal/dev-flow-support/assets/gate-runner.mjs`, and it travels
with the vendored skills.

**Nothing starts a gate through the runner by itself yet.** The skills, the
lane brief and the push broker still call `task <gate>` directly until
[harmon-devkit#2541](https://github.com/evanharmon1/harmon-devkit/issues/2541)
lands. Until then, use it by hand:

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
  `DEVFLOW_GATE_DIR` and the directory works.
- **Best effort.** Without a named directory the runner cannot know what other
  containers are doing. It still takes a slot in a directory of its own user
  (`~/.local/state/dev-flow/gates`), so clones inside one container queue
  behind each other, and it waits while the machine's memory or load says the
  machine is busy. Two runners in different containers can still start at the
  same moment. This mode reduces overload and does not rule it out.

A named directory that cannot be used never counts as reserved: the mode is
best effort and the runner says why.

## Mounting a shared directory

A host that runs orchestrations in more than one container should mount one shared directory
into each of them and name it in `DEVFLOW_GATE_DIR`. For a devcontainer:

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
(`<id>.slot.json`). Other state that later work keeps in this directory, such
as that of harmon-devkit#2541, belongs beside `slots`, not in it.

On a host that is not a container, name any directory of your own the same
way. The runner needs `flock` from util-linux; without it no slots are taken.

## What admission checks

A gate is admitted when all of these hold.

1. **The slots.** The cores and memory of the gates that hold a slot, plus this
   gate, fit inside this machine's cores and the memory left after the kept
   share. A slot states what its gate's class needs, and every runner counts
   that against the machine it sees itself.
2. **Memory.** Available memory, less what is taken off, less what the gate
   asks for, still leaves the kept share.
3. **Load.** The whole part of the 1 minute load average, plus what is taken
   off, plus what the gate asks for, does not exceed the machine's processors.
   The load belongs to the whole machine, so it is set against the machine's
   processors and never against a container's quota.

Memory and load are what see work that took no slot. Two rules say what a gate
asks for and what is taken off:

- **A gate asks for what its class needs, but never for more than half of the
  machine.** For memory the machine is what is left after the kept share; for
  the load it is the machine's processors. No machine is ever found all free,
  so a class that fills a small machine can still start on it. The slots are
  not changed by this: they count the full need, so such a class still runs
  alone. The price: on a machine below about 22 GB a heavy gate may use up
  part of the kept share, and below about 13 GB it can start with less
  memory available than its class says.
- **Every gate takes off what all held slots reserve.** Gates that start
  together have not used what they reserved yet, so it is not free, whatever
  the classes are: a `security` started right after a `verify` waits for what
  the `verify` reserved. A gate that already uses what it reserved is counted
  twice this way, once in the slots and once in the reading. That errs on the
  safe side, and it has a price too: a light gate can wait beside a running
  `verify` although there is room. The runner is for heavy gates. A light
  gate, such as `check` or the secret scan, can be started with `task`
  directly, and nothing requires it to go through the runner.

What that means with nothing held and the default share: the least available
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

The runner prints the class and where it came from on every run.

These are first estimates and some are too low. The shell lint inside `check`
alone took about 7 GB in this repository on 2026-12-23, while `check` counts as
light. The runner does not correct for that. Measured cost is
[harmon-devkit#2315](https://github.com/evanharmon1/harmon-devkit/issues/2315).

A gate whose class is as large as the whole machine, or larger, is not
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
| 124 | The deadline passed. The gate never started. |
| 125 | The runner could not run: wrong usage, a refused setting, or a `flock` that failed for another reason than a held lock. |
| 126, 127 | `task` could not be started. |

A gate can itself exit 124 or 125. The lines the runner prints on stderr, each
starting with `gate-runner:`, tell the two apart. The runner keeps going when
nobody reads its stderr.

## Signals and nested gates

The gate runs in its own process group. An interrupt or a termination sent to
the runner, or to the runner's whole process group, is passed on to the gate's
group once, so `task` and its commands see it one time. A runner that still
waits for room ends by the signal and starts nothing.

`nohup` does not protect a gate started through the runner: the runner passes
a hangup on to the gate, and the gate starts with every signal at its default.
To keep a gate running after the terminal closes, start the runner with
`setsid`.

A gate that itself starts a gate through the runner does not wait for a second
slot: the inner runner sees that it was started inside a gate that was already
admitted and runs at once. The inner gate is not checked against the class of
the outer one, and it leaves no slot record of its own.

## Limits

- **One at a time is not guaranteed.** By the first estimates, a machine with
  28 cores and 47 GiB has room for two to four heavy gates. Running `verify`
  strictly one at a time needs the concurrency ceiling of harmon-devkit#2541.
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
  the 8 GiB of that slot already fill what it may count. Containers without a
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
| `DEVFLOW_GATE_SLOT` | Set by the runner for its gate. Do not set it by hand. |
| `--wait-max SECONDS` | The wait deadline. Default 14400. |
| `--poll SECONDS` | How often a waiting runner looks again, from 0.05 to 60. Default 5. |
