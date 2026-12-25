// lib/gate-ledger.mjs — the full gate attempts of one issue (harmon-devkit#2541).
//
// A history, kept in <dev-flow-v2 root>/gate-attempts/<issue>/, in the root the
// run's record lies in, and never read for concurrency: gate-runner.mjs counts
// running gates from its own slots. Every worktree of a clone shares the root;
// another clone counts for itself. Attempt k leaves these files. Each is
// created complete and once (written under another name, then linked to its
// own), never opened for writing again and never removed:
//   <k>.hold.<g>.json    request g for attempt k: the deadline of its wait
//   <k>.reopen.<g>.json  hold g had expired and was set aside: the next
//                        request makes hold g+1
//   <k>.start.json       the gate started, so the attempt is spent. The runner
//                        that wrote it keeps a kernel lock on it while the gate runs.
//   <k>.result.json      how the gate ended, written by that same runner
// The count is the highest start number, taken from the names alone, so a file
// that cannot be read still counts: such a start is spent, such a result is
// unknown and such a hold has expired. Any other name refuses every request,
// and nothing here ever lowers the count. See docs/guides/gate-runner.md.
import { closeSync, linkSync, mkdirSync, openSync, readdirSync, readFileSync, unlinkSync, writeSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { join } from "node:path";

const FORMAT = 1;
const NAME_RE = /^([1-9]\d{0,5})\.(?:(start|result)|(hold|reopen)\.([1-9]\d{0,3}))\.json$/;
const TEMP_RE = /^\.[0-9a-f-]{36}\.tmp$/; // a name of the moment; a crash can leave one

// An error the runner ends with: its message, and 124 (a deadline passed) or 125.
const refused = (message, status = 125) => Object.assign(new Error(message), { refused: status });
const git = (...args) => {
  const result = spawnSync("git", args, { encoding: "utf8" });
  return result.status === 0 ? result.stdout.trim() : null;
};
// What a green result is green for: the commit, and whether the tree is clean.
const tree = () => ({ commit: git("rev-parse", "HEAD"), clean: git("status", "--porcelain", "--untracked-files=all") === "" });
const now = () => new Date().toISOString();

// `root`, `issue`, `gate` (the full gate) and `budget` come from the run's
// record. `flock(fd)` is the runner's: true when it took the lock.
export function openLedger({ root, issue, gate, budget }, flock) {
  const dir = join(root, "gate-attempts", issue.replace("/", "__"));
  const file = (attempt, kind) => join(dir, `${attempt}.${kind}.json`);

  // A file's content, or null when it cannot be read as this attempt's.
  const read = (attempt, kind) => {
    try {
      const record = JSON.parse(readFileSync(file(attempt, kind), "utf8"));
      const own = record !== null && typeof record === "object" && Number.isInteger(record.format) && record.format >= 1;
      return own && record.issue === issue && record.attempt === attempt ? record : null;
    } catch {
      return null;
    }
  };

  // Create a file complete or not at all. null: the name is taken. With `lock`
  // the open file is returned, locked before its name exists.
  const create = (attempt, kind, fields, lock = false) => {
    mkdirSync(dir, { recursive: true });
    const temp = join(dir, `.${randomUUID()}.tmp`);
    const fd = openSync(temp, "wx");
    let made = false;
    try {
      writeSync(fd, `${JSON.stringify({ format: FORMAT, issue, attempt, ...fields })}\n`);
      if (lock && !flock(fd)) throw new Error(`the new file of attempt ${attempt} could not be locked`);
      linkSync(temp, file(attempt, kind));
      made = true;
    } catch (e) {
      if (e.code !== "EEXIST") throw e;
    } finally {
      unlinkSync(temp);
      if (!(made && lock)) closeSync(fd);
    }
    return made ? (lock ? fd : true) : null;
  };

  // True while the runner that wrote the start file is alive.
  const running = (attempt) => {
    let fd;
    try {
      fd = openSync(file(attempt, "start"), "r");
      return !flock(fd);
    } catch {
      return false;
    } finally {
      if (fd !== undefined) closeSync(fd);
    }
  };

  // How a started attempt ended. Green needs all of: the record's full gate,
  // an explicit 0, no stop sent on to the gate, one clean commit that did not
  // move, and both files in the format this runner writes.
  const outcome = (attempt, written) => {
    const [start, result] = [read(attempt, "start"), read(attempt, "result")];
    const say = (kind, detail) => ({ attempt, outcome: kind, detail, commit: start?.commit ?? null });
    if (!written) return running(attempt) ? say("running", "the gate is running") : say("unknown", "the gate left no result: its runner died or its session ended");
    if (start === null || result === null) return say("unknown", `the ${start === null ? "start" : "result"} file cannot be read`);
    if (typeof result.signal === "string") return say("red", `signal ${result.signal}`);
    if (Number.isInteger(result.exit) && result.exit !== 0 && result.signal === null) return say("red", `exit ${result.exit}`);
    if (result.exit !== 0 || result.signal !== null) return say("unknown", "the result names no exit status");
    if (start.format !== FORMAT || result.format !== FORMAT) return say("unknown", "the gate ended 0, but its files are in another format than this runner writes");
    if (start.gate !== gate) return say("unknown", `the gate ended 0, but it was ${JSON.stringify(start.gate)} and not the full gate ${gate}`);
    if (result.stopped !== null) return say("unknown", `the gate ended 0 after a stop signal (${String(result.stopped)}) was sent on to it`);
    const bound = typeof start.commit === "string" && start.commit === result.commit && start.clean === true && result.clean === true;
    return bound ? say("green", `exit 0 on ${start.commit}`) : say("unknown", "the gate ended 0, but not on one clean commit that stayed in place");
  };

  // What the directory says now.
  const view = () => {
    let names = [];
    try {
      names = readdirSync(dir);
    } catch (e) {
      if (e.code !== "ENOENT") throw refused(`the attempts of issue ${issue} cannot be read (${e.code}): ${dir}`);
    }
    const has = { start: [], result: [], hold: [], reopen: [] }; // [attempt, generation]
    for (const name of names) {
      const found = NAME_RE.exec(name);
      if (found) has[found[2] ?? found[3]].push([Number(found[1]), Number(found[4] ?? 0)]);
      else if (!TEMP_RE.test(name)) throw refused(`${join(dir, name)} is no file of the attempts of issue ${issue}: nothing is counted or started until a person has looked at it`);
    }
    const used = Math.max(0, ...has.start.map(([attempt]) => attempt));
    const next = used + 1;
    const stray = [...has.result.filter(([attempt]) => attempt > used), ...[...has.hold, ...has.reopen].filter(([attempt]) => attempt > next)][0];
    if (stray !== undefined) throw refused(`${dir} holds a file of attempt ${stray[0]}, which never started: nothing is counted or started until a person has looked at it`);
    const last = used === 0 ? null : outcome(used, has.result.some(([attempt]) => attempt === used));
    // The open hold of the next attempt: its latest one, unless that was set aside.
    const latest = (kind) => Math.max(0, ...has[kind].filter(([attempt]) => attempt === next).map(([, generation]) => generation));
    const holds = latest("hold");
    let hold = null;
    if (holds > latest("reopen")) {
      const until = Date.parse(read(next, `hold.${holds}`)?.deadline_at ?? "");
      hold = { attempt: next, deadline_at: Number.isNaN(until) ? null : new Date(until).toISOString(), expired: !(Date.now() < until) };
    }
    // `spent`: no further attempt may start. The reason always says how the last attempt ended.
    const spent = budget !== undefined && used >= budget;
    const count = spent ? `the budget is spent (${used} of ${budget}) and ` : "";
    const ended = last === null ? "" : `the last full gate is ${last.outcome}: ${last.detail}`;
    let [state, reason] = ["available", `attempt ${next}${budget === undefined ? "" : ` of ${budget}`} may start${last === null ? "" : `; ${ended}`}`];
    if (hold?.expired) [state, reason] = ["blocked", `the hold of attempt ${next} expired${hold.deadline_at === null ? ": its file cannot be read" : ` at ${hold.deadline_at}`}${last === null ? "" : `; ${ended}`}`];
    else if (last?.outcome === "running") [state, reason] = ["running", `${count}attempt ${used} is running`];
    else if (spent && last.outcome === "green") [state, reason] = ["spent-green", `${count}the last full gate was green on ${last.commit}`];
    else if (spent) [state, reason] = ["blocked", `${count}${ended}`];
    return { format: FORMAT, issue, directory: dir, attempts: used, budget: budget ?? null, spent, next, last, hold, holds, state, reason };
  };

  // Before every look: the attempt asked for and the deadline of its hold. The
  // hold is made by the first request, with that request's deadline `until`
  // (wall clock, milliseconds), and read by every later one. `fresh`: this
  // call made it, and its maker may look once whatever the deadline.
  const request = (until) => {
    for (let made = null; ; ) {
      const seen = view();
      const fresh = made === `${seen.next}.${seen.holds}`;
      if ((seen.spent || seen.hold?.expired) && !fresh) throw refused(`issue ${issue}: ${seen.reason}`, seen.hold?.expired ? 124 : 125);
      if (seen.hold !== null) return { attempt: seen.next, until: Date.parse(seen.hold.deadline_at), fresh };
      const hold = { requested_at: now(), deadline_at: new Date(until).toISOString() };
      made = create(seen.next, `hold.${seen.holds + 1}`, hold) === null ? null : `${seen.next}.${seen.holds + 1}`;
    }
  };

  // The gate starts and the attempt is spent. Returns the function that writes
  // its end down and reads the attempt back as `view` would, or null when
  // another runner took the attempt. `stopped`: the stop signal sent on, or null.
  const start = (attempt, tags) => {
    const fd = create(attempt, "start", { gate, started_at: now(), ...tree(), ...tags }, true);
    if (fd === null) return null;
    return (exit, signal, stopped) => {
      try {
        const written = create(attempt, "result", { exit, signal, stopped, finished_at: now(), ...tree() }) !== null;
        return written ? outcome(attempt, true) : { attempt, outcome: "unknown", detail: "a result of this attempt was there already" };
      } catch (e) {
        return { attempt, outcome: "unknown", detail: `its result could not be written down (${e.code ?? e.message})` };
      } finally {
        try { closeSync(fd); } catch { /* closed by an earlier call */ }
      }
    };
  };

  // Set the expired hold aside, so that the next request makes a new one. The
  // name is made once for that hold, so two reopens of one hold are one.
  const reopen = () => {
    const { hold, holds, next } = view();
    if (!hold?.expired) throw refused(`issue ${issue} has no expired hold`);
    create(next, `reopen.${holds}`, { reopened_at: now() });
    return file(next, `hold.${holds}`);
  };

  return { view, request, start, reopen };
}
