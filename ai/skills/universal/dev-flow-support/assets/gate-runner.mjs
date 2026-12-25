#!/usr/bin/env node
// gate-runner.mjs — admit a gate only when the machine has room for it
// (harmon-devkit#2312, specs/dev-flow-v3.md § "Machine capacity"). Usage: USAGE below.
//
// `run` finds the gate's cost class, waits until the machine has room, takes a
// slot, runs `task <gate>` and ends the way the gate did. `status` reports the
// mode for the orchestrator's announcement. See docs/guides/gate-runner.md.
// The runner is cooperative, not a boundary: nothing stops a caller from
// running `task <gate>` directly, so no setting below grants anything.
//
// Exit status of `run`: the gate's own, or its signal when it died by one.
// Otherwise 124 (the wait deadline passed, the gate never started), 125 (the
// runner could not run: usage, a refused setting), 126/127 (no `task`).
//
// With `--issue` the gate is counted (harmon-devkit#2541): it must be the
// policy's full gate, its attempts are written down for the issue
// (lib/gate-ledger.mjs), `--budget` bounds them, and `--slate` with `--ceiling`
// bounds how many full gates of one slate run at once, counted from the held
// slots. A spent budget or a damaged attempt file ends with 125 and an expired
// hold with 124; the gate does not start. Without `--issue` nothing is counted.
//
// Environment:
//   DEVFLOW_GATE_DIR         The machine directory the operator named. Only a
//                            named, usable directory gives reserved mode.
//   DEVFLOW_GATE_KEEP_FREE   Share of memory kept free, 0 up to but not 1. Default 0.25.
//   DEVFLOW_GATE_POLICY      Set by the push broker: the copy of the policy that
//                            governs the push, in place of ./.devflow.toml.
//   DEVFLOW_GATE_SLOT        Set by the runner for its gate: the slot it runs in,
//                            or `none`. A runner started inside does not wait.
//   DEVFLOW_GATE_PROBE_ROOT  Tests only: the root that /proc and /sys are under.
import { closeSync, fchmodSync, mkdirSync, openSync, readdirSync, readFileSync, statSync, unlinkSync, writeSync } from "node:fs";
import { spawn, spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { constants, homedir } from "node:os";
import { isAbsolute, join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { isV3Policy, requireOperatingV2, resolveV2, resolveV3 } from "./devflow-policy.mjs";
import { parseToml } from "./lib/toml-lite.mjs";
import { openLedger } from "./lib/gate-ledger.mjs";

const USAGE =
  "usage: gate-runner.mjs run <gate> [--wait-max SECONDS] [--poll SECONDS] [-- <arguments of the gate>]\n" +
  "         counted: [--issue N [--budget 1..100] [--slate ID --ceiling 1..100]]\n" +
  "       gate-runner.mjs status [--json] [--issue N [--budget 1..100]]\n" +
  "       gate-runner.mjs reopen --issue N";
// The slot record is a contract between releases: runners of other
// repositories, at other versions, share the directory. It states what the
// gate's class needs, and every reader counts that against its own machine.
// Decisions read `cores` and `memory_mb` only, and unknown keys are ignored.
const FORMAT = 1;
// The runner looks at, and deletes, nothing in `slots` but files named so.
const SLOT_RE = /^[0-9a-f-]{36}\.slot\.json$/;
// First estimates (spec § "Machine capacity"). Measured cost is harmon-devkit#2315.
const CLASSES = Object.freeze({
  light: Object.freeze({ cores: 1, memory_mb: 1024 }),
  medium: Object.freeze({ cores: 2, memory_mb: 3072 }),
  heavy: Object.freeze({ cores: 4, memory_mb: 8192 }),
});
// A schema 2 policy has no cost table: the class follows the role its [gates]
// table gives a target. Heaviest first: the first role that names a target
// counts, so the heavier class wins when two roles name one.
const V2_ROLE_CLASS = Object.freeze({ round_code: "heavy", pre_pr: "medium", round_docs: "light", secret_scan: "light" });
const GATE_RE = /^[a-z0-9]+(?:-[a-z0-9]+)*(?::[a-z0-9]+(?:-[a-z0-9]+)*)*$/; // the reader's Taskfile target slug
// The policy file. The push broker names the copy that governs its push; that
// is its word to this runner alone, so the gate does not inherit it.
const POLICY_FILE = process.env.DEVFLOW_GATE_POLICY ?? ".devflow.toml";
delete process.env.DEVFLOW_GATE_POLICY;
const STOP_SIGNALS = ["SIGINT", "SIGTERM", "SIGHUP", "SIGQUIT"];

class Refusal extends Error {}
// A reader of stderr that went away must never end the runner, or its gate
// would run on without a slot and its success would read as a failure.
process.stderr.on("error", () => {});
const say = (text) => { try { process.stderr.write(`gate-runner: ${text}\n`); } catch { /* nobody reads it */ } };
const remove = (file) => { try { unlinkSync(file); } catch { /* gone, or another user's */ } };
const readText = (file) => { try { return readFileSync(file, "utf8"); } catch { return null; } };

// A refused share is never replaced by the default.
function keepFree() {
  const raw = process.env.DEVFLOW_GATE_KEEP_FREE;
  if (raw === undefined) return 0.25;
  if (!/^(?:0(?:\.\d+)?|\.\d+)$/.test(raw)) {
    throw new Refusal(`DEVFLOW_GATE_KEEP_FREE = ${JSON.stringify(raw)} is not a share from 0 up to but not including 1`);
  }
  return Number(raw);
}

// What the machine has, read from /proc and /sys only. A value that cannot be
// read is null and listed in `unread`.
// - Memory: /proc/meminfo, lowered to a control group limit (version 2). Use
//   under a limit counts without inactive file cache, or a container would
//   fill with cache and nothing would start.
// - Load: the 1 minute average. It belongs to the whole machine, so it is set
//   against the machine's processors, never against a quota.
// - Cores, the ledger's capacity: the processors of this control group,
//   lowered by its CPU quota.
function readMachine(share) {
  const text = (path) => readText(join(process.env.DEVFLOW_GATE_PROBE_ROOT || "/", path)) ?? "";
  const number = (path, pattern = /^(\d+)\n?$/) => { const found = pattern.exec(text(path)); return found ? Number(found[1]) : null; };
  const cpus = (path) => { // a list such as 0-3,8-11
    if (!/^\d+(?:-\d+)?(?:,\d+(?:-\d+)?)*\n?$/.test(text(path))) return null;
    return text(path).split(",").reduce((sum, part) => { const [from, to = from] = part.split("-").map(Number); return sum + to - from + 1; }, 0);
  };
  let total = number("proc/meminfo", /^MemTotal:\s+(\d+) kB$/m);
  let available = number("proc/meminfo", /^MemAvailable:\s+(\d+) kB$/m);
  if (total === null || available === null) total = available = null;
  else [total, available] = [total * 1024, available * 1024];
  const limit = number("sys/fs/cgroup/memory.max");
  if (total !== null && limit !== null && limit < total) {
    const current = number("sys/fs/cgroup/memory.current");
    const cache = number("sys/fs/cgroup/memory.stat", /^inactive_file (\d+)$/m);
    if (current === null || cache === null) total = available = null;
    else [total, available] = [limit, Math.min(available, Math.max(0, limit - Math.max(0, current - cache)))];
  }
  const processors = cpus("sys/devices/system/cpu/online");
  const quota = /^(\d+) (\d+)\n?$/.exec(text("sys/fs/cgroup/cpu.max"));
  let cores = cpus("sys/fs/cgroup/cpuset.cpus.effective") ?? processors;
  if (cores !== null && quota && Number(quota[2]) > 0) cores = Math.max(1, Math.min(cores, Math.floor(Number(quota[1]) / Number(quota[2]))));
  const load = number("proc/loadavg", /^(\d+(?:\.\d+)?) /);
  const mb = (value) => (value === null ? null : Math.floor(value / 1048576));
  const keepMb = total === null ? null : Math.ceil(mb(total) * share);
  return {
    processors,
    load1: load,
    memory_total_mb: mb(total),
    memory_available_mb: mb(available),
    keep_free: share,
    keep_mb: keepMb,
    capacity: { cores, memory_mb: total === null ? null : mb(total) - keepMb },
    unread: [total === null ? "memory" : null, load === null ? "load" : null, processors === null ? "processors" : null].filter(Boolean),
  };
}

// The gate's cost class and where it came from: the policy file of the
// current directory, and nothing the caller passes. Lookups use own keys only:
// a gate may be named `constructor`. A gate no policy classifies is heavy, and
// marked assumed so it can be told from a declared heavy. `full` is the gate
// the reader names as the policy's full gate, or null.
function costClass(gate) {
  const assumed = (why, full = null) => ({ class: "heavy", source: `assumed: ${why}`, full });
  const text = readText(POLICY_FILE);
  if (text === null) return assumed("no policy file");
  try {
    const doc = parseToml(text);
    if (isV3Policy(doc)) {
      const resolved = resolveV3(doc, {});
      const cost = resolved.run.gates.cost.value;
      const full = resolved.run.gates.full_gate.value;
      // The reader fills an unlisted gate in as heavy and says so in a warning.
      const filled = resolved.warnings.filter((w) => w.code === "gate-cost-default").flatMap((w) => w.gates);
      if (Object.hasOwn(cost, gate) && Object.hasOwn(CLASSES, cost[gate]) && !filled.includes(gate)) {
        return { class: cost[gate], source: "declared: [gates.cost]", full };
      }
      return assumed("[gates.cost] does not name it", full);
    }
    // The reader says what shape the file has: every shape but version 2 is refused here.
    requireOperatingV2(doc);
    const gates = resolveV2(doc, {}).gates;
    const role = Object.keys(V2_ROLE_CLASS).find((name) => gates[name] === gate);
    const full = gates.round_code;
    return role === undefined ? assumed("no [gates] role names it", full) : { class: V2_ROLE_CLASS[role], source: `built-in: [gates].${role}`, full };
  } catch (e) {
    return assumed(`the policy could not be resolved (${String(e.message).split("\n")[0]})`);
  }
}

// Try to take an exclusive kernel lock on an open file through flock(1), which
// Node lacks; never waits. The lock belongs to the open file, which this
// process keeps: it holds until the descriptor closes, and the kernel closes it
// when this process dies, however it dies. Only the status that means a
// conflict counts as held; any other failure is an error. A helper that died
// of a stop signal marks its error, and the runner ends by that signal.
function flock(fd) {
  const result = spawnSync("flock", ["-n", "3"], { stdio: ["ignore", "ignore", "ignore", fd] });
  if (result.error) throw result.error;
  if (result.status === 0 || result.status === 1) return result.status === 0;
  throw Object.assign(new Error(`flock ended with ${result.signal ?? `status ${result.status}`}`), { stop: STOP_SIGNALS.includes(result.signal) && result.signal });
}

// A new file that every user's runner can open, whatever the umask.
function create(file) {
  const fd = openSync(file, "wx");
  fchmodSync(fd, 0o644);
  return fd;
}

// null when the directory can hold slots, otherwise why not. One lock is taken
// through two descriptors: where the second attempt succeeds, a lock excludes
// nobody. That proves locks work here, not that another container sees them.
function unusable(dir, make) {
  const probe = join(dir, "slots", `${randomUUID()}.probe`);
  let first, second;
  try {
    if (!isAbsolute(dir)) return "it is not an absolute path";
    if (make) mkdirSync(dir, { recursive: true, mode: 0o700 });
    if (!statSync(dir).isDirectory()) return "it is not a directory";
    mkdirSync(join(dir, "slots"), { recursive: true });
    first = create(probe);
    second = openSync(probe, "r");
    if (!flock(first)) return "a new file there cannot be locked";
    if (flock(second)) return "a lock there does not exclude a second one";
    // What every attempt does: list the slots and open the admission lock.
    readdirSync(join(dir, "slots"));
    closeSync(openLock(dir));
    return null;
  } catch (e) {
    if (e.stop) throw e;
    if (e.code === "ENOENT") return e.syscall?.startsWith("spawn") ? "flock is not installed" : "it does not exist";
    return e.code ?? e.message;
  } finally {
    for (const fd of [first, second]) if (fd !== undefined) closeSync(fd);
    remove(probe);
  }
}

// Where slots are taken, and the mode that makes. Only a directory the
// operator named, and that works, is reserved mode. Otherwise slots are still
// taken, in a directory of this user, so clones in one container cannot race.
// An unread reading means no slots: the ledger has nothing to count against.
function ledgerDirectory(machine) {
  const named = process.env.DEVFLOW_GATE_DIR;
  const result = { mode: "best-effort", path: null, named: named !== undefined, reason: null };
  if (machine.unread.length > 0) {
    return { ...result, reason: `${machine.unread.join(" and ")} cannot be read here, so no slots are taken` };
  }
  let reason = "no machine directory is named in DEVFLOW_GATE_DIR";
  if (named !== undefined) {
    const why = unusable(named, false);
    if (why === null) return { ...result, mode: "reserved", path: named };
    reason = `the named directory ${JSON.stringify(named)} cannot be used: ${why}`;
  }
  const own = join(homedir(), ".local", "state", "dev-flow", "gates");
  const why = unusable(own, true);
  if (why === null) return { ...result, path: own, reason };
  return { ...result, reason: `${reason}; no slots are taken, because ${own} cannot be used: ${why}` };
}

function statement(dir, machine) {
  if (dir.mode === "reserved") {
    const size = `${machine.capacity.cores} core(s) and ${machine.capacity.memory_mb} MB (${machine.keep_mb} of ${machine.memory_total_mb} MB kept free)`;
    return `reserved mode in ${dir.path}: a gate started through the runner takes a slot there before it starts, unless it is nested, counted against ${size}`;
  }
  const slots = dir.path === null ? "" : `; slots are taken in ${dir.path}, which other containers do not share`;
  return `best-effort mode (${dir.reason})${slots}: admission reduces overload and does not rule it out`;
}

// A slot record's amounts, or null when it cannot be read.
function parseRecord(text) {
  let record;
  try { record = JSON.parse(text); } catch { return null; }
  const amount = (value) => typeof value === "number" && Number.isFinite(value) && value >= 0;
  if (record === null || typeof record !== "object" || Array.isArray(record)) return null;
  if (!Number.isInteger(record.format) || record.format < 1 || !amount(record.cores) || !amount(record.memory_mb)) return null;
  const slate = typeof record.slate === "string" ? { slate: record.slate, ceiling: record.ceiling } : {};
  return { gate: String(record.gate), class: String(record.class), cores: record.cores, memory_mb: record.memory_mb, ...slate };
}

// The live slots. A slot file nobody holds a lock on belongs to a dead owner:
// the kernel granting the lock is the proof, so no process id and no clock is
// read. A held record that cannot be read blocks and is never rewritten or
// deleted. Only under the admission lock: a slot is created and locked there.
function scan(dir) {
  const [held, blocked] = [[], []];
  for (const name of readdirSync(join(dir, "slots"))) {
    if (!SLOT_RE.test(name)) continue;
    const file = join(dir, "slots", name);
    let fd;
    try {
      fd = openSync(file, "r");
    } catch (e) {
      // A file that is there but cannot be opened may be held: it blocks.
      if (e.code !== "ENOENT") blocked.push(file);
      continue;
    }
    try {
      if (flock(fd)) {
        remove(file);
        continue;
      }
      const record = parseRecord(readFileSync(fd, "utf8"));
      if (record === null) blocked.push(file);
      else held.push({ file, ...record });
    } finally {
      closeSync(fd);
    }
  }
  return { held, blocked };
}

// The admission lock, opened for reading once it exists, so any user can take it.
function openLock(dir) {
  const file = join(dir, "admission.lock");
  try { return openSync(file, "r"); } catch { try { return create(file); } catch { return openSync(file, "r"); } }
}

// Run `decide` under the admission lock, or return `busy` when another runner decides.
function underAdmissionLock(dir, busy, decide) {
  const lock = openLock(dir);
  try {
    return flock(lock) ? decide() : busy;
  } finally {
    closeSync(lock);
  }
}

// null when the gate fits now, otherwise [kind, detail].
function refusal(need, machine, ledger, first) {
  const { capacity } = machine;
  // A reading that was there at the start and is gone is a reason to wait.
  const gone = machine.unread.filter((name) => !first.unread.includes(name));
  if (gone.length > 0) return ["reading", `${gone.join(" and ")} cannot be read any more`];
  if (ledger.blocked.length > 0) return ["record", `a held slot record cannot be read: ${ledger.blocked.join(", ")}`];
  const held = (key) => ledger.held.reduce((sum, slot) => sum + slot[key], 0);
  // The ledger: the held slots plus this gate fit inside this machine. A
  // dimension the class fills is taken whole, so such a gate runs alone.
  for (const [key, unit] of [["cores", "core(s)"], ["memory_mb", "MB"]]) {
    if (capacity[key] !== null && held(key) + Math.min(need[key], capacity[key]) > capacity[key]) {
      return ["slots", `${ledger.held.length} held slot(s) take ${held(key)} of ${capacity[key]} ${unit}`];
    }
  }
  // The live readings, which see work that took no slot. Each asks for what
  // the class needs, but never for more than half of the machine: no machine
  // is ever found all free. Every gate also takes off what all held slots
  // reserve, since gates that start together have not used that yet. A gate
  // that already uses what it reserved is counted twice then, on the safe side.
  const { memory_available_mb: available, keep_mb: keep, load1: load, processors } = machine;
  const ask = (key, size) => Math.min(need[key], size / 2);
  if (available !== null && available - held("memory_mb") - ask("memory_mb", capacity.memory_mb) < keep) {
    return ["memory", `${available} MB are available, held slots reserve ${held("memory_mb")} MB, the gate asks for ${ask("memory_mb", capacity.memory_mb)} MB and ${keep} MB stay free`];
  }
  if (load !== null && processors !== null && Math.floor(load) + held("cores") + ask("cores", processors) > processors) {
    return ["load", `the load is ${load} on ${processors} processor(s), held slots reserve ${held("cores")} core(s) and the gate asks for ${ask("cores", processors)}`];
  }
  return null;
}

// What holds a counted gate back before the machine is looked at, or null: the
// deadline of its hold, then its slate's ceiling. The ceiling counts the held
// slots that carry the slate, against the lowest ceiling among them and this
// request's, so no request can raise it.
function countedRefusal(opts, ask, held) {
  if (ask !== null && !ask.fresh && Date.now() >= ask.until) return ["deadline", "the deadline of its hold has passed"];
  if (opts.slate === undefined) return null;
  const same = held.filter((slot) => slot.slate === opts.slate);
  const ceiling = Math.min(opts.ceiling, ...same.map((slot) => slot.ceiling).filter((value) => Number.isInteger(value) && value >= 1));
  return same.length >= ceiling ? ["ceiling", `the ceiling of slate ${opts.slate}: ${same.length} of ${ceiling} full gate(s) running`] : null;
}

// The attempts of a counted gate, or null. Only the gate the reader names as
// the policy's full gate is counted.
function counted(opts) {
  if (opts.issue === undefined) return null;
  const { full } = costClass(opts.gate);
  if (full !== opts.gate) throw new Refusal(`--issue counts the policy's full gate only (${full ?? "the policy names none here"}), not ${opts.gate}\n${USAGE}`);
  return openLedger(opts.issue, flock);
}

// A counted gate that does not wait, because it is nested: its attempt starts
// now. Under a ceiling the gate it runs inside has to hold the slate's place.
function startNow(count, opts, tags) {
  if (count === null) return null;
  const outer = parseRecord(readText(process.env.DEVFLOW_GATE_SLOT ?? "") ?? "");
  if (opts.slate !== undefined && outer?.slate !== opts.slate) throw new Refusal(`a full gate of slate ${opts.slate} cannot start inside a gate that is not counted for that slate`);
  for (;;) {
    const finish = count.start(count.request(opts.budget, Date.now() + opts.waitMax * 1000).attempt, opts.gate, tags);
    if (finish !== null) return finish;
  }
}

// Create and lock this runner's slot. Called under the admission lock. `tags`
// are a counted gate's issue and slate.
function takeSlot(dir, gate, cost, need, tags) {
  const file = join(dir, "slots", `${randomUUID()}.slot.json`);
  const fd = create(file);
  if (!flock(fd)) throw new Error(`the new slot ${file} could not be locked`);
  const informative = { class_source: cost.source, pid: process.pid, started_at: new Date().toISOString(), directory: process.cwd() };
  writeSync(fd, `${JSON.stringify({ format: FORMAT, gate, class: cost.class, cores: need.cores, memory_mb: need.memory_mb, ...informative, ...tags })}\n`);
  return { file, fd };
}

// True when this gate was started by a gate that holds a slot, and must not
// wait for its own: DEVFLOW_GATE_SLOT names a slot somebody holds. A variable
// naming a file nobody holds is stale and ignored.
function nested() {
  let fd;
  try {
    fd = openSync(process.env.DEVFLOW_GATE_SLOT ?? "", "r");
    return !flock(fd);
  } catch (e) {
    if (e.stop) throw e;
    return false;
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

// The gate gets its own process group, and each stop signal this runner
// receives is forwarded to that group. `task` does not stop its command for a
// signal sent to `task` alone, and forces its exit on the third, so the signal
// has to reach the commands too, and once, whether it was sent to this runner
// or to its whole group. The handlers are installed first: a signal that comes
// while the gate is being started reaches it once it exists; before that the
// runner ends by the signal.
let child = null;
function onStop(signal) {
  if (child?.pid !== undefined) {
    try { process.kill(-child.pid, signal); } catch { /* the gate has ended */ }
    return;
  }
  process.removeAllListeners(signal);
  process.kill(process.pid, signal);
}

// Run the gate and end the way it did. What follows `--` goes to the target as
// its own arguments, so it can name no second target. The gate does not inherit
// the slot's descriptor, so a process it leaves behind cannot hold the room.
// `finish` writes a counted attempt's end down, before the slot is given back.
function runGate(gate, args, slot, env, finish = null) {
  child = spawn("task", args.length > 0 ? [gate, "--", ...args] : [gate], { stdio: "inherit", detached: true, env });
  const release = (exit, signal) => {
    if (finish !== null && !finish(exit, signal)) say(`the end of this attempt of ${gate} could not be written down: it counts as unknown`);
    if (slot === null) return;
    remove(slot.file);
    closeSync(slot.fd);
  };
  child.on("error", (e) => {
    release(e.code === "ENOENT" ? 127 : 126, null);
    say(`cannot start task: ${e.message}`);
    process.exit(e.code === "ENOENT" ? 127 : 126);
  });
  child.on("exit", (code, signal) => {
    release(code, signal);
    if (signal === null) process.exit(code);
    // Die by the gate's own signal, so the caller sees the same wait status.
    process.removeAllListeners(signal);
    process.kill(process.pid, signal);
    // Only reached for a signal this process ignores: never end green.
    process.exit(128 + (constants.signals[signal] ?? 0));
  });
}

async function run(opts) {
  const { gate } = opts;
  if (gate === undefined || !GATE_RE.test(gate)) throw new Refusal(`${JSON.stringify(gate)} is not a Taskfile target\n${USAGE}`);
  const share = keepFree();
  for (const signal of STOP_SIGNALS) process.on(signal, () => onStop(signal));
  const count = counted(opts);
  const tags = count === null ? {} : { issue: opts.issue, ...(opts.slate === undefined ? {} : { slate: opts.slate, ceiling: opts.ceiling }) };
  if (nested()) {
    say(`${gate} runs inside the slot ${process.env.DEVFLOW_GATE_SLOT}: it takes no room of its own`);
    return runGate(gate, opts.args, null, process.env, startNow(count, opts, tags));
  }
  const cost = costClass(gate);
  const need = CLASSES[cost.class];
  const first = readMachine(share);
  const dir = ledgerDirectory(first);
  // An outer gate admitted where no slots are taken says `none`. It counts only
  // where this runner takes none either, or a left-over process could skip admission.
  if (dir.path === null && process.env.DEVFLOW_GATE_SLOT === "none") {
    say(`${gate} runs inside a gate that was admitted where no slots are taken: it takes no room of its own`);
    return runGate(gate, opts.args, null, process.env, startNow(count, opts, tags));
  }
  // A ceiling is counted from the held slots: where none are taken it cannot be kept.
  if (dir.path === null && opts.slate !== undefined) throw new Refusal(`the ceiling of slate ${opts.slate} cannot be counted here: ${dir.reason}`);
  say(statement(dir, first));
  say(`${gate} is ${cost.class} (${cost.source}): ${need.cores} core(s), ${need.memory_mb} MB`);
  if (dir.path !== null && (need.cores >= first.capacity.cores || need.memory_mb >= first.capacity.memory_mb)) {
    say(`${gate} takes this whole machine (${first.capacity.cores} core(s), ${first.capacity.memory_mb} MB usable): it runs alone`);
  }
  // The deadline is fixed here, on the monotonic clock, and nothing moves it.
  // The first attempt always decides; a later one starts only before it.
  const started = performance.now();
  const deadline = started + opts.waitMax * 1000;
  // The same deadline on the wall clock: what a counted gate's first request
  // writes into its hold, which has to outlive this process.
  const ownUntil = Date.now() + opts.waitMax * 1000;
  let slot = null;
  let said = { kind: null, at: 0 };
  let busy = 0;
  // A counted gate: the attempt it asks for with its hold, and the function that writes its end down.
  let [ask, finish] = [null, null];
  for (let last = null; ; ) {
    // Ends the runner when the budget is spent or the hold has expired. A hold
    // that ends no later than this runner's own wait is the deadline that counts.
    if (count !== null) ask = count.request(opts.budget, ownUntil);
    const byHold = ask !== null && ask.until <= ownUntil;
    if (last !== null && !byHold && performance.now() >= deadline) {
      say(`${gate} was not admitted within ${opts.waitMax} s and did not start: ${last}`);
      process.exit(124);
    }
    const machine = readMachine(share);
    const decide = () => {
      const ledger = dir.path === null ? { held: [], blocked: [] } : scan(dir.path);
      const no = countedRefusal(opts, ask, ledger.held) ?? refusal(need, machine, ledger, first);
      if (no === null && dir.path !== null) slot = takeSlot(dir.path, gate, cost, need, tags);
      if (no !== null || count === null || (finish = count.start(ask.attempt, gate, tags)) !== null) return no;
      // Another runner started this attempt in between: give the slot back and ask again.
      if (slot !== null) [remove(slot.file), closeSync(slot.fd)];
      slot = null;
      return ["attempt", `attempt ${ask.attempt} of issue ${opts.issue} was started by another runner`];
    };
    // One attempt, decided under the admission lock: a second runner lists the
    // slots only after this one's slot exists and is locked.
    const no = dir.path === null ? decide() : underAdmissionLock(dir.path, ["lock", "another runner is deciding"], decide);
    if (no === null) break;
    const now = performance.now();
    // Another runner deciding is over in a moment: that is no look of this
    // runner's own and not worth a line, unless it lasts. Then the lock itself
    // is what this gate waits for, and the deadline applies to it too.
    busy = no[0] === "lock" ? busy + 1 : 0;
    if (busy === 0 || busy >= 25) last = no[1];
    const left = byHold ? ask.until - Date.now() : deadline - now;
    if (last === no[1] && left > 0 && (no[0] !== said.kind || now - said.at >= 60000)) {
      say(`waiting for room to run ${gate} (${cost.class}): ${no[1]}; ${Math.ceil(left / 60000)} min left`);
      said = { kind: no[0], at: now };
    }
    await sleep(busy > 0 ? 200 : Math.max(0, Math.min(opts.poll * 1000, left)));
  }
  say(`admitted ${gate} after ${Math.round((performance.now() - started) / 1000)} s`);
  return runGate(gate, opts.args, slot, { ...process.env, DEVFLOW_GATE_SLOT: slot === null ? "none" : slot.file }, finish);
}

// The attempts of one issue: how many, how the last one ended, an open or
// expired hold, and what a request would meet. It reads and changes nothing.
function issueStatus(opts) {
  const view = openLedger(opts.issue, flock).view(opts.budget);
  process.stdout.write(`${opts.json ? JSON.stringify(view, null, 2) : `issue ${opts.issue}: ${view.state}: ${view.reason}`}\n`);
}

function status(opts) {
  const machine = readMachine(keepFree());
  const dir = ledgerDirectory(machine);
  // null when another runner is deciding at this moment.
  const slots = dir.path === null ? { held: [], blocked: [] } : underAdmissionLock(dir.path, null, () => scan(dir.path));
  const report = { format: FORMAT, mode: dir.mode, reason: dir.reason, directory: { path: dir.path, named: dir.named }, machine, classes: CLASSES, slots };
  report.statement = `gate runner: ${statement(dir, machine)}`;
  process.stdout.write(`${opts.json ? JSON.stringify(report, null, 2) : report.statement}\n`);
}

function parseArgs(argv) {
  const opts = { command: argv[0], gate: undefined, waitMax: 14400, poll: 5, json: false, args: [] };
  const rest = argv.slice(1);
  const value = (flag, pattern, number = true) => {
    const text = rest.shift();
    if (text === undefined || !pattern.test(text)) throw new Refusal(`${flag} needs a value, got ${JSON.stringify(text)}\n${USAGE}`);
    return number ? Number(text) : text;
  };
  const limit = /^(?:[1-9]\d?|100)$/;
  while (rest.length > 0) {
    const arg = rest.shift();
    if (opts.command === "status" && arg === "--json") opts.json = true;
    // The issue and the slate are data: an issue is digits, a slate an id, and neither is ever a key.
    else if (arg === "--issue" && ["run", "status", "reopen"].includes(opts.command)) opts.issue = value(arg, /^[1-9]\d{0,8}$/, false);
    else if (arg === "--budget" && ["run", "status"].includes(opts.command)) opts.budget = value(arg, limit);
    else if (opts.command !== "run") throw new Refusal(USAGE);
    else if (arg === "--") opts.args = rest.splice(0);
    else if (arg === "--wait-max") opts.waitMax = value(arg, /^\d+$/);
    else if (arg === "--poll") opts.poll = value(arg, /^(?:\d+(?:\.\d+)?|\.\d+)$/);
    else if (arg === "--slate") opts.slate = value(arg, /^(?!\.{1,2}$)[A-Za-z0-9._-]{1,128}$/, false);
    else if (arg === "--ceiling") opts.ceiling = value(arg, limit);
    else if (opts.gate === undefined && !arg.startsWith("-")) opts.gate = arg;
    else throw new Refusal(USAGE);
  }
  if (opts.poll < 0.05 || opts.poll > 60) throw new Refusal(`--poll must be from 0.05 to 60\n${USAGE}`);
  // Each value has its own flag and no other source: a missing one is unbounded.
  if ((opts.slate === undefined) !== (opts.ceiling === undefined)) throw new Refusal(`--slate and --ceiling go together\n${USAGE}`);
  if (opts.issue === undefined && (opts.budget ?? opts.slate) !== undefined) throw new Refusal(`--budget and --slate need --issue\n${USAGE}`);
  if (opts.issue === undefined && opts.command === "reopen") throw new Refusal(USAGE);
  return opts;
}

try {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.command === "run") await run(opts);
  else if (opts.command === "status" && opts.issue !== undefined) issueStatus(opts);
  else if (opts.command === "status") status(opts);
  else if (opts.command === "reopen") say(`set aside: ${openLedger(opts.issue, flock).reopen()}`);
  else throw new Refusal(USAGE);
} catch (e) {
  if (e.stop) onStop(e.stop);
  say(e instanceof Refusal || e.refused ? e.message : `the runner could not run: ${e.stack ?? e}`);
  process.exit(e.refused ?? 125);
}
