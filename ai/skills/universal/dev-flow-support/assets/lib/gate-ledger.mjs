// lib/gate-ledger.mjs — the full gate attempts of one issue (harmon-devkit#2541).
//
// A history, kept in <git-common-dir>/dev-flow-v2/gate-attempts/<issue>/ and
// never read for concurrency: gate-runner.mjs counts running gates from its
// own slots. Every worktree of a clone shares the directory; another clone
// counts for itself. Attempt k leaves up to three files. Each is created
// complete and once (written under another name, then linked to its own) and
// never opened for writing again:
//   <k>.hold.json    the first request for attempt k: the deadline of its wait
//   <k>.start.json   the gate started, so the attempt is spent. The runner that
//                    wrote it keeps a kernel lock on it while the gate runs.
//   <k>.result.json  how the gate ended, written by that same runner
// The count is the highest start number, taken from the names alone, so a file
// that cannot be read still counts: such a start is spent, such a result is
// unknown and such a hold has expired. `reopen` gives an expired hold the name
// <k>.hold.expired-<n>.json. Any other name refuses every request, and nothing
// here ever lowers the count. See docs/guides/gate-runner.md.
import { closeSync, linkSync, mkdirSync, openSync, readdirSync, readFileSync, unlinkSync, writeSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { join } from "node:path";

const FORMAT = 1;
const NAME_RE = /^([1-9]\d{0,5})\.(hold|start|result)\.json$/;
const OTHER_RE = /^(?:[1-9]\d{0,5}\.hold\.expired-[1-9]\d*\.json|\.[0-9a-f-]{36}\.tmp)$/; // a hold set aside, a name of the moment

// An error the runner ends with: its message, and 124 (a deadline passed) or 125.
const refused = (message, status = 125) => Object.assign(new Error(message), { refused: status });
const git = (...args) => {
  const result = spawnSync("git", args, { encoding: "utf8" });
  return result.status === 0 ? result.stdout.trim() : null;
};
// What a green result is green for: the commit, and whether the tree is clean.
const tree = () => ({ commit: git("rev-parse", "HEAD"), clean: git("status", "--porcelain", "--untracked-files=all") === "" });
const now = () => new Date().toISOString();

// `flock(fd)` is the runner's: true when it took the lock, false when another holds it.
export function openLedger(issue, flock) {
  const common = git("rev-parse", "--path-format=absolute", "--git-common-dir");
  if (!common) throw refused(`--issue needs a git checkout: the attempts of issue ${issue} are kept in its git directory`);
  const dir = join(common, "dev-flow-v2", "gate-attempts", issue);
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
      if (e.code === "ENOENT" && e.syscall?.startsWith("spawn")) throw refused("--issue needs flock(1), which is not installed");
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

  // How the last started attempt ended. Green needs an explicit 0, on one clean commit that did not move.
  const outcome = (attempt, written) => {
    const [start, result] = [read(attempt, "start"), read(attempt, "result")];
    const say = (kind, detail) => ({ attempt, outcome: kind, detail, commit: start?.commit ?? null });
    if (!written) return running(attempt) ? say("running", "the gate is running") : say("unknown", "the gate left no result: its runner died or its session ended");
    if (start === null || result === null) return say("unknown", `the ${start === null ? "start" : "result"} file cannot be read`);
    if (result.exit === 0 && result.signal === null) {
      const bound = typeof start.commit === "string" && start.commit === result.commit && start.clean === true && result.clean === true;
      return bound ? say("green", `exit 0 on ${start.commit}`) : say("unknown", "the gate ended 0, but not on one clean commit that stayed in place");
    }
    if (typeof result.signal === "string") return say("red", `signal ${result.signal}`);
    const red = Number.isInteger(result.exit) && result.exit !== 0 && result.signal === null;
    return red ? say("red", `exit ${result.exit}`) : say("unknown", "the result names no exit status");
  };

  // What the directory says now. `budget` is a number or undefined (unbounded).
  const view = (budget) => {
    let names = [];
    try {
      names = readdirSync(dir);
    } catch (e) {
      if (e.code !== "ENOENT") throw refused(`the attempts of issue ${issue} cannot be read (${e.code}): ${dir}`);
    }
    const has = { hold: [], start: [], result: [] };
    for (const name of names) {
      const found = NAME_RE.exec(name);
      if (found) has[found[2]].push(Number(found[1]));
      else if (!OTHER_RE.test(name)) throw refused(`${join(dir, name)} is no file of the attempts of issue ${issue}: nothing is counted or started until a person has looked at it`);
    }
    const used = Math.max(0, ...has.start);
    const next = used + 1;
    const stray = has.result.find((n) => n > used) ?? has.hold.find((n) => n > next);
    if (stray !== undefined) throw refused(`${dir} holds a file of attempt ${stray}, which never started: nothing is counted or started until a person has looked at it`);
    const last = used === 0 ? null : outcome(used, has.result.includes(used));
    let hold = null;
    if (has.hold.includes(next)) {
      const until = Date.parse(read(next, "hold")?.deadline_at ?? "");
      hold = { attempt: next, deadline_at: Number.isNaN(until) ? null : new Date(until).toISOString(), expired: !(Date.now() < until) };
    }
    // `spent`: no further attempt may start. A running gate is neither green nor blocked yet.
    const spent = budget !== undefined && used >= budget;
    const count = spent ? `the budget is spent (${used} of ${budget}) and ` : "";
    let [state, reason] = ["available", `attempt ${next}${budget === undefined ? "" : ` of ${budget}`} may start`];
    if (hold?.expired) [state, reason] = ["blocked", `the hold of attempt ${next} expired${hold.deadline_at === null ? ": its file cannot be read" : ` at ${hold.deadline_at}`}`];
    else if (last?.outcome === "running") [state, reason] = ["running", `${count}attempt ${used} is running`];
    else if (spent && last.outcome === "green") [state, reason] = ["spent-green", `${count}the last full gate was green on ${last.commit}`];
    else if (spent) [state, reason] = ["blocked", `${count}the last full gate is ${last.outcome}: ${last.detail}`];
    return { format: FORMAT, issue, directory: dir, attempts: used, budget: budget ?? null, spent, next, last, hold, state, reason };
  };

  // Before every look: the attempt asked for and the deadline of its hold. The
  // hold is made by the first request, with that request's deadline `until`
  // (wall clock, milliseconds), and read by every later one. `fresh`: this
  // call made it, and its maker may look once whatever the deadline.
  const request = (budget, until) => {
    for (let made = null; ; ) {
      const seen = view(budget);
      const fresh = made === seen.next;
      if ((seen.spent || seen.hold?.expired) && !fresh) throw refused(`issue ${issue}: ${seen.reason}`, seen.hold?.expired ? 124 : 125);
      if (seen.hold !== null) return { attempt: seen.next, until: Date.parse(seen.hold.deadline_at), fresh };
      const hold = { requested_at: now(), deadline_at: new Date(until).toISOString() };
      made = create(seen.next, "hold", hold) === null ? null : seen.next;
    }
  };

  // The gate starts and the attempt is spent. Returns the function that writes
  // its end down (false: it could not), or null when another runner took the attempt.
  const start = (attempt, gate, tags) => {
    const fd = create(attempt, "start", { gate, started_at: now(), ...tree(), ...tags }, true);
    if (fd === null) return null;
    return (exit, signal) => {
      try {
        return create(attempt, "result", { exit, signal, finished_at: now(), ...tree() }) !== null;
      } catch {
        return false;
      } finally {
        try { closeSync(fd); } catch { /* closed by an earlier call */ }
      }
    };
  };

  // Set an expired hold aside, so that the next request starts a new one.
  const reopen = () => {
    const { hold } = view();
    if (!hold?.expired) throw refused(`issue ${issue} has no expired hold`);
    for (let n = 1; ; n += 1) {
      const aside = join(dir, `${hold.attempt}.hold.expired-${n}.json`);
      try {
        linkSync(file(hold.attempt, "hold"), aside);
      } catch (e) {
        if (e.code === "EEXIST") continue;
        throw e;
      }
      unlinkSync(file(hold.attempt, "hold"));
      return aside;
    }
  };

  return { view, request, start, reopen };
}
