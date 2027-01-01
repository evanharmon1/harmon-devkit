#!/usr/bin/env node
// dev-flow leased command group protocol v1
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
// With `--record DIR` the gate is counted (harmon-devkit#2541). DIR is the
// directory of the run. The runner is told nothing else and reads the rest:
// the full gate, the budget of full gate runs and the branch from the run's
// record, the issue and the slate's ceiling of full gates at once from the
// slate's plan. The attempts are written down (lib/gate-ledger.mjs), and the
// ceiling is counted from the held slots. A counted run ends 0 only when its
// own attempt then reads as green; its last line says how the attempt ended.
// 125 can so come before the gate (a spent budget, a damaged file, another
// runner took the attempt) or after it (it ended 0 and is not green), and 124
// means that its hold expired. Without `--record` nothing is counted.
//
// Environment:
//   DEVFLOW_GATE_DIR         The machine directory the operator named. Only a
//                            named, usable directory gives reserved mode.
//   DEVFLOW_GATE_KEEP_FREE   Share of memory kept free, 0 up to but not 1. Default 0.25.
//   DEVFLOW_GATE_COST_RUNS   Green runs before memory may fall below the estimate (1–32, default 5).
//   TASK_CONCURRENCY         The caller can lower the worker count with a positive whole number.
//   DEVFLOW_GATE_WORKERS     The runner overwrites this with the admitted worker count.
//   DEVFLOW_GATE_SLOT        Set by the runner for its gate: the slot it runs in,
//                            or `none`. A runner started inside does not wait.
//   DEVFLOW_LEASED_PRE_PR    Set to 1 by the leased advance owner.
//   DEVFLOW_LEASED_COMMAND   Set to 1 by the lane launcher. Either owner
//                            supplies a process group independent of slots.
//   DEVFLOW_GATE_PROBE_ROOT  Tests only: root for /proc, /sys and .config/dev-flow.
import { accessSync, closeSync, constants as fsConstants, fchmodSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync, realpathSync, renameSync, statSync, unlinkSync, writeFileSync, writeSync } from "node:fs";
import { spawn, spawnSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { constants, homedir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { isV3Policy, requireOperatingV2, resolveV2, resolveV3 } from "./devflow-policy.mjs";
import { parseToml } from "./lib/toml-lite.mjs";
import { checkout, openLedger } from "./lib/gate-ledger.mjs";

const USAGE =
  "usage: gate-runner.mjs run <gate> [--wait-max SECONDS] [--poll SECONDS] [-- <arguments of the gate>]\n" +
  "         counted: --record DIR, the directory of the run [--spent-budget-permission TEXT]\n" +
  "       gate-runner.mjs status [--json] [--record DIR]\n" +
  "       gate-runner.mjs reopen --record DIR";
// The slot record is a contract between releases: runners of other
// repositories, at other versions, share the directory. It states what the
// gate reserves, and every reader counts that against its own machine.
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
const STOP_SIGNALS = ["SIGINT", "SIGTERM", "SIGHUP", "SIGQUIT"];

class Refusal extends Error {}
const say = (text) => { try { process.stderr.write(`gate-runner: ${text}\n`); } catch { /* nobody reads it */ } };
const remove = (file) => { try { unlinkSync(file); } catch { /* gone, or another user's */ } };
const readText = (file) => { try { return readFileSync(file, "utf8"); } catch { return null; } };
const readJson = (file) => { try { return JSON.parse(readFileSync(file, "utf8")); } catch { return null; } };

// Read one snapshot per admission. Never look in the checkout for host settings.
// Parse each assignment separately so even a syntax error names its key.
function machineSettings() {
  const settings = Object.create(null);
  // A simulated machine owns its settings even when its caller inherits HOME.
  let home = process.env.DEVFLOW_GATE_PROBE_ROOT;
  if (!home) {
    try { home = homedir(); } catch (error) {
      // An unmapped container UID can still use a named shared directory.
      if (error.code === "ERR_SYSTEM_ERROR" && error.info?.code === "ENOENT") return settings;
      throw error;
    }
    if (!isAbsolute(home)) throw new Refusal("machine settings require an absolute home directory");
  }
  const config = join(home, ".config");
  const directory = join(config, "dev-flow");
  const file = join(directory, "machine.toml");
  let text;
  try {
    // A missing entry is optional. A link at any of these three entries must resolve.
    for (const path of [config, directory, file]) {
      const entry = lstatSync(path, { throwIfNoEntry: false });
      if (!entry) return settings;
      const target = entry.isSymbolicLink() ? statSync(path) : entry;
      if (path === file && !target.isFile()) throw new Error("expected a regular file");
    }
    text = readFileSync(file, "utf8");
  } catch (error) {
    throw new Refusal(`cannot read ${file}: ${error.message}`);
  }
  for (const [index, line] of text.split("\n").entries()) {
    if (/^\s*(?:#|$)/.test(line)) continue;
    let key = line.trim().split(/[\s=]/, 1)[0];
    const refuse = (why) => { throw new Refusal(`${file}:${index + 1}: ${key} ${why}`); };
    let entry;
    try { entry = parseToml(line); } catch { refuse("has invalid TOML syntax"); }
    const keys = Object.keys(entry);
    if (keys.length !== 1) refuse("needs one assignment per line");
    [key] = keys;
    if (Object.hasOwn(settings, key)) refuse("is repeated");
    const value = entry[key];
    switch (key) {
      case "gate_dir":
        if (typeof value !== "string" || !isAbsolute(value) || /\p{Cc}/u.test(value)) refuse("must be an absolute directory path");
        break;
      case "cores":
      case "memory_mb":
        if (!Number.isSafeInteger(value) || value < 1) refuse("must be a positive integer");
        break;
      case "keep_free":
        if (typeof value !== "number" || !(value >= 0 && value < 1)) refuse("must be a share from 0 up to but not including 1");
        break;
      case "cost_runs":
        if (!Number.isInteger(value) || value < 1 || value > 32) refuse("must be an integer from 1 to 32");
        break;
      default: refuse("is not a machine setting");
    }
    settings[key] = value;
  }
  return settings;
}

// A refused share is never replaced by the default.
function keepFree(settings) {
  const raw = process.env.DEVFLOW_GATE_KEEP_FREE;
  if (raw === undefined) return settings.keep_free ?? 0.25;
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
function readMachine(settings, share) {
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
    capacity: {
      cores: cores === null ? null : Math.min(cores, settings.cores ?? Infinity),
      memory_mb: total === null ? null : Math.min(mb(total) - keepMb, settings.memory_mb ?? Infinity),
    },
    unread: [total === null ? "memory" : null, load === null ? "load" : null, processors === null ? "processors" : null].filter(Boolean),
  };
}

// The gate's cost class and where it came from: the policy file of the
// current directory, and nothing the caller passes. Lookups use own keys only:
// a gate may be named `constructor`. A gate no policy classifies is heavy, and
// marked assumed so it can be told from a declared heavy.
function costClass(gate) {
  const assumed = (why) => ({ class: "heavy", source: `assumed: ${why}` });
  const text = readText(".devflow.toml");
  if (text === null) return assumed("no policy file");
  try {
    const doc = parseToml(text);
    if (isV3Policy(doc)) {
      const resolved = resolveV3(doc, {});
      const cost = resolved.run.gates.cost.value;
      // The reader fills an unlisted gate in as heavy and says so in a warning.
      const filled = resolved.warnings.filter((w) => w.code === "gate-cost-default").flatMap((w) => w.gates);
      if (Object.hasOwn(cost, gate) && Object.hasOwn(CLASSES, cost[gate]) && !filled.includes(gate)) {
        return { class: cost[gate], source: "declared: [gates.cost]" };
      }
      return assumed("[gates.cost] does not name it");
    }
    // The reader says what shape the file has: every shape but version 2 is refused here.
    requireOperatingV2(doc);
    const gates = resolveV2(doc, {}).gates;
    const role = Object.keys(V2_ROLE_CLASS).find((name) => gates[name] === gate);
    return role === undefined ? assumed("no [gates] role names it") : { class: V2_ROLE_CLASS[role], source: `built-in: [gates].${role}` };
  } catch (e) {
    return assumed(`the policy could not be resolved (${String(e.message).split("\n")[0]})`);
  }
}

// Shared with lane leases. Only the runner may fall back when an explicitly
// named directory is unusable. Keep host settings in the verified runner closure.
export const userGates = () => join(homedir(), ".local", "state", "dev-flow", "gates");
export const namedGateDirectory = (settings = machineSettings()) => process.env.DEVFLOW_GATE_DIR ?? settings.gate_dir;
function costRuns(settings) {
  const raw = process.env.DEVFLOW_GATE_COST_RUNS ?? String(settings.cost_runs ?? 5);
  if (!/^(?:[1-9]|[12]\d|3[0-2])$/.test(raw)) throw new Refusal("DEVFLOW_GATE_COST_RUNS must be an integer from 1 to 32");
  return Number(raw);
}

// Field 2 (comm) can contain spaces and parentheses. Start at field 3 (state).
// Fields 16 and 17 include CPU ticks of children waited for by task.
const fields = (text) => text.slice(text.lastIndexOf(")") + 2).split(" ");
function memorySample(proc, leader) {
  const children = new Map(), members = new Set();
  for (const pid of readdirSync(proc)) {
    if (!/^\d+$/.test(pid)) continue;
    const stat = readText(join(proc, pid, "stat"));
    if (!stat) continue; // gone between list and read
    const [, parent, , session] = fields(stat);
    if (!session) return NaN;
    // Under a lease owner the task is the subtree root but has no session of its own.
    if (Number(pid) === leader || Number(session) === leader) members.add(pid);
    if (!children.has(parent)) children.set(parent, []);
    children.get(parent).push(pid);
  }
  // Set iteration visits additions too, including children in a new session.
  let total = 0;
  for (const pid of members) {
    for (const next of children.get(pid) ?? []) members.add(next);
    const status = readText(join(proc, pid, "status"));
    // An exiting task can still report state R after releasing its memory.
    if (!status) continue;
    const anon = /^RssAnon:\s+(\d+) kB$/m.exec(status), shared = /^RssShmem:\s+(\d+) kB$/m.exec(status);
    if (anon && shared) total += Number(anon[1]) + Number(shared[1]);
  }
  return total;
}

function gateCosts(gate, estimate, threshold) {
  let proc, dir, warned = false;
  try {
    proc = dirname(realpathSync(join(process.env.DEVFLOW_GATE_PROBE_ROOT || "/", "proc/self")));
    if (!readText(join(proc, "self/stat"))) return null;
    const git = spawnSync("git", ["rev-parse", "--path-format=absolute", "--git-common-dir"], { encoding: "utf8" });
    if (git.status !== 0) return null;
    const key = createHash("sha256").update(realpathSync(git.stdout.trimEnd())).update("\0").update(gate).digest("hex");
    dir = join(userGates(), "costs", key);
  } catch { return null; }
  const warn = (e) => {
    if (!warned) say(`cost history unavailable for ${gate}: ${e.code ?? e.message}`);
    warned = true;
  };
  const files = () => {
    for (const path of [userGates(), dirname(dir), dir]) {
      mkdirSync(path, { recursive: true, mode: 0o700 });
      const st = lstatSync(path);
      if (!st.isDirectory() || st.uid !== process.getuid() || (path !== userGates() && (st.mode & 0o777) !== 0o700)) throw new Error("unsafe or read-only directory");
    }
    accessSync(dir, fsConstants.W_OK);
    return readdirSync(dir).filter(name => /^\d{13}-[a-f0-9-]{36}\.json$/.test(name)).sort().reverse().map(name => join(dir, name));
  };
  function reservation() {
    try {
      const runs = [];
      for (const file of files().slice(0, 32)) {
        let st;
        try { st = lstatSync(file); } catch { continue; }
        if (!st.isFile() || st.size > 1024 || st.uid !== process.getuid()) continue;
        const run = readJson(file);
        if (Number.isSafeInteger(run?.peak_kb) && run.peak_kb > 0 && Number.isSafeInteger(run.cpu_ms) && run.cpu_ms >= 0
          && Number.isSafeInteger(run.samples) && run.samples >= 2 && typeof run.green === "boolean") runs.push(run);
      }
      const greens = runs.filter(run => run.green);
      const ready = greens.length >= threshold, oldest = greens[Math.max(8, threshold) - 1];
      const window = oldest ? runs.slice(0, runs.indexOf(oldest) + 1) : runs;
      const peak = Math.max(0, ...window.map(run => run.peak_kb));
      const memory_mb = Math.max(1024, ready ? estimate / 2 : estimate, Math.ceil(1.2 * peak / 1024));
      const source = ready || memory_mb > estimate ? `measured: ${Math.ceil(peak / 1024)} MB highest of ${window.length} runs` : `class estimate: ${greens.length} of ${threshold} green runs`;
      return { memory_mb, source };
    } catch (e) { warn(e); return null; }
  }
  function observe() {
    const ticks = () => {
      const stat = fields(readText(join(proc, "self/stat")) ?? "");
      return Number(stat[13]) + Number(stat[14]);
    };
    const start = ticks();
    let timer, samples = 0, peak_kb = 0;
    function sweep() {
      const before = process.cpuUsage();
      try {
        const kb = memorySample(proc, child.pid);
        if (kb > 0) { samples++; peak_kb = Math.max(peak_kb, kb); }
      } catch { /* Skip this sweep and try again. */ }
      const { user, system } = process.cpuUsage(before);
      // CPU microseconds / 20 gives milliseconds at 2% of one core.
      timer = setTimeout(sweep, Math.max(250, Math.ceil((user + system) / 20)));
    }
    timer = setTimeout(sweep, 250);
    return () => {
      clearTimeout(timer);
      const cpu_ms = Math.max(0, (ticks() - start) * 10) || 0; // Linux USER_HZ is 100.
      if (samples >= 2) return { peak_kb, cpu_ms, samples };
    };
  }
  function save(reading, exit, signal, end, workerLimited) {
    try {
      if (!reading || (signal && signal !== "SIGKILL") || stopSent || end?.outcome === "unknown") return;
      say(`${gate} peak ${reading.peak_kb} KiB, CPU ${reading.cpu_ms} ms over ${reading.samples} samples`);
      if (workerLimited) return; // A smaller pool cannot predict the usual peak.
      const time = Math.max(Date.now(), Number(basename(files()[0] ?? "0").slice(0, 13)) + 1);
      const file = join(dir, `${time}-${randomUUID()}.json`), temp = file + ".tmp";
      const fd = openSync(temp, "wx", 0o600);
      try { writeFileSync(fd, JSON.stringify({ ...reading, green: exit === 0 })); renameSync(temp, file); }
      catch (e) { remove(temp); throw e; }
      finally { closeSync(fd); }
      files().slice(32).forEach(remove);
    } catch (e) { warn(e); }
  }
  return { reservation, observe, save };
}

// Try to take a kernel lock on an open file through flock(1), which Node
// lacks; never waits. The lock is exclusive, or shared for a reader that only
// asks whether a runner holds the exclusive one. The lock belongs to the open file, which this
// process keeps: it holds until the descriptor closes, and the kernel closes it
// when this process dies, however it dies. Only the status that means a
// conflict counts as held; any other failure is an error. A helper that died
// of a stop signal marks its error, and the runner ends by that signal.
function flock(fd, shared = false) {
  const result = spawnSync("flock", [shared ? "-sn" : "-n", "3"], { stdio: ["ignore", "ignore", "ignore", fd] });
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
function ledgerDirectory(machine, settings) {
  const named = namedGateDirectory(settings);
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
  const own = userGates();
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
  const slate = typeof record.slate === "string" ? { slate: record.slate, slate_root: record.slate_root } : {};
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
  // dimension the gate fills is taken whole, so such a gate runs alone.
  for (const [key, unit] of [["cores", "core(s)"], ["memory_mb", "MB"]]) {
    if (capacity[key] !== null && held(key) + Math.min(need[key], capacity[key]) > capacity[key]) {
      return ["slots", `${ledger.held.length} held slot(s) take ${held(key)} of ${capacity[key]} ${unit}`];
    }
  }
  // The live readings, which see work that took no slot. Each asks for what
  // the gate reserves, but never for more than half of the machine: no machine
  // is ever found all free. Every gate also takes off what all held slots
  // reserve, since gates that start together have not used that yet. A gate
  // that already uses what it reserved is counted twice then, on the safe side.
  const { memory_available_mb: available, keep_mb: keep, load1: load, processors } = machine;
  const ask = (key, size) => Math.min(need[key], size / 2);
  // A smaller slot budget must never relax the live memory check.
  const usable = machine.memory_total_mb - keep;
  if (available !== null && available - held("memory_mb") - ask("memory_mb", usable) < keep) {
    return ["memory", `${available} MB are available, held slots reserve ${held("memory_mb")} MB, the gate asks for ${ask("memory_mb", usable)} MB and ${keep} MB stay free`];
  }
  if (load !== null && processors !== null && Math.floor(load) + held("cores") + ask("cores", processors) > processors) {
    return ["load", `the load is ${load} on ${processors} processor(s), held slots reserve ${held("cores")} core(s) and the gate asks for ${ask("cores", processors)}`];
  }
  return null;
}

// What holds a counted gate back before the machine is looked at, or null: its
// slate's ceiling, counted from the held slots, each of which carries its slate
// by its name and the root it lies in: two repositories can have a slate of
// one name.
function countedRefusal(count, held) {
  if (count === null || count.ceiling === undefined) return null;
  const same = held.filter((slot) => slot.slate === count.slate && slot.slate_root === count.root).length;
  return same >= count.ceiling ? ["ceiling", `the ceiling of slate ${count.slate}: ${same} of ${count.ceiling} full gate(s) running`] : null;
}

const isTable = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
const isLimit = (value) => Number.isInteger(value) && value >= 1 && value <= 100;

// What the plan of a slate says of a run: its issue, from the newest revision
// that names the run, and the slate's ceiling, the lowest among the profiles
// of the lanes in the newest revision. null when no revision names the run
// with its issue and the issue's repository, or the plan has another shape.
function fromPlan(file, run) {
  try {
    const plans = readJson(file).revisions.map((revision) => revision.plan);
    const lanes = (plan) => [...plan.lanes, ...(plan.retained_lanes ?? []).map((entry) => ({ ...entry.lane, policy: entry.policy }))];
    const named = plans.findLast((plan) => lanes(plan).some((lane) => lane.run_id === run));
    const lane = lanes(named).find((entry) => entry.run_id === run);
    const about = named.issues?.find((entry) => entry.number === lane.issue);
    // A lane's repository, else the plan's, as the plan's own writer reads it.
    // Only where the plan names none: the one in the issue's address.
    const repo = lane.repo ?? named.repo ?? /^https:\/\/github\.com\/([^/]+\/[^/]+)\/issues\//.exec(about?.url ?? "")?.[1];
    // Owner, repository and number each become a directory of the attempts.
    if (!/^[A-Za-z0-9_-]+\/(?!\.{1,2}$)[A-Za-z0-9._-]+$/.test(repo) || !Number.isInteger(lane.issue) || lane.issue < 1) return null;
    const newest = plans.at(-1);
    const profile = (entry) => entry.policy ?? newest.lane_profiles?.find((other) => other.lane === entry.lane)?.policy ?? newest.policy;
    const ceilings = lanes(newest).map((entry) => profile(entry)?.gates?.max_concurrent_full_gates ?? null).filter((value) => value !== null);
    if (!ceilings.every(isLimit)) return null;
    return { issue: `${repo}#${lane.issue}`.toLowerCase(), ceiling: ceilings.length === 0 ? undefined : Math.min(...ceilings) };
  } catch {
    return null;
  }
}

// What a counted gate (--record) is held to, or null for a gate that is not
// counted. The runner is told one thing, the directory of the run,
// <root>/runs/<run-id>, and reads the rest:
//   policy.json   the policy as it was resolved for that run: the full gate
//                 and the run's budget
//   branch.json   the branch of the run
//   owner-slate   the slate
//   <root>/slates/<slate>/plan.json   the issue and the slate's ceiling
// Only these shapes are known here: another one is refused, and nothing is
// guessed. The attempts lie in the same root, under one key for the issue,
// whatever the current directory or GIT_DIR say.
function counted(opts) {
  if (opts.record === undefined) return null;
  const refuse = (why) => { throw new Refusal(`--record ${JSON.stringify(opts.record)}: ${why}`); };
  const dir = resolve(opts.record);
  const policy = readJson(join(dir, "policy.json"));
  const known = isTable(policy) && policy.policy_schema_version === undefined && isTable(policy.rounds) && isTable(policy.gates) && typeof policy.gates.round_code === "string";
  if (!known) refuse("its policy.json is missing or has another shape than this runner knows");
  const budget = policy.rounds.full_gate_runs ?? undefined;
  if (budget !== undefined && !isLimit(budget)) refuse("its policy.json holds a budget of full gate runs that is not a number from 1 to 100");
  const slate = /^(?!\.{1,2}$)[A-Za-z0-9._-]{1,128}$/.exec((readText(join(dir, "owner-slate")) ?? "").trim())?.[0];
  const branch = readJson(join(dir, "branch.json"))?.branch;
  if (slate === undefined || typeof branch !== "string" || basename(dirname(dir)) !== "runs") refuse("it is not the directory of a run with its owner-slate and branch.json");
  const root = dirname(dirname(dir));
  // Read at the call, and again before each look: the ceiling is the slate's of that moment.
  const plan = () => fromPlan(join(root, "slates", slate, "plan.json"), basename(dir)) ?? refuse(`the plan of slate ${slate} does not name this run with its issue and the issue's repository, or holds a ceiling that is no number from 1 to 100, or has another shape than this runner knows`);
  const record = { root, issue: plan().issue, gate: policy.gates.round_code, budget };
  // Where flock is not installed no slots are taken and nothing can be told about a running gate: the attempts are still written down.
  const lock = (fd, shared) => { try { return flock(fd, shared); } catch (e) { if (e.code === "ENOENT") return true; throw e; } };
  return { ...record, slate, branch, plan, ceiling: plan().ceiling, ledger: openLedger(record, lock) };
}

// A nested gate takes no slot, so its slate could not count it: a counted gate
// does not start inside another gate.
function notNested(count) {
  if (count !== null) throw new Refusal("a counted gate (--record) cannot start inside another gate: it would take no slot of its own");
}

// Create and lock this runner's slot. Called under the admission lock. `tags`
// are a counted gate's issue and its slate.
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

// Normally the gate gets its own process group, and each stop signal this runner
// receives is forwarded to that group. `task` does not stop its command for a
// signal sent to `task` alone, and forces its exit on the third, so the signal
// has to reach the commands too, and once, whether it was sent to this runner
// or to its whole group. The handlers are installed first: a signal that comes
// while the gate is being started reaches it once it exists; before that the
// runner ends by the signal.
// A lease owner cancels the whole group. Never detach a subgate from that
// group or forward a signal the group already received.
const ownsGateGroup = process.env.DEVFLOW_LEASED_PRE_PR !== "1" && process.env.DEVFLOW_LEASED_COMMAND !== "1";
let child = null;
let stopSent = null; // the first stop signal sent on: a gate that was told to stop has shown nothing
function onStop(signal) {
  if (child?.pid !== undefined) {
    stopSent ??= signal;
    if (!ownsGateGroup) return;
    try { process.kill(-child.pid, signal); } catch { /* the gate has ended */ }
    return;
  }
  process.removeAllListeners(signal);
  process.kill(process.pid, signal);
}

// Run the gate and end the way it did. What follows `--` goes to the target as
// its own arguments, so it can name no second target. The gate does not inherit
// the slot's descriptor, so a process it leaves behind cannot hold the room.
// `finish` writes a counted attempt's end down and reads the attempt back,
// before the slot is given back. A counted run ends 0 only when that reads as
// green, and its last line says how the attempt ended.
function runGate(gate, args, slot, env, finish = null, costs = null, workerLimited = false) {
  const measured = args.length ? null : costs?.observe();
  child = spawn("task", args.length > 0 ? [gate, "--", ...args] : [gate], { stdio: "inherit", detached: ownsGateGroup, env });
  const release = (exit, signal, reading) => {
    const end = finish === null ? null : finish(exit, signal, stopSent);
    costs?.save(reading, exit, signal, end, workerLimited);
    if (slot !== null) {
      remove(slot.file);
      closeSync(slot.fd);
    }
    if (end !== null) say(`attempt ${end.attempt} of ${gate} is ${end.outcome}: ${end.detail}`);
    return end === null || end.outcome === "green";
  };
  child.on("error", (e) => {
    release(e.code === "ENOENT" ? 127 : 126, null);
    say(`cannot start task: ${e.message}`);
    process.exit(e.code === "ENOENT" ? 127 : 126);
  });
  child.on("exit", (code, signal) => {
    const green = release(code, signal, measured?.());
    if (signal === null) process.exit(code === 0 && !green ? 125 : code);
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
  const settings = machineSettings();
  const share = keepFree(settings);
  const threshold = costRuns(settings);
  for (const signal of STOP_SIGNALS) process.on(signal, () => onStop(signal));
  const count = counted(opts);
  if (count !== null && count.gate !== gate) throw new Refusal(`--record counts the full gate of its run only (${count.gate}), not ${gate}`);
  // What a counted attempt is bound to, read now, before any lock: the branch,
  // the commit and whether the tree is clean. The gate starts only on the
  // branch of its run, so not in another checkout, and not where GIT_DIR points.
  // A gate that cannot become green does not start, and spends nothing.
  const here = count === null ? null : checkout();
  if (count !== null && here.branch !== count.branch) {
    throw new Refusal(`a counted gate starts on the branch of its run, ${count.branch}: this checkout is on ${here.branch ?? "no branch"}`);
  }
  if (count !== null && (here.commit === null || !here.clean)) {
    throw new Refusal("a counted gate checks one clean commit, and this checkout has changes that are not committed, or no commit: nothing was spent");
  }
  const tags = count === null ? {} : { issue: count.issue, slate: count.slate, slate_root: count.root };
  if (nested()) {
    notNested(count);
    say(`${gate} runs inside the slot ${process.env.DEVFLOW_GATE_SLOT}: it takes no room of its own`);
    return runGate(gate, opts.args, null, process.env);
  }
  const cost = count === null ? costClass(gate) : { class: "heavy", source: "the run's record: its full gate" };
  const estimate = CLASSES[cost.class];
  const first = readMachine(settings, share);
  const dir = ledgerDirectory(first, settings);
  // An outer gate admitted where no slots are taken says `none`. It counts only
  // where this runner takes none either, or a left-over process could skip admission.
  if (dir.path === null && process.env.DEVFLOW_GATE_SLOT === "none") {
    notNested(count);
    say(`${gate} runs inside a gate that was admitted where no slots are taken: it takes no room of its own`);
    return runGate(gate, opts.args, null, process.env);
  }
  // A slate's ceiling is counted from the held slots: where none are taken it
  // cannot be kept. Asked at the call and again at each look, with the ceiling
  // that is read there.
  const kept = () => {
    if (dir.path === null && count?.ceiling !== undefined) throw new Refusal(`the ceiling of slate ${count.slate} cannot be counted here: ${dir.reason}`);
  };
  kept();
  say(statement(dir, first));
  const costs = gateCosts(gate, estimate.memory_mb, threshold);
  const limit = process.env.TASK_CONCURRENCY;
  const caller = /^0*[1-9]\d*$/.test(limit) ? Number(limit) : Infinity;
  const configured = settings.cores ?? Infinity;
  let workers, allotment;
  let announced;
  // The deadline is fixed here, on the monotonic clock, and nothing moves it.
  // The first attempt always decides; a later one starts only before it.
  // The same deadline on the wall clock, taken first so that it is never the
  // later one: a counted gate's first request writes it into its hold, which
  // has to outlive this process.
  const ownUntil = Date.now() + opts.waitMax * 1000;
  const started = performance.now();
  // A counted gate asks for one attempt, here and once: the next one, with its
  // hold. It ends the runner when the budget is spent or the hold has expired.
  // It waits no longer than that hold: a later request for the same attempt
  // has what is left of it.
  const ask = count === null ? null : count.ledger.request(ownUntil, opts.permission);
  const wait = ask === null ? opts.waitMax * 1000 : Math.min(opts.waitMax * 1000, ask.until - Date.now());
  const deadline = started + wait;
  const lost = () => new Refusal(`attempt ${ask.attempt} of ${count.issue} was started by another runner, and this one asks for no other`);
  let slot = null;
  let said = { kind: null, at: 0 };
  let busy = 0;
  let finish = null; // writes the end of a counted attempt down
  for (let last = null; ; ) {
    // A counted gate that waits also ends when the wall clock has passed the
    // deadline of its hold: the monotonic clock stands still while the machine
    // sleeps, and a request is never admitted after its deadline.
    if (last !== null && (performance.now() >= deadline || (ask !== null && Date.now() >= ask.until))) {
      say(`${gate} was not admitted within ${Math.round(wait / 1000)} s and did not start: ${last}`);
      process.exit(124);
    }
    // Once more before it asks for room, outside the admission lock: the plan
    // still names the run, with the slate's ceiling of this moment, and the
    // checkout is still the clean commit the runner was called on.
    if (count !== null) count.ceiling = count.plan().ceiling;
    kept();
    if (count !== null && JSON.stringify(checkout()) !== JSON.stringify(here)) {
      throw new Refusal(`the checkout changed while ${gate} waited: a counted gate checks the one clean commit it was called on (${here.commit}), and nothing was spent`);
    }
    const machine = readMachine(settings, share);
    const decide = () => {
      // While it waits it only looks whether its attempt is still free.
      if (count?.ledger.taken(ask.attempt)) throw lost();
      const ledger = dir.path === null ? { held: [], blocked: [] } : scan(dir.path);
      const reading = costs?.reservation();
      const need = { ...estimate, memory_mb: reading?.memory_mb ?? estimate.memory_mb };
      allotment = Math.min(need.cores, machine.capacity.cores ?? need.cores);
      workers = Math.min(allotment, configured, caller);
      let line = `${gate} is ${cost.class} (${cost.source}): ${need.cores} core(s), ${need.memory_mb} MB (${reading?.source ?? "class estimate"}), ${workers} worker(s)`;
      if (dir.path !== null && machine.unread.length === 0 &&
          (need.cores >= machine.capacity.cores || need.memory_mb >= machine.capacity.memory_mb))
        line += `\n${gate} takes this whole machine (${machine.capacity.cores} core(s), ${machine.capacity.memory_mb} MB usable): it runs alone`;
      if (line !== announced) {
        line.split("\n").forEach(say);
        announced = line;
      }
      const no = countedRefusal(count, ledger.held) ?? refusal(need, machine, ledger, first);
      if (no === null && dir.path !== null) slot = takeSlot(dir.path, gate, cost, need, tags);
      if (no !== null || count === null || (finish = count.ledger.start(ask.attempt, here, { ...tags, permission: opts.permission })) !== null) return no;
      // Another runner started the attempt in this very moment: give the slot back.
      if (slot !== null) [remove(slot.file), closeSync(slot.fd)];
      throw lost();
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
    if (last === no[1] && now < deadline && (no[0] !== said.kind || now - said.at >= 60000)) {
      say(`waiting for room to run ${gate} (${cost.class}): ${no[1]}; ${Math.ceil((deadline - now) / 60000)} min left`);
      said = { kind: no[0], at: now };
    }
    await sleep(busy > 0 ? 200 : Math.max(0, Math.min(opts.poll * 1000, deadline - now)));
  }
  say(`admitted ${gate} after ${Math.round((performance.now() - started) / 1000)} s`);
  // Older runners share history but do not know the machine file's worker cap.
  const workerLimited = workers < allotment || configured < estimate.cores;
  return runGate(gate, opts.args, slot, { ...process.env, DEVFLOW_GATE_SLOT: slot === null ? "none" : slot.file,
    TASK_CONCURRENCY: String(workers), DEVFLOW_GATE_WORKERS: String(workers) }, finish, costs, workerLimited);
}

// The attempts of the issue of a run: how many, how the last one ended, an
// open or expired hold, and what a request would meet. It reads and changes nothing.
function issueStatus(opts) {
  const count = counted(opts);
  const view = { ...count.ledger.view(), full_gate: count.gate, branch: count.branch, slate: count.slate, ceiling: count.ceiling ?? null };
  process.stdout.write(`${opts.json ? JSON.stringify(view, null, 2) : `${view.issue}: ${view.state}: ${view.reason}`}\n`);
}

function status(opts) {
  const settings = machineSettings();
  costRuns(settings);
  const machine = readMachine(settings, keepFree(settings));
  const dir = ledgerDirectory(machine, settings);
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
  while (rest.length > 0) {
    const arg = rest.shift();
    if (opts.command === "status" && arg === "--json") opts.json = true;
    else if (arg === "--record" && ["run", "status", "reopen"].includes(opts.command)) opts.record = value(arg, /./, false);
    else if (opts.command !== "run") throw new Refusal(USAGE);
    else if (arg === "--") opts.args = rest.splice(0);
    else if (arg === "--wait-max") opts.waitMax = value(arg, /^\d+$/);
    else if (arg === "--poll") opts.poll = value(arg, /^(?:\d+(?:\.\d+)?|\.\d+)$/);
    // The operator's word for one more attempt over a spent budget: one line that says something.
    else if (arg === "--spent-budget-permission") opts.permission = value(arg, /^(?=.*[\p{L}\p{N}\p{P}\p{S}])\P{Cc}+$/u, false);
    else if (opts.gate === undefined && !arg.startsWith("-")) opts.gate = arg;
    else throw new Refusal(USAGE);
  }
  if (opts.poll < 0.05 || opts.poll > 60) throw new Refusal(`--poll must be from 0.05 to 60\n${USAGE}`);
  if (opts.record === undefined && (opts.command === "reopen" || opts.permission !== undefined)) throw new Refusal(USAGE);
  return opts;
}

async function main() {
  // A reader of stderr that went away must never end the runner, or its gate
  // would run on without a slot and its success would read as a failure.
  process.stderr.on("error", () => {});
  const opts = parseArgs(process.argv.slice(2));
  if (opts.command === "run") await run(opts);
  else if (opts.command === "status" && opts.record !== undefined) issueStatus(opts);
  else if (opts.command === "status") status(opts);
  else if (opts.command === "reopen") say(`set aside: ${counted(opts).ledger.reopen()}`);
  else throw new Refusal(USAGE);
}

// A skills swap can remove the entry path after Node loads this module.
// Older Node releases supply an absolute script argument. Compare it before
// resolving symlinks, and fail visibly if the link can no longer be resolved.
function legacyMain() {
  const entry = process.argv[1];
  if (!entry || !isAbsolute(entry)) return false;
  const loaded = fileURLToPath(import.meta.url);
  return entry === loaded || realpathSync(entry) === loaded;
}

if (import.meta.main ?? legacyMain()) {
  try {
    await main();
  } catch (e) {
    if (e.stop) onStop(e.stop);
    say(e instanceof Refusal || e.refused ? e.message : `the runner could not run: ${e.stack ?? e}`);
    process.exit(e.refused ?? 125);
  }
}
