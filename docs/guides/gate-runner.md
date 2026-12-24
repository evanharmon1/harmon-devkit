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
Arguments after `--` go to `task` unchanged. To see what the runner would do
on this machine without running anything:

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

- exist before a gate runs. The runner never creates a named directory, so a
  missing mount cannot pass for a shared one.
- be on a local filesystem of the one kernel every container shares. The slots
  are kernel file locks. A network share, or a Windows path under WSL, may not
  carry them. The runner tests that a lock in the directory excludes a second
  one and refuses a directory where it does not.
- be writable by every user that runs gates in it, the `slots` directory
  inside it included.

On a host that is not a container, name any directory of your own the same
way. The runner needs `flock` from util-linux; without it no slots are taken.

## What admission checks

A gate is admitted when both of these hold.

1. **The slots.** The cores and memory of the gates that hold a slot, plus this
   gate, fit inside the machine's cores and the memory left after the kept
   share.
2. **The live reading.** Available memory minus the gate's need still leaves
   the kept share, and the 1 minute load average plus the gate's cores does not
   exceed the cores. This is what sees work that took no slot.

The kept share of memory is 25%. `DEVFLOW_GATE_KEEP_FREE` sets another share,
from 0 up to but not including 1. A value outside that range is refused; it is
never replaced by the default.

Memory is read from `/proc/meminfo` and lowered to a control group limit
(version 2) when one applies. Cores are the processors the runner may use,
lowered by a CPU quota. Load is the first field of `/proc/loadavg`. Under WSL
2 these are the numbers of the Linux virtual machine. A value that cannot be
read is reported as unread; the runner then takes no slots, stays in
best-effort mode and checks only what it can read.

## Cost classes

| Class | Cores | Memory |
|---|---|---|
| light | 1 | 1 GiB |
| medium | 2 | 3 GiB |
| heavy | 4 | 8 GiB |

The class of a gate comes from the policy file, never from the caller:

- Under schema version 3, from `[gates.cost]`.
- Under schema version 2, which has no cost table, from the role the `[gates]`
  table gives the target: `round_code` is heavy, `pre_pr` is medium,
  `round_docs` and `secret_scan` are light. When two roles name one target,
  the heavier class counts.
- A gate that no table names, and every gate where there is no policy file, is
  heavy. The runner marks that class as assumed.

These are first estimates and some are too low. The shell lint inside `check`
alone took about 7 GB in this repository on 2026-12-23, while `check` counts as
light. The runner does not correct for that. Measured cost is
[harmon-devkit#2315](https://github.com/evanharmon1/harmon-devkit/issues/2315).

A gate whose class is larger than the whole machine is not refused. It takes
the whole machine, so it runs alone, and the runner says so.

## Waiting

While a gate waits, the runner prints the reason with its numbers, and again
when the reason changes or once a minute. A wait has a deadline, fixed when it
starts: four hours by default, `--wait-max SECONDS` for another. At the
deadline the runner ends with status 124 and the gate does not start. Waiting
runners have no order, so a heavy gate can be passed by light ones.

| Exit status | Meaning |
|---|---|
| the gate's own | The gate ran. A gate that died by a signal ends the runner by that signal. |
| 124 | The deadline passed. The gate never started. |
| 125 | The runner could not run: wrong usage, or a refused setting. |
| 126, 127 | `task` could not be started. |

A gate can itself exit 124 or 125. The lines the runner prints on stderr, each
starting with `gate-runner:`, tell the two apart.

## Signals and nested gates

The gate runs in its own process group. An interrupt or a termination sent to
the runner, or to the runner's whole process group, is passed on to the gate's
group once, so `task` and its commands see it one time.

A gate that itself starts a gate through the runner does not wait for a second
slot: the inner runner sees that it was started inside a held slot and runs at
once. The inner gate is not checked against the class of the outer one.

## Limits

- **One at a time is not guaranteed.** By the first estimates, a machine with
  28 cores and 47 GiB has room for two to four heavy gates. Running `verify`
  strictly one at a time needs the concurrency ceiling of harmon-devkit#2541.
- **A runner killed with SIGKILL frees its room at once**, even while its gate
  is still running. The live reading is then the only check that sees that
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

- A slot whose owner died is freed by the kernel. No process id and no clock
  is involved. A slot record that cannot be read blocks admission for as long
  as someone holds it, and the runner names the file.
- macOS is untested. It has neither `/proc` nor, by default, `flock`, so the
  runner would report memory and load as unread and take no slots.
- One lock seen from two containers is untested. It rests on the containers
  sharing one kernel.

## Settings

| Setting | Meaning |
|---|---|
| `DEVFLOW_GATE_DIR` | The shared directory the operator names. Gives reserved mode when it works. |
| `DEVFLOW_GATE_KEEP_FREE` | Share of memory kept free. Default `0.25`. |
| `DEVFLOW_GATE_SLOT` | Set by the runner for its gate. Do not set it by hand. |
| `--policy FILE` | Read the cost class from this policy file, not `.devflow.toml` in the current directory. |
| `--wait-max SECONDS` | The wait deadline. Default 14400. |
| `--poll SECONDS` | How often a waiting runner looks again. Default 5. |
