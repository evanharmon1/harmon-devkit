// lib/gate-ledger.mjs — the full gate attempts of one issue (harmon-devkit#2541).
//
// A history, kept in <dev-flow-v2 root>/gate-attempts/<owner>/<repository>/<number>/, in the root the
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
//   <k>.result.json      how the gate ended, written by that same runner; it
//                        repeats the id of its start
// The count is the highest start number, taken from the names alone, so a file
// that cannot be read still counts: such a start is spent, such a result is
// unknown and such a hold has expired. Any other name refuses every request,
// and nothing here ever lowers the count. See docs/guides/gate-runner.md.
import { closeSync, existsSync, linkSync, mkdirSync, openSync, readdirSync, readFileSync, unlinkSync, writeSync } from "node:fs";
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
// The checkout a gate checks: its branch, its commit, and whether the tree is
// clean. A green attempt is green for one clean commit that did not move.
export const checkout = () => ({
  branch: git("symbolic-ref", "--quiet", "--short", "HEAD"),
  commit: git("rev-parse", "HEAD"),
  clean: git("status", "--porcelain", "--untracked-files=all") === "",
});
const now = () => new Date().toISOString();

// `root`, `issue` (owner/repository#number, lower case), `gate` (the full gate)
// and `budget` come from the run's record. `flock(fd, shared)` is the
// runner's: true when it took the lock.
export function openLedger({ root, issue, gate, budget }, flock) {
  const dir = join(root, "gate-attempts", ...issue.split(/[/#]/));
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
    const temp = join(dir, `.${randomUUID()}.tmp`);
    let fd;
    try {
      mkdirSync(dir, { recursive: true });
      fd = openSync(temp, "wx");
    } catch (e) {
      // A sandbox that may not write the git directory, for one: said in words.
      // Nothing is spent where a hold or a start could not be made; a result
      // that cannot be written belongs to an attempt that is spent.
      throw refused(`${issue}: its attempts cannot be written, because this process may not write in ${dir} (${e.code ?? e.message})${kind === "result" ? "" : "; nothing was spent"}`);
    }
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

  // True while the runner that wrote the start file is alive. A reader asks
  // with a shared lock, so that only the runner's own lock says no, and never
  // another reader's.
  // Only a start file that cannot be opened reads as not running: when the
  // lock cannot be asked, nothing is told, and the request or status is refused.
  const running = (attempt) => {
    let fd;
    try {
      fd = openSync(file(attempt, "start"), "r");
    } catch {
      return false;
    }
    try {
      return !flock(fd, true);
    } catch (e) {
      if (e.stop) throw e;
      throw refused(`${issue}: whether attempt ${attempt} is running could not be told, because its lock could not be asked (${e.message})`);
    } finally {
      closeSync(fd);
    }
  };

  // How a started attempt ended. Green needs all of: the record's full gate,
  // an explicit 0, no stop sent on to the gate, a result that belongs to this
  // start, one clean commit that did not move, and both files in the format
  // this runner writes.
  const outcome = (attempt, written) => {
    const [start, result] = [read(attempt, "start"), read(attempt, "result")];
    const say = (kind, detail) => ({ attempt, outcome: kind, detail, commit: start?.commit ?? null, permission: start?.permission ?? null });
    if (!written) return running(attempt) ? say("running", "the gate is running") : say("unknown", "the gate left no result: its runner died or its session ended");
    if (start === null || result === null) return say("unknown", `the ${start === null ? "start" : "result"} file cannot be read`);
    if (typeof result.signal === "string") return say("red", `signal ${result.signal}`);
    if (Number.isInteger(result.exit) && result.exit !== 0 && result.signal === null) return say("red", `exit ${result.exit}`);
    if (result.exit !== 0 || result.signal !== null) return say("unknown", "the result names no exit status");
    if (start.format !== FORMAT || result.format !== FORMAT) return say("unknown", "the gate ended 0, but its files are in another format than this runner writes");
    if (start.gate !== gate) return say("unknown", `the gate ended 0, but it was ${JSON.stringify(start.gate)} and not the full gate ${gate}`);
    if (result.stopped !== null) return say("unknown", `the gate ended 0 after a stop signal (${String(result.stopped)}) was sent on to it`);
    if (typeof start.id !== "string" || result.start !== start.id) return say("unknown", "the gate ended 0, but the result does not belong to this start");
    const bound = typeof start.commit === "string" && start.commit === result.commit && start.clean === true && result.clean === true;
    return bound ? say("green", `exit 0 on ${start.commit}`) : say("unknown", "the gate ended 0, but not on one clean commit that stayed in place");
  };

  // What the directory says now.
  const view = () => {
    let names = [];
    try {
      names = readdirSync(dir);
    } catch (e) {
      if (e.code !== "ENOENT") throw refused(`the attempts of ${issue} cannot be read (${e.code}): ${dir}`);
    }
    const has = { start: [], result: [], hold: [], reopen: [] }; // [attempt, generation]
    for (const name of names) {
      const found = NAME_RE.exec(name);
      if (found) has[found[2] ?? found[3]].push([Number(found[1]), Number(found[4] ?? 0)]);
      else if (!TEMP_RE.test(name)) throw refused(`${join(dir, name)} is no file of the attempts of ${issue}: nothing is counted or started until a person has looked at it`);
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
    // `spent`: no further attempt may start without the operator's word. The
    // reason always says how the last attempt ended, and names an open hold.
    const spent = budget !== undefined && used >= budget;
    const count = spent ? `the budget is spent (${used} of ${budget}) and ` : "";
    const over = last?.permission == null ? "" : `, an attempt over the budget that was permitted by: ${last.permission}`;
    const ended = last === null ? "" : `the last full gate is ${last.outcome}: ${last.detail}${over}`;
    const open = hold === null || hold.expired ? "" : `; attempt ${next} is asked for, and its hold runs until ${hold.deadline_at}`;
    let [state, reason] = ["available", `attempt ${next}${budget === undefined ? "" : ` of ${budget}`} may start${last === null ? "" : `; ${ended}`}`];
    if (hold?.expired) [state, reason] = ["blocked", `the hold of attempt ${next} expired${hold.deadline_at === null ? ": its file cannot be read" : ` at ${hold.deadline_at}`}${last === null ? "" : `; ${ended}`}`];
    else if (last?.outcome === "running") [state, reason] = ["running", `${count}attempt ${used} is running`];
    else if (spent && last.outcome === "green") [state, reason] = ["spent-green", `${count}the last full gate was green on ${last.commit}${over}`];
    else if (spent) [state, reason] = ["blocked", `${count}${ended}`];
    return { format: FORMAT, issue, directory: dir, attempts: used, budget: budget ?? null, spent, next, last, hold, holds, state, reason: `${reason}${open}` };
  };

  // One process asks once, for the next attempt, and gets the deadline of that
  // attempt's hold: made by the first request for it, with that request's
  // deadline `until` (wall clock, milliseconds), and read by every later one.
  // It never asks for another attempt. `permission` is the operator's word for
  // one more attempt over a spent budget, and for nothing else.
  const request = (until, permission) => {
    const seen = view();
    // One issue has one full gate at a time, whatever budget is left: nothing is spent, and no hold is made.
    if (seen.last?.outcome === "running") throw refused(`${issue}: attempt ${seen.attempts} is running, and one issue has one full gate at a time`);
    if (seen.hold?.expired) throw refused(`${issue}: ${seen.reason}`, 124);
    const misplaced = permission !== undefined && !seen.spent;
    if (misplaced || (seen.spent && permission === undefined)) {
      throw refused(`${issue}: ${seen.reason}${misplaced ? "; --spent-budget-permission gives one more attempt only when the budget is spent" : ""}`);
    }
    const name = `hold.${seen.holds + 1}`;
    if (seen.hold === null) create(seen.next, name, { requested_at: now(), deadline_at: new Date(until).toISOString() });
    // Its own hold, or the one another runner made for this attempt at the same moment.
    const deadline = Date.parse(seen.hold?.deadline_at ?? read(seen.next, name)?.deadline_at ?? "");
    if (Number.isNaN(deadline)) throw refused(`${issue}: the hold of attempt ${seen.next} cannot be read`, 124);
    return { attempt: seen.next, until: deadline };
  };

  // True once a runner has started the attempt.
  const taken = (attempt) => existsSync(file(attempt, "start"));

  // The gate starts and the attempt is spent. `at` is the checkout as the
  // runner read it when it was called, and `tags` what it knows of the run.
  // Returns the function that writes the end down and reads the attempt back
  // as `view` would, or null when another runner took the attempt. `stopped`:
  // the stop signal sent on, or null.
  const start = (attempt, at, tags) => {
    const id = randomUUID();
    const fd = create(attempt, "start", { gate, id, started_at: now(), ...at, ...tags }, true);
    if (fd === null) return null;
    return (exit, signal, stopped) => {
      try {
        const written = create(attempt, "result", { start: id, exit, signal, stopped, finished_at: now(), ...checkout() }) !== null;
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
    if (!hold?.expired) throw refused(`${issue} has no expired hold`);
    create(next, `reopen.${holds}`, { reopened_at: now() });
    return file(next, `hold.${holds}`);
  };

  return { view, request, taken, start, reopen };
}
