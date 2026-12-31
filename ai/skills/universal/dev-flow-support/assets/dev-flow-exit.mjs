#!/usr/bin/env node
// dev-flow-capability: merge-base-absent-v1
// (The marker trusted callers select a governing copy by — dev-flow-support
// SKILL.md, step 0, "First adoption": this engine takes
// --merge-base-policy-absent, treats a missing --policy as the built-in
// fallback, and refuses malformed merge-base arguments before --closure
// delegation. Keep the line exact; bump the suffix only with the rule.)
//
// dev-flow-exit.mjs — deterministic confidence-stage exit computation, and
// the integration stage's exit (`--stage integration`, harmon-devkit#1272:
// see "Integration stage" below — a separate path that reads only the
// integration adjudication record and its integrator passes).
//
// Implements openspec/changes/dev-flow-v2/specs/exit-computation/spec.md and
// specs/dev-flow-v2.md § "Convergence model v0" over a run directory (see
// ai/schemas/README.md "Dev flow v2 exit computation: run directory layout"
// for the exact shape) plus a resolved .devflow.toml policy
// (devflow-policy.mjs).
//
// CLI:
//   node dev-flow-exit.mjs --run <dir> --stage <challenge|review|integration> \
//     --policy <file> [--rigor <level>] \
//     [--merge-base-policy <file> | --merge-base-policy-absent] \
//     [--current-head <sha>] [--history <file> | --repo-root <dir>] \
//     [--heads <file>] [--closure <dir>] [--validator <path>]
//     [--registry <file>] [--merge-base-registry <file>]
//     [--verification-only] [--receipts-partial] [--json]
//
// dev-flow-capability: selection-registry-v1
// The registry judges the finders this run ADDED, by flag or in run.json
// (harmon-devkit#831); under a merge base only --merge-base-registry counts.
// An added finder without one is indeterminate, "finder-selection-unchecked".
// CONFIGURED finders and gate targets stay `devflow-policy.mjs resolve`'s job,
// run once, before a caller ever invokes this script.
//
// --merge-base-policy-absent (harmon-devkit#1345) says the merge base has no
// .devflow.toml at all — a branch that adds it — so the built-in fallback
// governs, exactly as devflow-policy.mjs resolves it; without it, a caller
// whose merge base has no policy could only omit --merge-base-policy and let
// the branch's own policy govern. It cannot be combined with
// --merge-base-policy, and an empty --merge-base-policy is refused rather
// than read as "no merge-base policy" (an unset shell variable is a caller
// bug, never a decision). Each refusal is a usage error, exit 1 — not the
// reader's 2, which this engine reserves for an indeterminate verdict.
//
// Exit codes:
//   0 continue (or verification-only completed without an incomplete round)
//   1 usage/parse error
//   2 indeterminate
//   20 converged
//   21 diverging
//   22 capped with escalation (also an incomplete verification-only round)
//   25 capped with advance (clean final round or disabled stage)
//
// Every verdict that has a complete latest round also carries an additive
// `split_candidate` projection — the concentration/provenance evidence a
// blocker report needs to offer "split the mechanism out" beside "order more
// rounds" and "accept as spent" (specs/dev-flow-v2.md § The split strategy,
// issue #747). It is a diagnostic: no outcome, exit code, or cap depends on
// it, and it needs no policy knob.
//
// The --verification-only projection also carries an additive `rounds`
// array — the machine-readable trajectory a caller reports FROM instead of
// re-deriving round assembly itself via this module's own exported helpers
// (harmon-devkit#1001). The final (non-verification-only) verdict never
// carries this field: it is the projection review/SKILL.md's fenced public
// comment is built from, which must publish only verified/corrected
// provenance and fingerprint values, never a round's raw envelopes
// (integration cycle 2, confirmed — an earlier revision attached it there
// too). One entry per logical
// round assembled for `--stage`, from the FULL (pre-ancestry-filter)
// trajectory, in round order:
//   { round, status, reviewed_head, unresolved_slot, substitutions,
//     has_adjudication, adjudication, passes, blocked_passes, findings }
// `adjudication` is the raw adjudication document for this round, or null.
// `passes`/`blocked_passes` are `{name, envelope}` pairs — `passes` is every
// schema/receipt-valid pass naming this stage+round (not narrowed to
// whichever pass actually won a contested slot); `blocked_passes` is every
// on-disk envelope for this stage+round whose status is "blocked",
// UNFILTERED by receipt-backing (a caller that only trusts a receipted
// attempt restricts this itself — this module has no opinion on that). Each
// `findings[]` entry is `{id, adjudicated_priority, disposition,
// provenance_status, verified_provenance, fingerprint_status,
// verified_fingerprint}`; a finding whose round could not be ancestry-
// retained for this invocation's --current-head/--repo-root carries
// "not-measured" for both statuses and null for both verified values,
// rather than a fabricated verdict. This is purely additive: no predicate,
// exit code, or verdict depends on it, and it changes no existing check.
//
// Every indeterminate result under --json also carries an additive `code`
// field alongside its existing free-text `reason` (harmon-devkit#1001,
// review round 1) — a stable, machine-readable classification a caller can
// switch on instead of string-matching `reason`. Most indeterminate call
// sites leave it `null` (unchanged from before this field existed); the one
// call site that currently sets a value is `"stage-not-active"` (`--stage
// review` requested while the trusted receipt sequence's active stage is
// still "challenge") — an EXPECTED condition for a run genuinely still in
// progress, not evidence of corruption, which a caller may choose to
// recognize and degrade gracefully rather than treat as a fatal error. This
// changes no exit code, verdict, or existing check.
//
// The --verification-only projection also carries an additive
// `resolved_rounds` object — `{challenge, review, integration, remediation,
// min_rounds}`, the round-caps policy THIS invocation actually resolved and
// used (harmon-devkit#1001, integration cycle 5). A caller that separately
// retained a run's own resolved policy at dispatch time can compare the two
// and fail closed on drift instead of silently trusting whichever caps a
// later .devflow.toml edit happens to resolve today. Purely additive: no
// predicate, exit code, or verdict depends on it.
//
// Head ancestry evidence (harmon-devkit#1240). A round is retained only when
// its reviewed head is PROVEN an ancestor-or-equal of --current-head; an
// undecidable head is never retained. Without --heads, `<run>/heads.json` is
// read when present — the location the confidence-stage skill materializes the
// trusted head map to — so a caller that names only the run directory no
// longer loses round N merely because round N's own fixes moved the head round
// N+1 reviewed. A head-map walk that runs off the map (a head with no entry) is
// inconclusive rather than a "no", and falls through to --repo-root when given;
// only an explicit root (`parent: null`) or a cycle is a definitive "no".

import { lstatSync, readFileSync, readdirSync, existsSync, writeFileSync, mkdtempSync, rmSync, realpathSync } from "node:fs";
import { createHash } from "node:crypto";
import path from "node:path";
import os from "node:os";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
// devflow-policy.mjs and lib/toml-lite.mjs are DELIBERATELY NOT imported
// here at module top level, even though they are only ever used inside
// main() below. A static top-level import is hoisted and evaluated before
// ANY of this module's own code runs — including tryDelegateToClosure's
// own --closure check — so if this file is invoked from a branch checkout
// where either sibling has been modified, that branch-controlled top-level
// code would already have run (arbitrary side effects, up to and including
// process.exit() before any output is even produced) before delegation to
// a trusted --closure copy ever got a chance to happen. Post-merge cloud
// review, confirmed real: the existing reader-self-modification-boundary
// fixture only proved a poisoned CONSTANT never leaks into the resolved
// output once execution reaches that point cleanly — it never proved the
// poisoned module's top-level code doesn't run at all. Every use of these
// these modules is confined to main(), after tryDelegateToClosure's own
// early return, and pulled in via dynamic import() there instead — see
// main() below.

const HERE = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_VALIDATOR = path.join(HERE, "validate-result-schemas.mjs");

const EXIT_CODES = { continue: 0, converged: 20, diverging: 21, capped: 22, cappedAdvance: 25, indeterminate: 2 };

function exitCodeForVerdict({ outcome, action }) {
  return outcome === "capped" && action === "advance" ? EXIT_CODES.cappedAdvance : EXIT_CODES[outcome];
}

// Every indeterminate exit previously only ever wrote prose to stderr —
// under --json this left stdout completely EMPTY, unlike every other exit
// path (the success printer below always emits a structured verdict), even
// though the machine contract requires a structured indeterminate outcome
// too and a caller reading only stdout could not distinguish "the run is
// indeterminate" from "nothing happened, check stderr" without also
// capturing stderr and hoping the exit code survived the caller's own
// wrapper. Shepherd-stage cloud finding, confirmed. Centralized here rather
// than duplicated at each of the nine indeterminate call sites in main().
// harmon-devkit#1001 review round 1 (P1), confirmed and fixed: `reason` is
// free text, so a caller (the local-record harvester) had no reliable way to
// distinguish an EXPECTED indeterminate condition — e.g. "--stage review was
// requested but challenge is still active" is not corruption, it is an
// ordinary run genuinely still in progress — from a real one, short of
// fragile string-matching. `code` is optional and additive: most call sites
// pass none (so `code` stays null, exactly as this JSON shape always was for
// them); only the one call site a caller needs to recognize sets one. No
// exit code, verdict, or existing check changes — this is the same
// machine-readable-output-only allowance the `rounds[]` trajectory field
// already used.
function indeterminate(args, reason, code = null) {
  console.error(`dev-flow-exit: indeterminate: ${reason}`);
  if (args && args.json) {
    console.log(JSON.stringify({ outcome: "indeterminate", reason, code, rounds_counted: null, next_round: null }, null, 2));
  }
  return EXIT_CODES.indeterminate;
}

// Seam closed (lane #635, PR #713): result.challenger.schema.json now
// exists, and challenge-stage/review-stage passes are no longer validated
// under one hardcoded kind. "envelope" self-dispatches on each pass's own
// declared `role` (validate-result-schemas.mjs: "runs exactly the same
// payload + receipt checks as invoking the role's own kind name directly"),
// so a challenger-shaped challenge pass and a reviewer-shaped review pass
// each validate against their own schema without dev-flow-exit.mjs having
// to know or assume which role produced a given pass.
const PASS_VALIDATION_KIND = "envelope";

// The two confidence stages, named once, for the cross-stage trajectory rules
// below (the cap-integrity scans and the orphan-adjudication scan) so they
// cannot drift apart. The adjudication COVERAGE scan is deliberately not among
// them — see the note at `missingAdjudication`.
const CONFIDENCE_STAGES = ["challenge", "review"];

class ExitIndeterminate extends Error {}

// ---------------------------------------------------------------------------
// Run directory loading
// ---------------------------------------------------------------------------

function loadJson(file) {
  return JSON.parse(readFileSync(file, "utf8"));
}

// Date.parse is not enough for a bound this file trusts. It accepts far more
// than this schema family's timestamp shape, and — the part that matters —
// it SILENTLY NORMALIZES an impossible calendar date: "2026-02-30T00:00:00Z"
// parses happily as March 2nd, so a malformed started_at would bound every
// pass against an instant a day and a half from the one it names, accepting
// or rejecting passes on a date nobody wrote. Challenge round 2, confirmed.
//
// Same shape and same round-trip test validate-result-schemas.mjs already
// applies to every *_at field (its TIMESTAMP_PARTS / isRealInstant pair): the
// value must match the family's own pattern AND survive a round trip through
// Date back to the identical Y-M-D h:m:s. Duplicated rather than imported
// because that module is spawned as a subprocess here, never linked — the
// two are deliberately not coupled at the module level (see
// PASS_VALIDATION_KIND's own note) — and this is four lines of arithmetic.
// Returns the epoch milliseconds, or null when the value is not a real
// instant in that shape.
const TIMESTAMP_PARTS = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?Z$/;

function realInstant(value) {
  const parts = TIMESTAMP_PARTS.exec(value);
  if (!parts) return null;
  const [, year, month, day, hour, minute, second] = parts;
  const ms = Date.parse(value);
  if (Number.isNaN(ms)) return null;
  const d = new Date(ms);
  const same =
    d.getUTCFullYear() === Number(year) &&
    d.getUTCMonth() + 1 === Number(month) &&
    d.getUTCDate() === Number(day) &&
    d.getUTCHours() === Number(hour) &&
    d.getUTCMinutes() === Number(minute) &&
    d.getUTCSeconds() === Number(second);
  return same ? ms : null;
}

// The stage named by the LAST transition receipt, or null if none exists
// yet. dev-flow-exit.mjs only ever computes challenge or review's exit
// (args.stage is validated to one of those two), so this is used solely to
// refuse computing review's exit while challenge is still active — see
// main()'s use below.
function latestActiveStage(receipts) {
  let active = null;
  for (const r of receipts || []) {
    if (r.kind === "transition") active = r.stage;
  }
  return active;
}

// Whether the trusted receipt sequence records a transition into `stage` at
// ANY point in its history — not merely whether it is the latest one. Used to
// tell a genuine remediation re-entry (stage X ran, then an earlier stage was
// re-entered) from a run that skipped straight past stage X without ever
// entering it; only the former is a legitimate retrospective query.
function hasEnteredStage(receipts, stage) {
  for (const r of receipts || []) {
    if (r.kind === "transition" && r.stage === stage) return true;
  }
  return false;
}

function loadRunDir(dir) {
  const runRecordPath = path.join(dir, "run.json");
  if (!existsSync(runRecordPath)) throw new ExitIndeterminate(`run directory ${dir} has no run.json`);
  const runRecord = loadJson(runRecordPath);
  if (Object.hasOwn(runRecord, "receipts_partial")) {
    throw new ExitIndeterminate("run.json must not contain receipts_partial — only the caller can select partial receipts");
  }
  // `receipts` is read by several callers before validateReceipts ever gets
  // to apply its own Array.isArray guard — latestActiveStage's for...of is
  // the first — so a present-but-non-array value threw a raw TypeError, and
  // under --json that means exit 1 with EMPTY stdout and a stack trace,
  // exactly where the machine contract promises a structured indeterminate
  // body on every exit. Review round 1 (P2), confirmed and reproduced;
  // pre-existing rather than introduced here, but this is the one place that
  // can settle it for every reader at once. Absent stays absent (the array
  // is optional); present-and-wrong is terminal, the same rule the
  // chronology bounds already follow.
  if (runRecord.receipts !== undefined && !Array.isArray(runRecord.receipts)) {
    throw new ExitIndeterminate(
      `run.json's receipts is present but not an array (${JSON.stringify(runRecord.receipts)}) — the trusted receipt sequence cannot be read`,
    );
  }
  if (runRecord.slot_failures !== undefined && !Array.isArray(runRecord.slot_failures)) {
    throw new ExitIndeterminate(
      `run.json's slot_failures is present but not an array (${JSON.stringify(runRecord.slot_failures)}) — cannot tell an exhausted slot from an unrecorded one`,
    );
  }

  // A pass file holding valid JSON that is not an object — `null` is the
  // easy one — would otherwise be dereferenced by every later reader
  // (`p.envelope.payload`, `p.envelope.head`) as a raw TypeError, which
  // under --json means exit 1 with EMPTY stdout instead of the structured
  // indeterminate body the machine contract promises. Guarded once here
  // rather than at each use. Integrate cycle 3 on PR #800 (P2), confirmed.
  const passesDir = path.join(dir, "passes");
  const passes = existsSync(passesDir)
    ? readdirSync(passesDir)
      .filter((f) => f.endsWith(".json"))
      .map((f) => {
        const file = path.join(passesDir, f);
        const bytes = readFileSync(file);
        const envelope = JSON.parse(bytes);
        if (envelope === null || typeof envelope !== "object" || Array.isArray(envelope)) {
          throw new ExitIndeterminate(`pass file "${f}" does not contain a JSON object — it cannot be read as a result envelope`);
        }
        return { name: f.replace(/\.json$/, ""), file, envelope, byteDigest: passDigest(bytes) };
      })
    : [];

  const adjDir = path.join(dir, "adjudications");
  const adjudications = existsSync(adjDir)
    ? readdirSync(adjDir)
      .filter((f) => f.endsWith(".json"))
      .map((f) => ({ name: f.replace(/\.json$/, ""), file: path.join(adjDir, f), doc: loadJson(path.join(adjDir, f)) }))
    : [];

  return { runRecord, passes, adjudications, directory: path.resolve(dir) };
}

// ---------------------------------------------------------------------------
// validate-result-schemas.mjs delegation
// ---------------------------------------------------------------------------

function runValidator(validatorPath, args) {
  const result = spawnSync(process.execPath, [validatorPath, ...args], { encoding: "utf8" });
  return { status: result.status, stdout: result.stdout, stderr: result.stderr };
}

function validatePassSchema(validatorPath, passFile, { runId, initiatedBy, knownIdsFile }) {
  const args = [PASS_VALIDATION_KIND, passFile];
  if (runId) args.push("--run-id", runId, "--initiated-by", initiatedBy);
  if (knownIdsFile) args.push("--known-ids", knownIdsFile);
  const { status, stdout, stderr } = runValidator(validatorPath, args);
  return { ok: status === 0, message: (stdout + stderr).trim() };
}

// passFiles binds the adjudication to the pass(es) it actually adjudicates
// (one per configured finder for its own stage/round) via the validator's
// own --pass cross-check, which proves — among other things — that the
// adjudication's run_id agrees with the (already run-id-verified) pass, so
// a stale adjudication document from a DIFFERENT run cannot supply a
// downgraded priority or disposition for a finding id that happens to
// collide. See ai/schemas/README.md "Adjudication ↔ source pass agreement".
function validateAdjudicationSchema(validatorPath, adjFile, passFiles) {
  const args = ["adjudication", adjFile];
  for (const p of passFiles) args.push("--pass", p);
  const { status, stdout, stderr } = runValidator(validatorPath, args);
  return { ok: status === 0, message: (stdout + stderr).trim() };
}

// ---------------------------------------------------------------------------
// Receipt validation: run binding, chronology, finding-id uniqueness
// ---------------------------------------------------------------------------

// Run-span edges shared with checkStageTransitionsOrder in the schema
// validator. Escalation is an outcome. Full-run history and policy-dependent
// skips are checked separately by the readers that have that context.
const ALLOWED_EDGES = {
  kickoff: new Set(["claim"]),
  claim: new Set(["explore", "plan", "implement"]),
  explore: new Set(["plan"]),
  plan: new Set(["implement"]),
  implement: new Set(["verify", "integration"]),
  verify: new Set(["challenge", "review", "security"]),
  challenge: new Set(["implement", "review", "security"]),
  review: new Set(["implement", "security"]),
  security: new Set(["integration", "implement"]),
  integration: new Set(["implement"]),
};

function isRunStage(stage) {
  return typeof stage === "string" && Object.hasOwn(ALLOWED_EDGES, stage);
}

function isAllowedStageEdge(from, to) {
  return isRunStage(from) && ALLOWED_EDGES[from].has(to);
}

// Retro's comment projection can omit stages between different round
// stages. A mid-run start alone does not imply gaps between receipts.
function receiptTransitions(runRecord, receiptsPartial = false) {
  const receipts = Array.isArray(runRecord.receipts) ? runRecord.receipts : [];
  const transitions = [];
  for (const [seq, receipt] of receipts.entries()) {
    if (receipt?.kind !== "transition") continue;
    if (!isRunStage(receipt.stage)) throw new ExitIndeterminate(`run.json transition at seq ${seq} names unknown stage ${JSON.stringify(receipt.stage)}`);
    const previous = transitions.at(-1);
    if (previous && (!receiptsPartial || previous.stage === receipt.stage) && !isAllowedStageEdge(previous.stage, receipt.stage)) {
      throw new ExitIndeterminate(
        `run.json receipts contain illegal transition ${JSON.stringify(previous.stage)} -> ${JSON.stringify(receipt.stage)} (seq ${previous.seq}, ${seq})`,
      );
    }
    transitions.push({ ...receipt, seq });
  }
  return transitions;
}

function passDigest(bytes) {
  return "sha256:" + createHash("sha256").update(bytes).digest("hex");
}

function validatePassDigests(receipts, passes) {
  const byName = new Map(passes.map(pass => [pass.name, pass]));
  for (const receipt of receipts) {
    if (receipt?.kind !== "pass" || receipt.digest === undefined) continue;
    const pass = byName.get(receipt.file);
    if (!pass) throw new ExitIndeterminate(`receipt without evidence for pass "${receipt.file}"`);
    // loadRunDir hashes the same bytes it parses. Finder history supplies
    // a frozen file and may annotate its in-memory envelope for chronology.
    const actual = pass.byteDigest ?? passDigest(readFileSync(pass.file));
    if (actual !== receipt.digest) throw new ExitIndeterminate(`pass digest mismatch for "${pass.name}"`);
  }
}

function validateReceipts(runRecord, passes, { validatorPath, tmpDir, receiptsPartial = false }) {
  // A run record with no trusted identity of its own cannot bind anything
  // to it — every pass's run/initiated_by check below would otherwise
  // silently short-circuit to "nothing to compare against, so accept",
  // which is exactly the untrusted-identity gap this check exists to close.
  if (typeof runRecord.run_id !== "string" || !runRecord.run_id) {
    throw new ExitIndeterminate("run.json has no run_id — cannot bind any pass to an active run identity");
  }
  if (typeof runRecord.initiated_by !== "string" || !runRecord.initiated_by) {
    throw new ExitIndeterminate("run.json has no initiated_by — cannot bind any pass to an active run identity");
  }
  const diagnostics = [];
  const receipts = Array.isArray(runRecord.receipts) ? runRecord.receipts : [];
  const transitionsInOrder = receiptTransitions(runRecord, receiptsPartial);
  validatePassDigests(receipts, passes);
  const passSeqByName = new Map();
  receipts.forEach((r, idx) => {
    if (r.kind !== "pass") return;
    // A repeated pass filename silently overwrote its earlier sequence
    // number here (challenge round 3, confirmed): if the duplicate receipt
    // sits after a later transition back into the pass's claimed stage,
    // activeStageBefore(seq) below would use the LATER position and accept
    // a pass that actually arrived under a different active stage,
    // defeating the chronology boundary. A receipt filename must be unique;
    // a duplicate makes the whole trajectory untrustworthy rather than
    // relocating the pass.
    if (passSeqByName.has(r.file)) {
      throw new ExitIndeterminate(`run.json receipts contain more than one "pass" entry for file "${r.file}" (seq ${passSeqByName.get(r.file)}, ${idx})`);
    }
    passSeqByName.set(r.file, idx);
  });
  // A receipt names a pass whose JSON artifact is absent from passes/ —
  // deleted, never written, or simply stale. Everything below this point
  // iterates only files actually DISCOVERED under passes/ (`passes`, the
  // parameter), so a receipt-only entry with no backing file was
  // previously invisible in that direction — shepherd-stage cloud finding,
  // confirmed: deleting a pass while its receipt survives let the trusted
  // sequence still claim the slot was filled, silently authorizing
  // redispatch (continue/no_rounds_yet) despite the receipt saying
  // otherwise. The opposite direction (a pass with no receipt entry) was
  // already caught below at "no receipt entry for this pass in run.receipts".
  const passNamesOnDisk = new Set(passes.map((p) => p.name));
  for (const [name, seq] of passSeqByName) {
    if (!passNamesOnDisk.has(name)) {
      throw new ExitIndeterminate(`run.json receipts name pass "${name}" (seq ${seq}) but no matching file exists under passes/ — receipt without evidence`);
    }
  }

  function activeStageBefore(seq) {
    let active = null;
    for (const t of transitionsInOrder) {
      if (t.seq >= seq) break;
      active = t.stage;
    }
    return active;
  }

  // The transition receipt that was active when a pass arrived — same walk
  // as activeStageBefore, but returning the whole entry so the chronology
  // bound below can read its optional `entered_at`.
  function activeTransitionBefore(seq) {
    let active = null;
    for (const t of transitionsInOrder) {
      if (t.seq >= seq) break;
      active = t;
    }
    return active;
  }

  // harmon-devkit#685: "source passes' produced_at fall between run start
  // and promotion and not before their stage entry". Ordering itself is
  // never taken from a timestamp — that is the trusted receipt sequence's
  // job (specs/dev-flow-v2.md: producer-supplied produced_at "SHALL be
  // only a bounded sanity check ... never an ordering ... boundary"), and
  // the receipt-order checks above are unchanged. This is exactly that
  // bounded sanity check: a pass claiming to have been produced before the
  // run existed, after it was promoted, or before the stage it names was
  // even entered, is evidence from outside the run's own span however
  // well-formed it is otherwise.
  //
  // Every bound is OPTIONAL and checked only when the run directory
  // actually supplies it: `run.json`'s own `started_at` and
  // `promotion.promoted_at`, and a transition receipt's own `entered_at`.
  // The run directory is a documented SUBSET of the full run record
  // (ai/schemas/README.md "Run directory layout") — a caller that carries
  // those fields gets them enforced; one that does not is unchanged, so
  // this can never turn a legitimate trajectory that simply omits them
  // into a failure.
  // A bound that is PRESENT but unparseable fails the whole trajectory
  // rather than silently disabling itself: "the field is absent" and "the
  // field is there but nonsense" must not reach the same outcome, or a
  // typo'd started_at would waive exactly the check it was written to
  // request. (Absent stays absent — see the OPTIONAL note above.)
  // Only `undefined` (and, for `promotion`, `null` — the schema's own "not
  // promoted yet") means ABSENT. Every other present value is checked:
  // a number, an object, or a null where a timestamp belongs is malformed
  // producer data, and the run directory is not schema-validated here, so
  // treating it as absent would silently disable exactly the bound it was
  // written to request. Challenge round 1, confirmed — the earlier
  // `typeof value !== "string" -> return null` did precisely that.
  function boundOrThrow(value, label) {
    if (value === undefined) return null;
    if (typeof value !== "string") {
      throw new ExitIndeterminate(`run.json's ${label} is present but not a string (${JSON.stringify(value)}) — cannot bound any pass against it`);
    }
    const parsed = realInstant(value);
    if (parsed === null) {
      throw new ExitIndeterminate(`run.json's ${label} "${value}" is not a real instant in this schema family's timestamp shape — cannot bound any pass against it`);
    }
    return parsed;
  }
  const runStartedAt = boundOrThrow(runRecord.started_at, "started_at");
  let runPromotedAt = null;
  if (runRecord.promotion !== undefined && runRecord.promotion !== null) {
    if (typeof runRecord.promotion !== "object" || Array.isArray(runRecord.promotion)) {
      throw new ExitIndeterminate(`run.json's promotion is present but not an object (${JSON.stringify(runRecord.promotion)}) — cannot bound any pass against it`);
    }
    // A promotion entry that exists at all owes a promoted_at
    // (run.schema.json requires it), so `undefined` here is malformed too,
    // not the absent case boundOrThrow's own `undefined` branch covers.
    if (runRecord.promotion.promoted_at === undefined) {
      throw new ExitIndeterminate("run.json's promotion has no promoted_at — cannot bound any pass against it");
    }
    runPromotedAt = boundOrThrow(runRecord.promotion.promoted_at, "promotion.promoted_at");
  }

  function chronologyViolation(producedAt, seq) {
    // The envelope's own produced_at shape is result.envelope.schema.json's
    // job — validatePassSchema below rejects a malformed one on its own
    // terms, with its own message, so this bound has nothing to add.
    if (typeof producedAt !== "string") return null;
    const t = Date.parse(producedAt);
    if (Number.isNaN(t)) return null;
    if (runStartedAt !== null && t < runStartedAt) {
      return `produced_at "${producedAt}" is before the run's own started_at "${runRecord.started_at}"`;
    }
    if (runPromotedAt !== null && t > runPromotedAt) {
      return `produced_at "${producedAt}" is after the run's promotion.promoted_at "${runRecord.promotion.promoted_at}"`;
    }
    const entry = activeTransitionBefore(seq);
    if (entry) {
      // Straight to boundOrThrow, with no typeof guard of its own: a guard
      // here would reintroduce, for this third bound, exactly the
      // present-but-malformed-reads-as-absent hole challenge round 1 found
      // in the other two.
      const enteredAt = boundOrThrow(entry.entered_at, `receipts[${entry.seq}].entered_at`);
      if (enteredAt !== null && t < enteredAt) {
        return `produced_at "${producedAt}" is before its own stage "${entry.stage}" was entered at "${entry.entered_at}"`;
      }
    }
    return null;
  }

  const decorated = [];
  const seenIds = new Set();
  const knownIdsFile = tmpDir ? path.join(tmpDir, "known-ids.json") : null;

  // Process in trusted receipt order (passes without a receipt entry sort
  // last, in file-listing order, and are flagged).
  const ordered = [...passes].sort((a, b) => {
    const sa = passSeqByName.has(a.name) ? passSeqByName.get(a.name) : Infinity;
    const sb = passSeqByName.has(b.name) ? passSeqByName.get(b.name) : Infinity;
    return sa - sb;
  });

  for (const pass of ordered) {
    const env = pass.envelope;
    const payload = env.payload || {};
    const seq = passSeqByName.has(pass.name) ? passSeqByName.get(pass.name) : null;

    if (seq === null) {
      diagnostics.push({ pass: pass.name, level: "reject", reason: "no receipt entry for this pass in run.receipts" });
      continue;
    }
    // result.schema.json's own status enum ("completed"|"blocked") documents
    // blocked as "the role could not [produce its full payload] (e.g. ... a
    // finder that failed and will be retried once)" — schema-valid is not
    // the same as semantically complete. Shepherd-stage cloud finding
    // (round 4), confirmed: nothing here checked env.status at all, so a
    // blocked envelope entered validPasses/logical-round assembly exactly
    // like a genuine completed contribution — in the retry/fallback path,
    // retaining a blocked primary alongside a successful fallback creates
    // two claims for one slot; if the chain instead exhausts, the blocked
    // result can suppress the terminal capped/finder_unavailable outcome
    // that should fire. Confidence-stage assembly only ever wants completed
    // envelopes; a blocked one is evidence the retry/fallback path must
    // continue, not itself a claim on a slot.
    if (env.status !== "completed") {
      diagnostics.push({ pass: pass.name, level: "reject", reason: `envelope status is "${env.status}", not "completed" — a blocked result is not a completed slot claim` });
      continue;
    }
    if (runRecord.run_id && env.run && env.run.run_id !== runRecord.run_id) {
      diagnostics.push({ pass: pass.name, level: "reject", reason: `run_id "${env.run.run_id}" does not match the active run "${runRecord.run_id}"` });
      continue;
    }
    if (runRecord.initiated_by && env.run && env.run.initiated_by !== runRecord.initiated_by) {
      diagnostics.push({ pass: pass.name, level: "reject", reason: `initiated_by "${env.run.initiated_by}" does not match the active run "${runRecord.initiated_by}"` });
      continue;
    }
    // The pass's own stage must be whichever stage was ACTIVE immediately
    // before it arrived — not merely "entered at some earlier point" — so a
    // stale pass received after the run has already moved on to a later
    // stage is rejected rather than silently counted (exit-computation spec
    // "Results are validated before interpretation": "a pass from an
    // earlier stage SHALL NOT count in a later stage even when both name
    // the same head").
    const active = activeStageBefore(seq);
    if (active !== payload.stage) {
      diagnostics.push({
        pass: pass.name,
        level: "reject",
        reason: `stage "${payload.stage}" was not the active stage when this pass arrived (seq ${seq}; active stage was ${active ? `"${active}"` : "none"})`,
      });
      continue;
    }

    const chronology = chronologyViolation(env.produced_at, seq);
    if (chronology) {
      diagnostics.push({ pass: pass.name, level: "reject", reason: `${chronology} — evidence from outside this run's own span` });
      continue;
    }

    if (knownIdsFile) {
      writeFileSync(knownIdsFile, JSON.stringify([...seenIds]));
    }
    const { ok, message } = validatePassSchema(validatorPath, pass.file, {
      runId: runRecord.run_id,
      initiatedBy: runRecord.initiated_by,
      knownIdsFile,
    });
    if (!ok) {
      diagnostics.push({ pass: pass.name, level: "reject", reason: `schema/receipt validation failed: ${message}` });
      continue;
    }

    // A duplicate rejects the WHOLE pass, not just the colliding finding —
    // "receipt validation rejects the result and it contributes no pass or
    // finding" (specs/dev-flow-v2.md § Results). The schema validator's
    // --known-ids check above already catches this in practice (its
    // rejection reason differs and is what fixtures assert on); this loop
    // is defense in depth, never the only thing standing between a
    // duplicate id and being trusted.
    const duplicateIds = (payload.findings || []).filter((f) => seenIds.has(f.id)).map((f) => f.id);
    if (duplicateIds.length > 0) {
      diagnostics.push({
        pass: pass.name,
        level: "reject",
        reason: `duplicate finding id(s) already seen in this run: ${duplicateIds.join(", ")}`,
      });
      continue;
    }
    for (const f of payload.findings || []) seenIds.add(f.id);

    decorated.push({ ...pass, payload, receiptSeq: seq });
  }

  return { validPasses: decorated, diagnostics };
}

// ---------------------------------------------------------------------------
// Logical round assembly
// ---------------------------------------------------------------------------

// Input is one round's accepted, finder-tagged findings. Ignore only outer
// whitespace and a leading severity badge. Case and internal whitespace can
// change code or quoted inputs even at the same location.
// Pair repeated occurrences by ordinal within each finder so no two findings
// of the same pass can be collapsed into one decision.
export function confidenceFindingGroups(findings) {
  const buckets = new Map();
  const groups = [];
  for (const { id, finder, priority, path, line, evidence } of findings) {
    const substance = evidence.trim().replace(/^(?:P[0-3]|\[P[0-3]\]):?\s+/, "");
    const key = substance ? JSON.stringify([path, line, substance]) : id;
    if (!buckets.has(key)) buckets.set(key, []);
    const bucket = buckets.get(key);
    let group = bucket.find((sources) => !sources.some((source) => source.finder === finder));
    if (!group) {
      group = [];
      bucket.push(group);
      groups.push(group);
    }
    group.push({ finding_id: id, finder, reviewer_priority: priority });
  }
  return groups.map((sources) => {
    // Keep the strongest reported priority on the representative. Otherwise
    // a downgrade could evade the ordinary override-reason check.
    const { finding_id, reviewer_priority } = representativeSource(sources);
    return { finding_id, reviewer_priority, ...(sources.length > 1 ? { sources } : {}) };
  });
}

export function representativeSource(sources) {
  return sources.reduce((best, next) =>
    next.reviewer_priority < best.reviewer_priority ||
    (next.reviewer_priority === best.reviewer_priority && next.finding_id < best.finding_id) ? next : best);
}

// An existing single-source entry is already its own (only) source.
export function adjudicationSources(entry) {
  return entry.sources ?? [entry];
}

// Retained rounds predating grouping have one plain entry per finding.
// A single explained separation also opts the whole round into validation.
export function hasExplicitGrouping(entries) {
  return entries.some((entry) => entry.sources || entry.match_reason !== undefined);
}

// Each decision uses its suggested membership or explains the difference.
// Two attack scenarios can cite the same statement for distinct defects.
export function mismatchedGroup(entries, findings) {
  const reports = new Map(Array.from(findings, (finding) => [finding.id, finding]));
  const suggested = new Map();
  for (const group of confidenceFindingGroups(reports.values())) {
    const ids = new Set(adjudicationSources(group).map((source) => source.finding_id));
    for (const id of ids) suggested.set(id, ids);
  }
  const covered = new Set();
  for (const entry of entries) {
    const sources = adjudicationSources(entry);
    const members = [];
    for (const { finding_id, finder } of sources) {
      const report = reports.get(finding_id);
      if (!report || covered.has(finding_id) || (entry.sources && report.finder !== finder)) return entry;
      covered.add(finding_id);
      members.push(report);
    }
    // The strongest source of the suggestion might now belong to a
    // different decision. Derive the representative from the actual passes.
    const best = representativeSource(members.map((f) => ({ finding_id: f.id, reviewer_priority: f.priority })));
    if (best.finding_id !== entry.finding_id || best.reviewer_priority !== entry.reviewer_priority) return entry;
    const expected = suggested.get(entry.finding_id);
    const changed = members.length !== expected.size || members.some((f) => !expected.has(f.id));
    if ((changed || entry.match_reason !== undefined) &&
        (typeof entry.match_reason !== "string" || !entry.match_reason.trim())) return entry;
    if (changed && members.length > 1) {
      // Pass schemas require a positive line number or explicit null.
      // Two file-level reports share a location only on the same path.
      const anchor = members[0];
      if (new Set(members.map((f) => f.finder)).size !== members.length ||
          members.some((f) => f.path !== anchor.path || f.line !== anchor.line)) return entry;
    }
  }
  for (const id of reports.keys()) if (!covered.has(id)) return { finding_id: id };
}

// The policy reader owns eligibility and family ordering. In v3 the stage's
// configured list is a preference list, and only the selected primaries are
// slots. A legacy stage has no selection count and always requires every slot.
export function confidenceFinderPlan(resolution, stage) {
  if (!CONFIDENCE_STAGES.includes(stage)) throw new ExitIndeterminate(`invalid confidence stage ${stage}`);
  const configured = resolution.stages?.[stage];
  if (resolution.policy_schema_version !== 3) return configured;
  const breadth = resolution.run?.breadth;
  const finders = breadth?.[`${stage}_selected`]?.value;
  const requested = breadth?.[`${stage}_finders`]?.value;
  const mode = breadth?.on_shortfall?.value;
  if (!Number.isSafeInteger(requested) || requested < 1 || !["disclose", "refuse"].includes(mode) ||
      !Array.isArray(finders) || finders.length > requested || new Set(finders).size !== finders.length ||
      finders.some((id) => typeof id !== "string" || !id.trim())) {
    throw new ExitIndeterminate(`missing or invalid resolved ${stage} finder breadth`);
  }
  if (!finders.length) throw new ExitIndeterminate(`finder_unavailable: no usable ${stage} finder`);
  if (finders.length < requested) {
    const disclosed = resolution.exceptions?.some((entry) => entry.code === "finder-shortfall" && entry.stage === stage &&
      entry.requested === requested && JSON.stringify(entry.selected) === JSON.stringify(finders));
    if (mode !== "disclose" || !disclosed) throw new ExitIndeterminate(`undisclosed or refused ${stage} finder shortfall`);
  }
  return { finders, finder_fallbacks: configured?.finder_fallbacks ?? [], requested, on_shortfall: mode };
}

function assembleLogicalRounds(stage, validPasses, adjudications, resolvedStage, runRecord, { allPasses = validPasses } = {}) {
  // The pass -> adjudication direction is checked after assembly. This is
  // adjudication -> pass: an adjudication for a round that was never
  // dispatched is malformed trajectory evidence, not a document to ignore.
  // Measure against every retained pass, including ones receipt validation
  // rejected, because those still prove the round was dispatched.
  const dispatchedRounds = new Set();
  for (const pass of allPasses) {
    const payload = pass.envelope ? pass.envelope.payload : pass.payload;
    if (payload && typeof payload.stage === "string" && typeof payload.round === "number") {
      dispatchedRounds.add(`${payload.stage}:${payload.round}`);
    }
  }
  for (const slotFailure of Array.isArray(runRecord.slot_failures) ? runRecord.slot_failures : []) {
    if (typeof slotFailure.stage === "string" && typeof slotFailure.round === "number") {
      dispatchedRounds.add(`${slotFailure.stage}:${slotFailure.round}`);
    }
  }
  // Integration adjudications are exempt: an integration round's findings are
  // PR review comments, so it never has a pass or slot_failures record here by
  // design, and this confidence-stage computation never joins them to a round
  // (adjByRound below is filtered to `stage`). Treating them as orphans made
  // every completed run — one that reached integration — unverifiable for
  // challenge and review alike (harmon-devkit#1240). Confidence-stage orphans
  // are still refused.
  const orphanAdjudication = adjudications.find(
    (entry) => entry.doc.stage !== "integration" && !dispatchedRounds.has(`${entry.doc.stage}:${entry.doc.round}`),
  );
  if (orphanAdjudication) {
    throw new ExitIndeterminate(
      `adjudication document "${orphanAdjudication.name}" names ${orphanAdjudication.doc.stage} round ${orphanAdjudication.doc.round}, but no pass or slot_failures record in this run ever named that round — an adjudication with no source pass is an error, not something to ignore`,
    );
  }

  const stagePasses = validPasses.filter((p) => p.payload.stage === stage);
  // Two individually-valid adjudication files naming the same (stage, round)
  // may assign conflicting adjudicated priorities — silently keeping
  // whichever readdirSync happened to list last let filesystem order decide
  // whether a P1 gates the stage (challenge round 3, confirmed). Reject the
  // ambiguity outright rather than picking one.
  const adjByRound = new Map();
  const adjFileByRound = new Map();
  for (const a of adjudications) {
    if (a.doc.stage !== stage) continue;
    const prior = adjFileByRound.get(a.doc.round);
    if (prior) {
      throw new ExitIndeterminate(
        `two adjudication documents both name stage "${stage}" round ${a.doc.round}: "${prior}" and "${a.file}" — ambiguous, cannot trust either`,
      );
    }
    adjByRound.set(a.doc.round, a.doc);
    adjFileByRound.set(a.doc.round, a.file);
  }
  const slotFailures = Array.isArray(runRecord.slot_failures)
    ? runRecord.slot_failures.filter((s) => s.stage === stage)
    : [];

  const roundNumbers = new Set(stagePasses.map((p) => p.payload.round));
  for (const sf of slotFailures) roundNumbers.add(sf.round);
  const sorted = [...roundNumbers].sort((a, b) => a - b);

  // An empty resolvedStage.finders[] means no [stage.*] configuration
  // authority is available at all (the built-in default a merge-base
  // historical decode uses — devflow-policy.mjs, [stage.*] has no
  // legacy/v1 equivalent) rather than "this stage legitimately configures
  // zero primary finders." Falling back to trivial per-round completeness
  // in that case would silently mark every round complete regardless of
  // what actually ran, so instead the expected slot set is derived from
  // internal consistency: whichever slots the run's own passes actually
  // used, unioned across every round of this stage.
  let primarySlots = resolvedStage.finders;
  if (primarySlots.length === 0) {
    // Post-merge cloud review, confirmed: this observed-slot fallback only
    // ever looked at stagePasses, so a slot that was exhausted with ONLY a
    // slot_failures record and never produced any pass at all (blocked or
    // complete) was invisible to the derived slot set — a round missing
    // that slot entirely then had nothing to check it against and read as
    // trivially complete (continue/no_rounds_yet) instead of the terminal
    // capped/finder_unavailable its own recorded failure demands. Union in
    // slotFailures' own slot names alongside stagePasses'.
    const observed = new Set();
    for (const p of stagePasses) observed.add(p.payload.slot || p.payload.finder);
    for (const sf of slotFailures) observed.add(sf.slot);
    primarySlots = [...observed];
  }
  const rounds = [];

  for (const roundNumber of sorted) {
    const passesThisRound = stagePasses.filter((p) => p.payload.round === roundNumber);
    // A pass's claimed slot/substitutes_for is producer-asserted data, not
    // an authority — validate every invariant the spec requires before a
    // pass is allowed to fill a slot at all: a primary pass has finder ==
    // slot and no substitutes_for; a fallback pass's substitutes_for must
    // equal the slot it claims; the claimed slot must be one this stage
    // actually configures; at most one pass may claim a given slot per
    // round; and one finder cannot fill two slots in the same round.
    // Anything that fails these is dropped from bySlot (never silently
    // overwritten or trusted), which naturally falls through to
    // finder_unavailable/breadth_exhausted handling below exactly as if no
    // pass had arrived for that slot.
    // Pass 1: group every STRUCTURALLY valid claim by the slot it names
    // (finder == slot for a primary, substitutes_for == slot and
    // finder != slot for a fallback, and the slot must actually be
    // configured). A slot with more than one valid claim is exactly as
    // untrusted as one with zero — resolving the conflict by picking
    // whichever pass happened to be enumerated first would let a
    // duplicate claim silently win, so BOTH are dropped in pass 2 below.
    const validClaimsBySlot = new Map();
    for (const p of passesThisRound) {
      const slot = p.payload.slot || p.payload.finder;
      const finder = p.payload.finder;
      const isPrimaryClaim = !p.payload.substitutes_for;
      const validPrimary = isPrimaryClaim && finder === slot;
      // A fallback claim's finder must be one this slot's OWN configured
      // finder_fallbacks chain actually names — review round 2, confirmed:
      // checking only substitutes_for === slot && finder !== slot let any
      // arbitrary, unauthorized finder fill a slot by merely claiming to
      // substitute for it, bypassing the configured fallback chain entirely
      // (exit-computation spec: only "the configured finder_fallbacks chain
      // for that slot" may fill it after the primary's retry).
      const validFallback =
        !isPrimaryClaim && p.payload.substitutes_for === slot && finder !== slot && resolvedStage.finder_fallbacks.includes(finder);
      if (!primarySlots.includes(slot) || !(validPrimary || validFallback)) continue;
      const list = validClaimsBySlot.get(slot) || [];
      list.push(p);
      validClaimsBySlot.set(slot, list);
    }
    // Pass 2: a slot is filled only by a claim that is the SOLE valid claim
    // for that slot AND whose finder is not already filling another slot
    // this round (spec: "an actor already serving as a primary or
    // substitute in the round cannot satisfy a second slot"). Iterated in
    // primarySlots' own (configuration) order so a finder-reuse conflict
    // resolves deterministically rather than depending on pass enumeration
    // order.
    const bySlot = new Map();
    const claimedByFinder = new Set();
    for (const slot of primarySlots) {
      const claims = validClaimsBySlot.get(slot) || [];
      if (claims.length !== 1) continue; // zero or duplicate claims: slot unresolved either way
      const p = claims[0];
      if (claimedByFinder.has(p.payload.finder)) continue;
      bySlot.set(slot, p);
      claimedByFinder.add(p.payload.finder);
    }

    if (resolvedStage.requested) {
      const failures = slotFailures.filter((failure) => failure.round === roundNumber);
      if (failures.some((failure) => !primarySlots.includes(failure.slot))) {
        throw new ExitIndeterminate(`${stage} round ${roundNumber} reports a failure outside the resolved finder slots`);
      }
      // A failure used to waive a receipt must be bound to this head. A
      // legacy failure without a head can still stop a round, never pass it.
      const firstHead = bySlot.values().next().value?.envelope.head ?? failures[0]?.head;
      if (failures.some((failure) => failure.head !== firstHead || (bySlot.size && !failure.head))) {
        throw new ExitIndeterminate(`${stage} round ${roundNumber} slot failure names a different head or omits it`);
      }
    }
    const substitutions = [];
    const unavailable = [];
    let unresolvedSlot = null;
    let unresolvedReason = null;
    for (const slot of primarySlots) {
      if (bySlot.has(slot)) {
        const p = bySlot.get(slot);
        // An accepted pass AND a slot_failures record for the SAME
        // (round, slot) directly contradict each other — one says the
        // slot was filled, the other says the finder was unavailable/
        // exhausted for it — even when their heads agree, unlike the
        // reviewedHead-disagreement check below which only fires across
        // DIFFERENT slots. Shepherd-stage cloud finding, confirmed: this
        // branch previously never consulted slotFailures at all once a
        // slot had a valid claim, silently letting the failure record
        // disappear rather than flagging the trajectory as
        // internally inconsistent.
        const contradiction = slotFailures.find((s) => s.round === roundNumber && s.slot === slot);
        if (contradiction) {
          throw new ExitIndeterminate(
            `round ${roundNumber} of stage "${stage}" has both an accepted pass and a slot_failures record for slot "${slot}" — these directly contradict each other`,
          );
        }
        if (p.payload.substitutes_for) {
          substitutions.push({ slot, ran: p.payload.finder, round: roundNumber });
        }
        continue;
      }
      const failure = slotFailures.find((s) => s.round === roundNumber && s.slot === slot);
      if (failure) {
        if (resolvedStage.on_shortfall === "disclose" && failure.reason === "finder_unavailable" && bySlot.size > 0) {
          unavailable.push(slot);
          continue;
        }
        unresolvedSlot ??= slot;
        unresolvedReason ??= failure.reason === "breadth_exhausted" ? "breadth_exhausted" : "finder_unavailable";
        if (!resolvedStage.requested) break;
        continue;
      }
      // No accepted pass AND no matching slot_failures record for this
      // slot — shepherd-stage cloud finding (round 3), confirmed:
      // synthesizing finder_unavailable here has no actual evidence of
      // exhaustion behind it; it is equally consistent with "still
      // pending" (another finder in this round has not reported back
      // either) or "a pass was rejected but no failure record was ever
      // written." Neither is a confirmed terminal outcome, so this round
      // cannot be safely assembled at all rather than confidently
      // escalated on synthesized evidence.
      throw new ExitIndeterminate(
        `round ${roundNumber} of stage "${stage}" has no accepted pass and no slot_failures record for slot "${slot}" — cannot determine whether it is still pending or genuinely exhausted`,
      );
    }

    // Evidence (reviewedHead, findings) is drawn ONLY from the ACCEPTED
    // (bySlot) passes — a pass a slot claim rejected above (invalid slot,
    // duplicate claim, reused finder) contributes no pass or finding, per
    // "receipt validation rejects the result and it contributes no pass or
    // finding" (specs/dev-flow-v2.md § Results). Using passesThisRound
    // (every pass that merely NAMED this round, regardless of whether its
    // slot claim survived) here would let a rejected pass still inject
    // findings or invalidate an otherwise-clean shared head.
    const acceptedPasses = [...bySlot.values()];
    if (resolvedStage.requested && passesThisRound.length !== acceptedPasses.length) {
      throw new ExitIndeterminate(`${stage} round ${roundNumber} contains a pass outside the resolved finder slots or a duplicate claim`);
    }
    const reviewedHeads = new Set(acceptedPasses.map((p) => p.envelope.head));
    // Every primary slot filled but the accepted passes disagree on which
    // head they reviewed is an internally-inconsistent trajectory, not an
    // ordinary unresolved slot — review round 1, confirmed: this previously
    // still marked the round "complete" with reviewedHead null, letting it
    // silently spend the numeric cap (maxRoundNumber counts every round
    // number regardless of ancestry/retention) rather than being refused
    // outright as untrustworthy, matching every other internal-consistency
    // violation in this file (duplicate transitions, duplicate receipts,
    // duplicate adjudications).
    if (!unresolvedSlot && reviewedHeads.size > 1) {
      throw new ExitIndeterminate(
        `round ${roundNumber} of stage "${stage}" has every primary slot filled but its accepted passes disagree on reviewed_head (${[...reviewedHeads].join(", ")}) — trajectory inconsistent with itself`,
      );
    }
    let reviewedHead = reviewedHeads.size === 1 ? [...reviewedHeads][0] : null;
    if (!reviewedHead && unresolvedSlot) {
      const failure = slotFailures.find((s) => s.round === roundNumber && s.slot === unresolvedSlot);
      if (failure && failure.head) reviewedHead = failure.head;
    }

    const adjudication = adjByRound.get(roundNumber) || null;
    const decisions = new Map();
    for (const entry of adjudication?.adjudications ?? []) {
      for (const source of adjudicationSources(entry)) decisions.set(source.finding_id, entry);
    }
    const findings = [];
    for (const p of acceptedPasses) {
      for (const f of p.payload.findings || []) {
        const entry = decisions.get(f.id);
        findings.push({
          ...f,
          round: roundNumber,
          stage,
          finder: p.payload.finder,
          reviewedHead: p.envelope.head,
          receiptSeq: p.receiptSeq,
          ...(entry?.sources ? { representative: entry.finding_id } : {}),
          adjudicated_priority: entry ? entry.adjudicated_priority : null,
          disposition: entry ? entry.disposition : null,
        });
      }
    }

    // Schema validation sees every receipted pass. A v2 slot check can
    // subsequently exclude a source. Recheck the entire partition, including
    // explained singletons, against the accepted evidence.
    if (adjudication && hasExplicitGrouping(adjudication.adjudications)) {
      const mismatch = mismatchedGroup(adjudication.adjudications, findings);
      if (mismatch) throw new ExitIndeterminate(`${stage} round ${roundNumber}: sources of ${mismatch.finding_id} do not match the accepted finder slots`);
    }

    // Raw evidence for this round, carried on the round object purely for
    // an external caller's own projection (harmon-devkit#1001: the local-
    // record harvester consumes this instead of re-deriving round assembly
    // itself via imported helpers). Additive only — no predicate or verdict
    // above reads `passes`/`blockedPasses`/`adjudication`, so this cannot
    // change exit-code or verdict semantics.
    //
    // `passes` mirrors `passesThisRound` (every schema/receipt-valid pass
    // naming this stage+round), NOT the narrower `acceptedPasses`/`bySlot`
    // result — a caller reporting evidence wants to see a pass that lost a
    // slot conflict too, not just the one that won it.
    const blockedPassesThisRound = allPasses.filter((p) => {
      const payload = p.envelope.payload;
      return payload && payload.stage === stage && payload.round === roundNumber && p.envelope.status === "blocked";
    });

    rounds.push({
      round: roundNumber,
      reviewedHead,
      status: unresolvedSlot ? `capped/${unresolvedReason}` : "complete",
      unresolvedSlot,
      substitutions,
      ...(!unresolvedSlot && bySlot.size < resolvedStage.requested ? {
        shortfall: {
          code: "finder-shortfall", stage, round: roundNumber, requested: resolvedStage.requested,
          selected: primarySlots, completed: [...claimedByFinder], unavailable,
        },
      } : {}),
      findings,
      hasAdjudication: !!adjudication,
      adjudication,
      passes: passesThisRound.map((p) => ({ name: p.name, envelope: p.envelope })),
      blockedPasses: blockedPassesThisRound.map((p) => ({ name: p.name, envelope: p.envelope })),
    });
  }

  return rounds;
}

// ---------------------------------------------------------------------------
// Change ledger (provenance/fingerprint evidence) — see ai/schemas/README.md.
// ---------------------------------------------------------------------------

// Returns `null` (not `[]`) when no real change-ledger source is available —
// deliberately distinct from a real, legitimately EMPTY ledger (e.g. every
// fixture whose rounds simply haven't touched much yet). `null` means
// "nothing here can verify anything"; `[]` means "verified against real
// evidence, which happens to record no matching entries" — verifyProvenance/
// verifyFingerprint treat the two very differently: an empty-but-real ledger
// can legitimately confirm `original` provenance (no tracked fix touched
// this line), while an UNAVAILABLE ledger must never be silently treated as
// confirming evidence, since that would let every finding evade verification
// just by asserting the claim a missing ledger cannot contradict.
function loadLedger({ historyFile, repoRoot }) {
  if (historyFile) return loadJson(historyFile);
  // Neither an explicit history file nor a repo root was given — including
  // the advertised no-flags `task devflow:exit` usage — or repoRoot was
  // given but the git adapter is deliberately not implemented yet (see
  // ai/schemas/README.md / "## Deferred findings"). Both are "no evidence
  // source configured", not "a real ledger that happens to be empty"
  // (challenge round 3, confirmed): returning [] here let verifyProvenance
  // certify every producer-asserted `original` claim by default, silently
  // defeating provenance_share divergence detection. A fixture that wants a
  // genuinely empty-but-real ledger supplies an explicit --history file
  // containing `[]`.
  return null;
}

function resolveOriginPath(pathName, beforeRound, ledger) {
  if (!ledger) return pathName; // no ledger available: no rename can be tracked, origin is the path itself
  let cur = pathName;
  // Walk rounds strictly descending from beforeRound - 1, consulting each
  // round at most once, rather than re-scanning the whole ledger until
  // nothing changes. Shepherd-stage cloud finding, confirmed: a legitimate
  // rename-back history (round 1: a.js -> b.js, round 2: b.js -> a.js)
  // made the old scan-to-fixpoint loop bounce between the two paths
  // forever — a real rename-back trajectory hung exit computation entirely
  // rather than computing a wrong-but-terminating answer. Descending
  // through each distinct earlier round exactly once still finds the same
  // chain for a genuine (non-cyclic) rename history, and is bounded by
  // construction.
  const roundsDesc = [...new Set(ledger.filter((e) => e.round < beforeRound).map((e) => e.round))].sort((a, b) => b - a);
  for (const round of roundsDesc) {
    const entry = ledger.find((e) => e.round === round && e.path === cur && e.renamed_from);
    if (entry) cur = entry.renamed_from;
  }
  return cur;
}

function ledgerEntriesForOrigin(originPath, beforeRound, ledger) {
  // Entries whose (chain of renames back from entry.path) reaches originPath,
  // restricted to rounds < beforeRound, in round order.
  return ledger
    .filter((e) => e.round < beforeRound)
    .filter((e) => resolveOriginPath(e.path, e.round + 1, ledger) === originPath || e.path === originPath)
    .sort((a, b) => a.round - b.round);
}

const FULL_SHA_RE = /^[0-9a-f]{40}$/;
const GIT_OVERRIDE_ENV_RE =
  /^GIT_(DIR|WORK_TREE|INDEX_FILE|COMMON_DIR|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX|(LITERAL|GLOB|NOGLOB|ICASE)_PATHSPECS)$/;
const MAX_ALIGN_LINES = 100_000;
const MAX_ALIGN_DP_CELLS = 2_000_000;
const ALIGN_NEG_INF = -1_000_000_000;
const MAX_RENAME_CANDIDATES = 64;
const MAX_RENAME_SCAN_LINES = MAX_ALIGN_LINES * 2;
const MAX_RENAME_SCAN_BYTES = 32 * 1024 * 1024;

function splitFileLines(buf, maxLines = MAX_ALIGN_LINES) {
  if (buf.length === 0) return [];
  let lineCount = 0;
  let pos = 0;
  while (pos < buf.length) {
    const nl = buf.indexOf(0x0a, pos);
    lineCount++;
    if (lineCount > maxLines) return null;
    if (nl === -1) break;
    pos = nl + 1;
  }
  const lines = new Array(lineCount);
  let idx = 0;
  pos = 0;
  while (pos < buf.length) {
    const nl = buf.indexOf(0x0a, pos);
    if (nl === -1) {
      lines[idx++] = buf.subarray(pos);
      break;
    }
    lines[idx++] = buf.subarray(pos, nl + 1);
    pos = nl + 1;
  }
  return lines;
}

function isSafeRepoPath(filePath) {
  if (typeof filePath !== "string" || filePath.length === 0) return false;
  if (/[\0\r\n]/.test(filePath) || filePath.startsWith("/")) return false;
  return filePath.split("/").every((seg) => seg !== "" && seg !== "." && seg !== "..");
}

// The settings of every `git diff` that writes a change-ledger row or decides an
// origin, here, in run-record.mjs and in recover-retained-round.mjs. A setting
// that hides a submodule, or an attribute that takes the text diff from a file,
// would hide what a fix changed (harmon-devkit#2578), and one that adds context
// would count unchanged lines; GIT_DIFF_OPTS even overrides --unified=0.
// Attributes come from the empty tree, which Git knows without a stored object;
// its id depends on the repository's hash. A Git before 2.41 ignores the variable.
const LEDGER_DIFF = ["-c", "core.quotePath=false", "-c", "core.attributesFile=/dev/null", "diff", "--no-ext-diff", "--no-color", "--no-textconv",
  "--ignore-submodules=none", "--submodule=short", "--inter-hunk-context=0"];
const EMPTY_TREES = { 40: "4b825dc642cb6eb9a060e54bf8d69288fbee4904", 64: "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321" };
const ledgerDiffEnv = (oid) => ({ GIT_ATTR_SOURCE: EMPTY_TREES[oid.length], GIT_ATTR_NOSYSTEM: "1", GIT_DIFF_OPTS: "" });

function gitPlumbing(repoRoot, argv, { binary = false, input = undefined, extraEnv = {} } = {}) {
  const env = { ...process.env, GIT_NO_REPLACE_OBJECTS: "1", ...extraEnv };
  for (const key of Object.keys(env)) {
    if (GIT_OVERRIDE_ENV_RE.test(key)) delete env[key];
  }
  const result = spawnSync("git", ["--no-replace-objects", "-C", repoRoot, ...argv], {
    env,
    input,
    encoding: binary ? null : "utf8",
    maxBuffer: 32 * 1024 * 1024,
  });
  return {
    ok: !result.error && result.status === 0,
    status: result.status,
    tooLarge: result.error?.code === "ENOBUFS" && result.stdout?.length >= 32 * 1024 * 1024,
    stdout: result.stdout,
    stderr: result.stderr,
  };
}

function createGitProvenanceContext(repoRoot, rounds) {
  if (typeof repoRoot !== "string" || repoRoot.length === 0) return null;
  const roundHeads = new Map();
  let conflict = false;
  for (const r of rounds || []) {
    if (!r || (r.status !== undefined && r.status !== "complete")) continue;
    if (!Number.isInteger(r.round) || r.round < 1) {
      conflict = true;
      continue;
    }
    if (typeof r.reviewedHead === "string" && FULL_SHA_RE.test(r.reviewedHead)) {
      if (roundHeads.has(r.round) && roundHeads.get(r.round) !== r.reviewedHead) {
        conflict = true;
      } else {
        roundHeads.set(r.round, r.reviewedHead);
      }
    }
  }
  return {
    repoRoot,
    roundHeads,
    conflict,
    graftsChecked: null,
    validCommits: new Map(),
    ancestry: new Map(),
    blobs: new Map(),
    blobContents: new Map(),
    stepNameStatus: new Map(),
    renamePairChecks: new Map(),
    diffHunks: new Map(),
    alignPrep: new Map(),
  };
}

function repoHasGrafts(ctx) {
  if (ctx.graftsChecked !== null) return ctx.graftsChecked;
  if (typeof process.env.GIT_GRAFT_FILE === "string" && process.env.GIT_GRAFT_FILE.length > 0) {
    ctx.graftsChecked = true;
    return true;
  }
  const gitDirRes = gitPlumbing(ctx.repoRoot, ["rev-parse", "--path-format=absolute", "--git-dir"]);
  const commonDirRes = gitPlumbing(ctx.repoRoot, ["rev-parse", "--path-format=absolute", "--git-common-dir"]);
  if (!gitDirRes.ok || !commonDirRes.ok) {
    ctx.graftsChecked = true;
    return true;
  }
  const gitDir = gitDirRes.stdout.trim();
  const commonDir = commonDirRes.stdout.trim();
  const grafted =
    !gitDir ||
    !commonDir ||
    existsSync(path.join(gitDir, "info", "grafts")) ||
    existsSync(path.join(commonDir, "info", "grafts"));
  ctx.graftsChecked = grafted;
  return grafted;
}

function classifyObjectInRepo(ctx, sha) {
  if (typeof sha !== "string" || !FULL_SHA_RE.test(sha)) return "error";
  if (ctx.validCommits.has(sha)) return ctx.validCommits.get(sha);
  const res = gitPlumbing(ctx.repoRoot, ["cat-file", "--batch-check=%(objectname) %(objecttype)"], {
    input: `${sha}\n`,
  });
  let state = "error";
  if (res.ok && res.stderr === "") {
    if (res.stdout === `${sha} commit\n`) state = "commit";
    else if (res.stdout === `${sha} missing\n`) state = "missing";
    else if (res.stdout === `${sha} blob\n` || res.stdout === `${sha} tree\n` || res.stdout === `${sha} tag\n`) {
      state = "non-commit";
    }
  }
  ctx.validCommits.set(sha, state);
  return state;
}

function isCommitAncestorOrEqual(ctx, fromSha, toSha) {
  if (fromSha === toSha) return classifyObjectInRepo(ctx, fromSha) === "commit";
  const key = `${fromSha}\0${toSha}`;
  if (ctx.ancestry.has(key)) return ctx.ancestry.get(key);
  const res = gitPlumbing(ctx.repoRoot, ["merge-base", "--is-ancestor", fromSha, toSha]);
  const ok = res.ok;
  ctx.ancestry.set(key, ok);
  return ok;
}

// Returns null when Git did not report the file. An entry Git did report but
// that has no lines to compare comes back with `noLines`, which says why.
function readCommitBlob(ctx, commitSha, filePath) {
  if (!isSafeRepoPath(filePath)) return null;
  const key = `${commitSha}\0${filePath}`;
  if (ctx.blobs.has(key)) return ctx.blobs.get(key);
  const treeRes = gitPlumbing(ctx.repoRoot, ["-c", "core.quotePath=false", "ls-tree", "-z", commitSha, "--", `:(literal)${filePath}`]);
  if (!treeRes.ok || treeRes.stderr !== "") {
    ctx.blobs.set(key, null);
    return null;
  }
  const entries = treeRes.stdout.split("\0");
  if (entries.length > 0 && entries[entries.length - 1] === "") entries.pop();
  if (entries.length !== 1) {
    ctx.blobs.set(key, null);
    return null;
  }
  const m = /^([0-9]+) (blob|tree|commit) ([0-9a-f]{40,64})\t([\s\S]+)$/.exec(entries[0]);
  if (!m) {
    ctx.blobs.set(key, null);
    return null;
  }
  const [, mode, type, oid, entryPath] = m;
  if (entryPath !== filePath) {
    ctx.blobs.set(key, null);
    return null;
  }
  if (type !== "blob" || (mode !== "100644" && mode !== "100755")) {
    const value = { oid, noLines: "is not a regular file" };
    ctx.blobs.set(key, value);
    return value;
  }
  let blobData = ctx.blobContents.get(oid);
  if (blobData === undefined) {
    const catRes = gitPlumbing(ctx.repoRoot, ["cat-file", "blob", oid], { binary: true });
    if (catRes.tooLarge) {
      blobData = { oid, noLines: "is too large to compare" };
    } else if (!catRes.ok || !Buffer.isBuffer(catRes.stdout) || (Buffer.isBuffer(catRes.stderr) && catRes.stderr.length > 0)) {
      blobData = null;
    } else if (catRes.stdout.includes(0)) {
      blobData = { oid, noLines: "is a binary file" };
    } else {
      const lines = splitFileLines(catRes.stdout, MAX_ALIGN_LINES);
      blobData = lines === null ? { oid, noLines: `has more than ${MAX_ALIGN_LINES} lines` } : { oid, lines, byteLength: catRes.stdout.length };
    }
    ctx.blobContents.set(oid, blobData);
  }
  ctx.blobs.set(key, blobData);
  return blobData;
}

function parseNameStatusZ(stdout) {
  const fields = stdout.split("\0");
  if (fields.length > 0 && fields[fields.length - 1] === "") fields.pop();
  const records = [];
  for (let i = 0; i < fields.length; ) {
    const status = fields[i];
    if (!status) return null;
    const renamedOrCopied = /^[RC]/.test(status);
    if (renamedOrCopied ? i + 2 >= fields.length : i + 1 >= fields.length) return null;
    const source = fields[i + 1];
    const dest = renamedOrCopied ? fields[i + 2] : source;
    i += renamedOrCopied ? 3 : 2;
    records.push({ status, source, dest });
  }
  return records;
}

// Ignore line terminators so a changed final newline cannot hide a surviving
// line. Latin-1 maps every remaining byte to a distinct code point.
function lineKeyForDisjointness(buf) {
  let end = buf.length;
  if (end > 0 && buf[end - 1] === 0x0a) {
    end--;
    if (end > 0 && buf[end - 1] === 0x0d) end--;
  }
  return buf.toString("latin1", 0, end);
}

function checkPairNotRename(ctx, fromSha, toSha, sourcePath, destPath, sharesLine) {
  if (sourcePath === destPath) return { status: "ambiguous" };
  const key = `${fromSha}\0${toSha}\0${sourcePath}\0${destPath}`;
  if (ctx.renamePairChecks.has(key)) return ctx.renamePairChecks.get(key);
  const res = gitPlumbing(ctx.repoRoot, [
    ...LEDGER_DIFF, "-M", "--name-status", "-z",
    fromSha, toSha, "--", `:(literal)${sourcePath}`, `:(literal)${destPath}`,
  ], { extraEnv: ledgerDiffEnv(fromSha) });
  if (!res.ok || res.stderr !== "") {
    const failed = { status: "error" };
    ctx.renamePairChecks.set(key, failed);
    return failed;
  }
  const records = parseNameStatusZ(res.stdout);
  if (!records) {
    const failed = { status: "parse-error" };
    ctx.renamePairChecks.set(key, failed);
    return failed;
  }
  const sourceRecords = records.filter((rec) => rec.source === sourcePath);
  const destRecords = records.filter((rec) => rec.dest === destPath);
  const gitUnrelated =
    records.length === 2 &&
    sourceRecords.length === 1 &&
    (sourceRecords[0].status === "D" || sourceRecords[0].status === "T") &&
    destRecords.length === 1 &&
    (destRecords[0].status === "A" || destRecords[0].status === "T");
  // Git silently reports D/A below its rename similarity threshold. Require
  // disjoint line content as well before treating these paths as unrelated.
  const result = { status: gitUnrelated && !sharesLine() ? "unrelated" : "ambiguous" };
  ctx.renamePairChecks.set(key, result);
  return result;
}

function checkRenameCandidatesUnrelated(
  ctx,
  fromSha,
  toSha,
  candidates,
  { subject, candidateRole, fixedPath, fixedSource = false },
) {
  if (candidates.length === 0) return { ok: true };
  if (candidates.length > MAX_RENAME_CANDIDATES) {
    return {
      ok: false,
      open: `${subject} has too many ${candidateRole}s to compare`,
      reason: `${subject} has ${candidates.length} ${candidateRole}s (exceeds ${MAX_RENAME_CANDIDATES}); mechanical attribution is undecidable`,
    };
  }
  const fixed = readCommitBlob(ctx, fixedSource ? fromSha : toSha, fixedPath);
  if (!fixed || fixed.noLines) {
    return { ok: false, reason: `cannot compare lines for ${subject}; mechanical attribution is undecidable` };
  }
  let scannedLines = fixed.lines.length;
  let scannedBytes = fixed.byteLength;
  let fixedKeys;
  for (const candidate of candidates) {
    const uncompared = `${subject} cannot be compared with ${candidateRole} "${candidate}"`;
    if (!isSafeRepoPath(candidate)) {
      return { ok: false, open: uncompared, reason: `${candidateRole} path "${candidate}" is unsafe to inspect; mechanical attribution is undecidable` };
    }
    const other = readCommitBlob(ctx, fixedSource ? toSha : fromSha, candidate);
    if (!other || other.noLines) {
      return { ok: false, open: other && uncompared, reason: `cannot compare ${candidateRole} "${candidate}" for ${subject}; mechanical attribution is undecidable` };
    }
    // Charge cached pairs too, so the result is independent of finding order.
    scannedLines += other.lines.length;
    scannedBytes += other.byteLength;
    if (scannedLines > MAX_RENAME_SCAN_LINES || scannedBytes > MAX_RENAME_SCAN_BYTES) {
      return { ok: false, open: uncompared, reason: `${subject} exceeds mechanical line-comparison budget; attribution is undecidable` };
    }
    const sourcePath = fixedSource ? fixedPath : candidate;
    const destPath = fixedSource ? candidate : fixedPath;
    const pair = checkPairNotRename(ctx, fromSha, toSha, sourcePath, destPath, () => {
      if (fixed.oid === other.oid) return true;
      fixedKeys ??= new Set(fixed.lines.map(lineKeyForDisjointness));
      return other.lines.some((line) => fixedKeys.has(lineKeyForDisjointness(line)));
    });
    if (pair.status === "unrelated") continue;
    if (pair.status === "error") {
      return {
        ok: false,
        reason: `could not check ${candidateRole} "${candidate}" for ${subject}; mechanical attribution is undecidable`,
      };
    }
    if (pair.status === "parse-error") {
      return {
        ok: false,
        reason: `could not parse Git rename check for ${candidateRole} "${candidate}" against ${subject}; mechanical attribution is undecidable`,
      };
    }
    return {
      ok: false,
      open: `${subject} is ambiguous with ${candidateRole} "${candidate}"`,
      reason: `${subject} is ambiguous with ${candidateRole} "${candidate}"; mechanical attribution is undecidable`,
    };
  }
  return { ok: true };
}

function checkRenameUnambiguous(ctx, fromSha, toSha, prevPath, curPath, removedSources, addedDests) {
  const subject = `rename "${prevPath}" -> "${curPath}"`;
  const competingSources = removedSources.filter((altSource) => altSource !== prevPath);
  const srcCheck = checkRenameCandidatesUnrelated(ctx, fromSha, toSha, competingSources, {
    subject,
    candidateRole: "competing rename source",
    fixedPath: curPath,
  });
  if (!srcCheck.ok) return srcCheck;

  const competingDests = addedDests.filter((altDest) => altDest !== curPath);
  return checkRenameCandidatesUnrelated(ctx, fromSha, toSha, competingDests, {
    subject,
    candidateRole: "competing rename destination",
    fixedSource: true,
    fixedPath: prevPath,
  });
}

function checkAdditionUnambiguous(ctx, fromSha, toSha, curPath, removedSources) {
  return checkRenameCandidatesUnrelated(ctx, fromSha, toSha, removedSources, {
    subject: `addition "${curPath}"`,
    candidateRole: "potential rename source",
    fixedPath: curPath,
  });
}

function readStepNameStatus(ctx, fromSha, toSha) {
  const key = `${fromSha}\0${toSha}`;
  if (ctx.stepNameStatus.has(key)) return ctx.stepNameStatus.get(key);
  if (fromSha === toSha) {
    const empty = { ok: true, byDest: new Map(), removedSources: [], addedDests: [] };
    ctx.stepNameStatus.set(key, empty);
    return empty;
  }
  const res = gitPlumbing(ctx.repoRoot, [
    ...LEDGER_DIFF, "-M", "--name-status", "-z",
    fromSha, toSha,
  ], { extraEnv: ledgerDiffEnv(fromSha) });
  if (!res.ok) {
    const failed = { ok: false, reason: "could not read Git diff" };
    ctx.stepNameStatus.set(key, failed);
    return failed;
  }
  if (res.stderr !== "") {
    const failed = {
      ok: false,
      reason: "Git diff reported warnings (rename analysis may be incomplete); mechanical attribution is undecidable",
    };
    ctx.stepNameStatus.set(key, failed);
    return failed;
  }
  const records = parseNameStatusZ(res.stdout);
  if (!records) {
    const failed = { ok: false, reason: "could not parse Git diff name-status output" };
    ctx.stepNameStatus.set(key, failed);
    return failed;
  }
  const byDest = new Map();
  const removedSources = [];
  const seenSources = new Set();
  const addedDests = [];
  const seenDests = new Set();
  for (const { status, source, dest } of records) {
    if ((status === "D" || status.startsWith("R") || status === "T") && !seenSources.has(source)) {
      seenSources.add(source);
      removedSources.push(source);
    }
    if ((status === "A" || status.startsWith("R") || status.startsWith("C") || status === "T") && !seenDests.has(dest)) {
      seenDests.add(dest);
      addedDests.push(dest);
    }
    if (status === "D") continue;
    if (byDest.has(dest)) {
      byDest.get(dest).ambiguous = true;
    } else {
      byDest.set(dest, { status, source, dest, ambiguous: false });
    }
  }
  const value = { ok: true, byDest, removedSources, addedDests };
  ctx.stepNameStatus.set(key, value);
  return value;
}

function parseDiffHunks(diffText) {
  const hunks = [];
  for (const line of diffText.split("\n")) {
    if (line === "GIT binary patch") return null;
    // A binary change has no line hunks, and the ledger records none for it.
    if (line.startsWith("Binary files ")) return [];
    if (!line.startsWith("@@ ")) continue;
    const m = /^@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@/.exec(line);
    if (!m) return null;
    hunks.push({
      oldStart: Number(m[1]),
      oldCount: m[2] === undefined ? 1 : Number(m[2]),
      newStart: Number(m[3]),
      newCount: m[4] === undefined ? 1 : Number(m[4]),
    });
  }
  return hunks;
}

function readBlobDiffHunks(ctx, fromOid, toOid, algorithm = null) {
  if (fromOid === toOid) return [];
  const key = `${fromOid}\0${toOid}\0${algorithm ?? "default"}`;
  if (ctx.diffHunks.has(key)) return ctx.diffHunks.get(key);
  const argv = [...LEDGER_DIFF, "--unified=0", "--src-prefix=a/", "--dst-prefix=b/"];
  if (algorithm) argv.push(`--diff-algorithm=${algorithm}`);
  argv.push(fromOid, toOid);
  const res = gitPlumbing(ctx.repoRoot, argv, { extraEnv: ledgerDiffEnv(fromOid) });
  const hunks = res.ok ? parseDiffHunks(res.stdout) : null;
  ctx.diffHunks.set(key, hunks);
  return hunks;
}

function hunksToLineLists(hunks) {
  const added = [];
  const deleted = [];
  for (const h of hunks) {
    for (let i = 0; i < h.oldCount; i++) deleted.push(h.oldStart + i);
    for (let i = 0; i < h.newCount; i++) added.push(h.newStart + i);
  }
  return { added, deleted };
}

function sameLineNumberList(actual, expected) {
  if (!Array.isArray(actual) || !Array.isArray(expected)) return false;
  if (actual.length !== expected.length) return false;
  const sortedActual = [...actual].sort((a, b) => a - b);
  const sortedExpected = [...expected].sort((a, b) => a - b);
  for (let i = 0; i < sortedActual.length; i++) {
    if (!Number.isInteger(sortedActual[i]) || sortedActual[i] < 1) return false;
    if (sortedActual[i] !== sortedExpected[i]) return false;
    if (i > 0 && sortedActual[i] === sortedActual[i - 1]) return false;
  }
  return true;
}

function mapLineFromHunks(curLine, hunks, fromLines, toLines) {
  const m = fromLines.length;
  const n = toLines.length;
  let prevOld = 0;
  let prevNew = 0;
  let delta = 0;
  for (const h of hunks) {
    if (h.oldCount + h.newCount <= 0) return { kind: "ambiguous", reason: "empty diff hunk" };
    if (h.oldCount > 0 && (h.oldStart < 1 || h.oldStart + h.oldCount - 1 > m)) {
      return { kind: "ambiguous", reason: "diff hunk old-side bounds exceed file length" };
    }
    if (h.newCount > 0 && (h.newStart < 1 || h.newStart + h.newCount - 1 > n)) {
      return { kind: "ambiguous", reason: "diff hunk new-side bounds exceed file length" };
    }
    if (h.oldCount === 0 && (h.oldStart < 0 || h.oldStart > m)) {
      return { kind: "ambiguous", reason: "pure-insertion hunk old-side anchor exceeds file length" };
    }
    if (h.newCount === 0 && (h.newStart < 0 || h.newStart > n)) {
      return { kind: "ambiguous", reason: "pure-deletion hunk new-side anchor exceeds file length" };
    }
    const oldBefore = h.oldCount > 0 ? h.oldStart - 1 : h.oldStart;
    const newBefore = h.newCount > 0 ? h.newStart - 1 : h.newStart;
    if (oldBefore < prevOld || newBefore < prevNew) {
      return { kind: "ambiguous", reason: "diff hunks overlap or are out of order" };
    }
    if (oldBefore - prevOld !== newBefore - prevNew) {
      return { kind: "ambiguous", reason: "diff hunk offsets are inconsistent with file lengths" };
    }
    prevOld = oldBefore + h.oldCount;
    prevNew = newBefore + h.newCount;
  }
  if (m - prevOld !== n - prevNew) {
    return { kind: "ambiguous", reason: "diff hunk totals are inconsistent with file lengths" };
  }

  for (const h of hunks) {
    if (h.newCount > 0) {
      if (curLine >= h.newStart && curLine < h.newStart + h.newCount) {
        return { kind: "added", prevLine: null };
      }
      if (h.newStart + h.newCount <= curLine) delta += h.newCount - h.oldCount;
    } else if (h.newStart < curLine) {
      delta -= h.oldCount;
    }
  }
  const prevLine = curLine - delta;
  if (prevLine < 1 || prevLine > m) {
    return { kind: "ambiguous", reason: `mapped prior line ${prevLine} is outside the prior file bounds` };
  }
  if (!fromLines[prevLine - 1].equals(toLines[curLine - 1])) {
    return { kind: "ambiguous", reason: `line ${curLine} content does not match mapped prior line ${prevLine}` };
  }
  return { kind: "unchanged", prevLine };
}

function prepareOptimalAlignment(ctx, fromOid, toOid, fromLines, toLines, primaryHunks) {
  const key = `${fromOid}\0${toOid}`;
  if (ctx.alignPrep.has(key)) return ctx.alignPrep.get(key);

  const m = fromLines.length;
  const n = toLines.length;
  if (m > MAX_ALIGN_LINES || n > MAX_ALIGN_LINES) {
    const failed = { ok: false, reason: "file size exceeds mechanical alignment budget; attribution is undecidable" };
    ctx.alignPrep.set(key, failed);
    return failed;
  }

  // Intern line bytes into compact integer IDs so DP and gap checks run on Int32Arrays.
  const lineToId = new Map();
  let nextId = 0;
  const fromIds = new Int32Array(m);
  const toIds = new Int32Array(n);
  for (let i = 0; i < m; i++) {
    const k = fromLines[i].toString("latin1");
    let id = lineToId.get(k);
    if (id === undefined) {
      id = nextId++;
      lineToId.set(k, id);
    }
    fromIds[i] = id;
  }
  for (let j = 0; j < n; j++) {
    const k = toLines[j].toString("latin1");
    let id = lineToId.get(k);
    if (id === undefined) {
      id = nextId++;
      lineToId.set(k, id);
    }
    toIds[j] = id;
  }

  // Verify primaryHunks forms a valid alignment whose unchanged gaps match byte-for-byte.
  // That proves maxDel and maxIns upper-bound every optimal (maximum-LCS) alignment's
  // deletion and insertion counts, so every optimal path stays inside diagonal band [-maxIns, maxDel].
  let prevOld = 0;
  let prevNew = 0;
  let maxDel = 0;
  let maxIns = 0;
  for (const h of primaryHunks) {
    if (h.oldCount + h.newCount <= 0) {
      const failed = { ok: false, reason: "empty diff hunk" };
      ctx.alignPrep.set(key, failed);
      return failed;
    }
    if (h.oldCount > 0 && (h.oldStart < 1 || h.oldStart + h.oldCount - 1 > m)) {
      const failed = { ok: false, reason: "diff hunk old-side bounds exceed file length" };
      ctx.alignPrep.set(key, failed);
      return failed;
    }
    if (h.newCount > 0 && (h.newStart < 1 || h.newStart + h.newCount - 1 > n)) {
      const failed = { ok: false, reason: "diff hunk new-side bounds exceed file length" };
      ctx.alignPrep.set(key, failed);
      return failed;
    }
    if (h.oldCount === 0 && (h.oldStart < 0 || h.oldStart > m)) {
      const failed = { ok: false, reason: "pure-insertion hunk old-side anchor exceeds file length" };
      ctx.alignPrep.set(key, failed);
      return failed;
    }
    if (h.newCount === 0 && (h.newStart < 0 || h.newStart > n)) {
      const failed = { ok: false, reason: "pure-deletion hunk new-side anchor exceeds file length" };
      ctx.alignPrep.set(key, failed);
      return failed;
    }
    const oldBefore = h.oldCount > 0 ? h.oldStart - 1 : h.oldStart;
    const newBefore = h.newCount > 0 ? h.newStart - 1 : h.newStart;
    if (oldBefore < prevOld || newBefore < prevNew) {
      const failed = { ok: false, reason: "diff hunks overlap or are out of order" };
      ctx.alignPrep.set(key, failed);
      return failed;
    }
    const gap = oldBefore - prevOld;
    if (gap !== newBefore - prevNew) {
      const failed = { ok: false, reason: "diff hunk offsets are inconsistent with file lengths" };
      ctx.alignPrep.set(key, failed);
      return failed;
    }
    for (let k = 0; k < gap; k++) {
      if (fromIds[prevOld + k] !== toIds[prevNew + k]) {
        const failed = { ok: false, reason: "unchanged lines outside diff hunks do not match" };
        ctx.alignPrep.set(key, failed);
        return failed;
      }
    }
    prevOld = oldBefore + h.oldCount;
    prevNew = newBefore + h.newCount;
    maxDel += h.oldCount;
    maxIns += h.newCount;
  }
  const tailGap = m - prevOld;
  if (tailGap !== n - prevNew) {
    const failed = { ok: false, reason: "diff hunk totals are inconsistent with file lengths" };
    ctx.alignPrep.set(key, failed);
    return failed;
  }
  for (let k = 0; k < tailGap; k++) {
    if (fromIds[prevOld + k] !== toIds[prevNew + k]) {
      const failed = { ok: false, reason: "unchanged trailing lines outside diff hunks do not match" };
      ctx.alignPrep.set(key, failed);
      return failed;
    }
  }

  // Peel only provably forced common prefix/suffix lines: a leading/trailing
  // equal line whose remaining occurrence count is 1 in BOTH files cannot match
  // any other line, so omitting it from a common subsequence is strictly suboptimal.
  const fromCounts = new Int32Array(nextId);
  const toCounts = new Int32Array(nextId);
  for (let i = 0; i < m; i++) fromCounts[fromIds[i]]++;
  for (let j = 0; j < n; j++) toCounts[toIds[j]]++;

  let prefix = 0;
  while (
    prefix < m &&
    prefix < n &&
    fromIds[prefix] === toIds[prefix] &&
    fromCounts[fromIds[prefix]] === 1 &&
    toCounts[toIds[prefix]] === 1
  ) {
    const id = fromIds[prefix];
    fromCounts[id]--;
    toCounts[id]--;
    prefix++;
  }
  let suffix = 0;
  while (
    prefix + suffix < m &&
    prefix + suffix < n &&
    fromIds[m - 1 - suffix] === toIds[n - 1 - suffix] &&
    fromCounts[fromIds[m - 1 - suffix]] === 1 &&
    toCounts[toIds[n - 1 - suffix]] === 1
  ) {
    const id = fromIds[m - 1 - suffix];
    fromCounts[id]--;
    toCounts[id]--;
    suffix++;
  }

  const prep = {
    ok: true,
    m,
    n,
    maxDel,
    maxIns,
    prefix,
    suffix,
    subFrom: fromIds.subarray(prefix, m - suffix),
    subTo: toIds.subarray(prefix, n - suffix),
  };
  ctx.alignPrep.set(key, prep);
  return prep;
}

function verifyUniqueOptimalLineOrigin(prep, curLine) {
  if (!prep.ok) return { kind: "ambiguous", reason: prep.reason };
  if (curLine <= prep.prefix) {
    return { kind: "unchanged", prevLine: curLine };
  }
  if (curLine > prep.n - prep.suffix) {
    return { kind: "unchanged", prevLine: prep.m - (prep.n - curLine) };
  }

  const subFrom = prep.subFrom;
  const subTo = prep.subTo;
  const subM = subFrom.length;
  const subN = subTo.length;
  const target = curLine - prep.prefix;
  if (subM === 0) {
    return { kind: "added", prevLine: null };
  }

  const maxDel = prep.maxDel;
  const maxIns = prep.maxIns;
  const bandWidth = maxDel + maxIns + 1;
  if ((subN + 1) * bandWidth > MAX_ALIGN_DP_CELLS) {
    return {
      kind: "ambiguous",
      open: `that fix changed too much of the file to trace line ${curLine} further`,
      reason: `line ${curLine} alignment exceeds mechanical complexity budget; attribution is undecidable`,
    };
  }

  // Forward banded LCS DP on diagonals x - y in [-maxIns, maxDel] up to row y = target - 1.
  let prev = new Int32Array(bandWidth);
  let curr = new Int32Array(bandWidth);
  prev.fill(ALIGN_NEG_INF);
  const y0Max = Math.min(subM, maxDel);
  for (let x = 0; x <= y0Max; x++) {
    prev[x + maxIns] = 0;
  }
  for (let y = 1; y <= target - 1; y++) {
    const toId = subTo[y - 1];
    const xMin = Math.max(0, y - maxIns);
    const xMax = Math.min(subM, y + maxDel);
    curr.fill(ALIGN_NEG_INF);
    for (let x = xMin; x <= xMax; x++) {
      const slot = x - y + maxIns;
      let best = ALIGN_NEG_INF;
      if (slot + 1 < bandWidth && prev[slot + 1] > best) best = prev[slot + 1];
      if (x > xMin && curr[slot - 1] > best) best = curr[slot - 1];
      if (x > 0 && subFrom[x - 1] === toId && prev[slot] >= 0) {
        const matchVal = prev[slot] + 1;
        if (matchVal > best) best = matchVal;
      }
      curr[slot] = best;
    }
    const tmp = prev;
    prev = curr;
    curr = tmp;
  }
  const forwardRow = prev;

  // Backward banded LCS DP on diagonals x - y in [-maxIns, maxDel] down to row y = target.
  let next = new Int32Array(bandWidth);
  curr.fill(ALIGN_NEG_INF);
  next.fill(ALIGN_NEG_INF);
  const ynMin = Math.max(0, subN - maxIns);
  const ynMax = Math.min(subM, subN + maxDel);
  for (let x = ynMin; x <= ynMax; x++) {
    next[x - subN + maxIns] = 0;
  }
  for (let y = subN - 1; y >= target; y--) {
    const toId = subTo[y];
    const xMin = Math.max(0, y - maxIns);
    const xMax = Math.min(subM, y + maxDel);
    curr.fill(ALIGN_NEG_INF);
    for (let x = xMax; x >= xMin; x--) {
      const slot = x - y + maxIns;
      let best = ALIGN_NEG_INF;
      if (slot > 0 && next[slot - 1] > best) best = next[slot - 1];
      if (x < xMax && curr[slot + 1] > best) best = curr[slot + 1];
      if (x < subM && subFrom[x] === toId && next[slot] >= 0) {
        const matchVal = next[slot] + 1;
        if (matchVal > best) best = matchVal;
      }
      curr[slot] = best;
    }
    const tmp = next;
    next = curr;
    curr = tmp;
  }
  const backwardRow = next;

  // Evaluate whether target line `target` can be unmatched (`added`) and/or matched
  // to one or more distinct prior lines `i` in maximum-LCS (minimum-edit) alignments.
  let bestWithout = -1;
  const kMin = Math.max(0, target - maxIns);
  const kMax = Math.min(subM, target - 1 + maxDel);
  for (let k = kMin; k <= kMax; k++) {
    const fVal = forwardRow[k - (target - 1) + maxIns];
    const gVal = backwardRow[k - target + maxIns];
    if (fVal >= 0 && gVal >= 0 && fVal + gVal > bestWithout) {
      bestWithout = fVal + gVal;
    }
  }

  let bestWith = -1;
  let bestMatchLine = -1;
  let bestMatchCount = 0;
  const targetId = subTo[target - 1];
  const iMin = Math.max(1, target - maxIns);
  const iMax = Math.min(subM, target + maxDel);
  for (let i = iMin; i <= iMax; i++) {
    if (subFrom[i - 1] !== targetId) continue;
    const slot = i - target + maxIns;
    const fVal = forwardRow[slot];
    const gVal = backwardRow[slot];
    if (fVal >= 0 && gVal >= 0) {
      const score = fVal + 1 + gVal;
      if (score > bestWith) {
        bestWith = score;
        bestMatchLine = i;
        bestMatchCount = 1;
      } else if (score === bestWith) {
        bestMatchCount++;
      }
    }
  }

  const optimalLcs = Math.max(bestWithout, bestWith);
  if (optimalLcs < subM - maxDel) {
    return {
      kind: "ambiguous",
      reason: `optimal alignment consistency check failed for line ${curLine}; mechanical attribution is undecidable`,
    };
  }
  if (bestWith < bestWithout) {
    return { kind: "added", prevLine: null };
  }
  if (bestWith > bestWithout && bestMatchCount === 1) {
    return { kind: "unchanged", prevLine: bestMatchLine + prep.prefix };
  }
  return {
    kind: "ambiguous",
    open: `line ${curLine} has several equal-cost alignments with different origins`,
    reason: `line ${curLine} admits multiple equal-cost alignments with different origins; mechanical attribution is undecidable`,
  };
}

// The mark of an origin that intact history leaves open between round `round`'s
// fix and something earlier. The trace walks from the newest round backward, so
// this is the latest round whose fix could have introduced the finding
// (harmon-devkit#2534). With intact and readable history every finding is
// proven or gets this mark, also when a file is too large or has no lines to
// compare. Without the mark nothing is decided: history that is missing,
// grafted or in conflict, and answers Git could not give completely.
function latestPossible(round, because) {
  return because ? { latestPossible: { round, because } } : {};
}

// The origin of a finding that has no line to trace: it names none, or `blob`,
// the file it cites, has no such line or none to compare. It is about its whole
// path, or everything below it for a directory. A citation that is wrong (a
// path not in the reviewed tree, a line that is not there) could be about any
// change, and so could a symbolic link, which is not followed: there the latest
// fix that changed anything counts. The ledger has no row for a deleted file;
// it is compared with Git and never decides on its own.
function tracePathOriginInGit(finding, blob, ledger, ctx, heads, stopAtRound) {
  const hasLine = finding.line !== null;
  const base = hasLine ? finding.path : finding.path.replace(/\/$/, "");
  let elsewhere = "is not in the reviewed tree";
  if (isSafeRepoPath(base)) {
    const found = gitPlumbing(ctx.repoRoot, ["ls-tree", "--full-tree", "-r", "-z", finding.reviewedHead, "--", `:(literal)${base}`]);
    if (!found.ok || found.stderr !== "") return { ok: false, reason: `could not look up "${finding.path}" in the reviewed tree` };
    const entries = found.stdout.split("\0").filter(Boolean);
    const isFile = entries.length === 1 && /^100(644|755) /.test(entries[0]) && entries[0].slice(entries[0].indexOf("\t") + 1) === base;
    if (hasLine && isFile && !blob) return { ok: false, reason: `could not read "${finding.path}" in the reviewed tree` };
    if (entries.some((entry) => entry.startsWith("120000 "))) elsewhere = "is or contains a symbolic link";
    else if (entries.length > 0 && hasLine) elsewhere = !isFile ? "is not a regular file" : blob.noLines ? null : "has no such line";
    else if (entries.length > 0) elsewhere = null;
  }
  const covers = (p) => elsewhere || p === base || p.startsWith(`${base}/`);
  const rows = (pairs) => pairs.map(([from, to]) => `${from ?? ""}\0${to}`).sort().join("\0\0");
  for (let r = finding.round - 1; r >= stopAtRound; r--) {
    const step = readStepNameStatus(ctx, heads[r - 1], heads[r]);
    if (!step.ok) return { ok: false, reason: `${step.reason} (round ${r} -> round ${r + 1})` };
    const inGit = rows([...step.byDest.values()].map((rec) => [rec.status.startsWith("R") ? rec.source : null, rec.dest]));
    if (inGit !== rows(ledger.filter((e) => e && e.round === r).map((e) => [e.renamed_from, e.path]))) {
      return { ok: false, reason: `change ledger conflicts with Git history for round ${r}` };
    }
    if ([...step.byDest.keys(), ...step.removedSources].some(covers)) {
      const because = elsewhere ? `"${finding.path}" ${elsewhere}` : `that fix touched "${finding.path}"${blob ? `, which ${blob.noLines}` : ""}`;
      return { ok: false, reason: because, ...latestPossible(r, `the finding ${hasLine ? `cites line ${finding.line}` : "names no line"} and ${because}`) };
    }
  }
  return { ok: false, untouched: true, reason: `no earlier round's fix touched "${finding.path}"` };
}

function traceLineOriginInGit(finding, ledger, ctx, { stopAtRound = 1 } = {}) {
  if (!Array.isArray(ledger)) {
    return { ok: false, reason: "change ledger is not an array; mechanical attribution is undecidable" };
  }
  if (!Number.isInteger(stopAtRound) || stopAtRound < 1 || stopAtRound >= finding.round) {
    return { ok: false, reason: `invalid stopAtRound ${stopAtRound} for round ${finding.round}` };
  }
  if (ctx.conflict) {
    return { ok: false, reason: "conflicting retained round heads; mechanical attribution is undecidable" };
  }
  if (repoHasGrafts(ctx)) {
    return { ok: false, reason: "repository history is grafted or unreadable; mechanical attribution is undecidable" };
  }
  if (typeof finding.reviewedHead !== "string" || !FULL_SHA_RE.test(finding.reviewedHead)) {
    return { ok: false, reason: "finding lacks a valid reviewed commit SHA; mechanical attribution is undecidable" };
  }
  if (ctx.roundHeads.get(finding.round) !== finding.reviewedHead) {
    return { ok: false, reason: `finding reviewed head does not match trusted round ${finding.round} head` };
  }

  const heads = [];
  for (let r = 1; r <= finding.round; r++) {
    const sha = ctx.roundHeads.get(r);
    if (typeof sha !== "string" || !FULL_SHA_RE.test(sha)) {
      return { ok: false, fallbackToLedger: false, reason: `trusted local Git history is missing round ${r}'s reviewed head` };
    }
    heads.push(sha);
  }
  const headStates = heads.map((sha) => classifyObjectInRepo(ctx, sha));
  if (headStates.every((state) => state === "missing")) {
    // Archived local-record replay (e.g. dev-flow-stats --verification-only):
    // every expected round 1..finding.round has a valid recorded head and every
    // one is explicitly confirmed absent from --repo-root's object database.
    // Fall back to the retained stage ledger's direct attribution — unshifted
    // direct matches verify, while shifted, ambiguous, or ledger-absent cases
    // stay fail-closed unverified.
    return { ok: false, fallbackToLedger: true, reason: "archived round commits are not present in --repo-root" };
  }
  for (let i = 0; i < heads.length; i++) {
    if (headStates[i] !== "commit") {
      return {
        ok: false,
        fallbackToLedger: false,
        reason: `round ${i + 1}'s reviewed head could not be verified as a commit in --repo-root (${headStates[i]})`,
      };
    }
  }
  for (let r = 1; r < finding.round; r++) {
    if (!isCommitAncestorOrEqual(ctx, heads[r - 1], heads[r])) {
      return { ok: false, reason: `round ${r}'s reviewed commit is not an ancestor of round ${r + 1}'s commit` };
    }
  }

  let curPath = finding.path;
  let curLine = finding.line;
  let curBlob = curLine === null ? null : readCommitBlob(ctx, heads[finding.round - 1], curPath);
  if (!curBlob || curBlob.noLines || curLine > curBlob.lines.length) {
    return tracePathOriginInGit(finding, curBlob, ledger, ctx, heads, stopAtRound);
  }
  const findingLineContent = curBlob.lines[curLine - 1];
  let blobChanged = false;
  let prevNeighborUnchanged = curLine > 1;
  let nextNeighborUnchanged = curLine < curBlob.lines.length;

  for (let r = finding.round - 1; r >= stopAtRound; r--) {
    const fromSha = heads[r - 1];
    const toSha = heads[r];
    const matchingLedger = ledger.filter((e) => e && e.round === r && e.path === curPath);
    if (matchingLedger.length > 1) {
      return { ok: false, reason: `change ledger has conflicting entries for round ${r} at "${curPath}"` };
    }
    const ledgerEntry = matchingLedger[0] || null;
    const stepDiff = readStepNameStatus(ctx, fromSha, toSha);
    if (!stepDiff.ok) {
      return { ok: false, reason: `${stepDiff.reason} (round ${r} -> round ${r + 1})` };
    }
    const { byDest, removedSources, addedDests } = stepDiff;
    const diffRec = byDest.get(curPath) || null;

    if (!diffRec) {
      if (ledgerEntry !== null) {
        return { ok: false, reason: `change ledger conflicts with Git history for round ${r} at "${curPath}"` };
      }
      const fromBlob = readCommitBlob(ctx, fromSha, curPath);
      if (!fromBlob || fromBlob.oid !== curBlob.oid) {
        return { ok: false, reason: `could not corroborate untouched blob for "${curPath}" at round ${r}'s head` };
      }
      curBlob = fromBlob;
      continue;
    }

    if (diffRec.ambiguous || diffRec.status.startsWith("C")) {
      return { ok: false, reason: `non-linear or ambiguous file status "${diffRec.status}" for "${curPath}" in round ${r}` };
    }

    if (diffRec.status === "A" || diffRec.status === "T") {
      const typeChanged = diffRec.status === "T";
      const expectedAdded = Array.from({ length: curBlob.lines.length }, (_, idx) => idx + 1);
      if (
        !ledgerEntry ||
        (ledgerEntry.renamed_from ?? null) !== null ||
        !sameLineNumberList(ledgerEntry.deleted_lines, typeChanged ? [1] : []) ||
        !sameLineNumberList(ledgerEntry.added_lines, expectedAdded)
      ) {
        return { ok: false, reason: `change ledger conflicts with Git file addition for round ${r} at "${curPath}"` };
      }
      if (typeChanged) {
        const because = `"${curPath}" was not a regular file before that fix`;
        return { ok: false, reason: because, ...latestPossible(r, because) };
      }
      const addCheck = checkAdditionUnambiguous(ctx, fromSha, toSha, curPath, removedSources);
      if (!addCheck.ok) {
        return { ok: false, reason: addCheck.reason, ...latestPossible(r, addCheck.open) };
      }
      return { ok: true, introducedAtRound: r, introducedPath: curPath, introducedLine: curLine };
    }

    if (diffRec.status === "M" || diffRec.status.startsWith("R")) {
      const renamed = diffRec.status.startsWith("R");
      const prevPath = renamed ? diffRec.source : curPath;
      const expectedRenamedFrom = renamed ? prevPath : null;
      if (!ledgerEntry || (ledgerEntry.renamed_from ?? null) !== expectedRenamedFrom) {
        return { ok: false, reason: `change ledger conflicts with Git history for round ${r} at "${curPath}"` };
      }
      const fromBlob = readCommitBlob(ctx, fromSha, prevPath);
      if (!fromBlob) {
        return { ok: false, reason: `prior blob "${prevPath}" could not be read at round ${r}'s head` };
      }
      const primaryHunks = readBlobDiffHunks(ctx, fromBlob.oid, curBlob.oid, null);
      if (primaryHunks === null) {
        return { ok: false, reason: `could not parse Git diff hunks for round ${r} at "${curPath}"` };
      }
      const { added, deleted } = hunksToLineLists(primaryHunks);
      if (!sameLineNumberList(ledgerEntry.added_lines, added) || !sameLineNumberList(ledgerEntry.deleted_lines, deleted)) {
        return { ok: false, reason: `change ledger line numbers conflict with Git diff for round ${r} at "${curPath}"` };
      }
      if (fromBlob.noLines) {
        const because = `before that fix "${prevPath}" ${fromBlob.noLines}`;
        return { ok: false, reason: because, ...latestPossible(r, because) };
      }
      const primaryMap = mapLineFromHunks(curLine, primaryHunks, fromBlob.lines, curBlob.lines);
      if (primaryMap.kind === "ambiguous") {
        return { ok: false, reason: primaryMap.reason };
      }
      // After the ledger and the diff agreed, like every other mark.
      if (renamed) {
        const renameCheck = checkRenameUnambiguous(ctx, fromSha, toSha, prevPath, curPath, removedSources, addedDests);
        if (!renameCheck.ok) {
          return { ok: false, reason: renameCheck.reason, ...latestPossible(r, renameCheck.open) };
        }
      }
      if (fromBlob.oid === curBlob.oid) {
        curPath = prevPath;
        curBlob = fromBlob;
        continue;
      }
      blobChanged = true;
      const alignPrep = prepareOptimalAlignment(ctx, fromBlob.oid, curBlob.oid, fromBlob.lines, curBlob.lines, primaryHunks);
      const optimalMap = verifyUniqueOptimalLineOrigin(alignPrep, curLine);
      if (optimalMap.kind === "ambiguous") {
        return { ok: false, reason: optimalMap.reason, ...latestPossible(r, optimalMap.open) };
      }
      if (primaryMap.kind !== optimalMap.kind || primaryMap.prevLine !== optimalMap.prevLine) {
        return {
          ok: false,
          ...latestPossible(r, `Git's diff and the optimal alignment give line ${curLine} different origins`),
          reason: `Git diff disagrees with unique optimal alignment on line ${curLine} at "${curPath}" in round ${r}; mechanical attribution is undecidable`,
        };
      }
      for (const alg of ["myers", "patience", "histogram"]) {
        const algHunks = readBlobDiffHunks(ctx, fromBlob.oid, curBlob.oid, alg);
        if (algHunks === null) {
          return { ok: false, reason: `could not compute ${alg} diff for round ${r} at "${curPath}"` };
        }
        const algMap = mapLineFromHunks(curLine, algHunks, fromBlob.lines, curBlob.lines);
        if (algMap.kind !== optimalMap.kind || algMap.prevLine !== optimalMap.prevLine) {
          return {
            ok: false,
            // A malformed diff also maps to "ambiguous"; it decides nothing.
            ...latestPossible(r, algMap.kind !== "ambiguous" && `Git's diff algorithms give line ${curLine} different origins`),
            reason: `diff algorithms disagree on line ${curLine} at "${curPath}" in round ${r}; mechanical attribution is undecidable`,
          };
        }
      }
      if (optimalMap.kind === "added") {
        return { ok: true, introducedAtRound: r, introducedPath: curPath, introducedLine: curLine };
      }
      if (prevNeighborUnchanged) {
        const pMap = curLine > 1 ? mapLineFromHunks(curLine - 1, primaryHunks, fromBlob.lines, curBlob.lines) : null;
        prevNeighborUnchanged = Boolean(pMap && pMap.kind === "unchanged" && pMap.prevLine === optimalMap.prevLine - 1);
      }
      if (nextNeighborUnchanged) {
        const nMap = curLine < curBlob.lines.length ? mapLineFromHunks(curLine + 1, primaryHunks, fromBlob.lines, curBlob.lines) : null;
        nextNeighborUnchanged = Boolean(nMap && nMap.kind === "unchanged" && nMap.prevLine === optimalMap.prevLine + 1);
      }
      curPath = prevPath;
      curLine = optimalMap.prevLine;
      curBlob = fromBlob;
      continue;
    }

    return { ok: false, reason: `unsupported Git diff status "${diffRec.status}" for "${curPath}" in round ${r}` };
  }

  return {
    ok: true,
    introducedAtRound: null,
    originPath: curPath,
    originLine: curLine,
    originLineContent: curBlob.lines[curLine - 1],
    findingLineContent,
    blobChanged,
    hasUnchangedNeighbor: prevNeighborUnchanged || nextNeighborUnchanged,
    stoppedAtRound: stopAtRound,
  };
}

function verifyProvenance(finding, ledger, gitContext = null) {
  if (ledger === null) {
    return { status: "unverified", value: finding.provenance, reason: "no change ledger is available to verify against" };
  }
  const pathOnly = finding.line === null;
  if (!pathOnly && (!Number.isInteger(finding.line) || finding.line < 1)) {
    return { status: "unverified", value: finding.provenance, reason: "not line-anchored" };
  }
  // No fix of this stage precedes its first round.
  if (pathOnly && finding.round === 1) {
    if (finding.provenance === "original") return { status: "verified", value: "original" };
    return { status: "corrected", value: "original", reason: `asserted "${finding.provenance}" but no fix precedes round 1` };
  }
  if (gitContext && gitContext.repoRoot && Number.isInteger(finding.round) && finding.round >= 2) {
    const traced = traceLineOriginInGit(finding, ledger, gitContext);
    if (traced.ok) {
      if (traced.introducedAtRound !== null) {
        const computed = `round:${traced.introducedAtRound}`;
        if (finding.provenance === computed) return { status: "verified", value: computed };
        return {
          status: "corrected",
          value: computed,
          reason: `asserted "${finding.provenance}" but line ${finding.line} at ${finding.path} traces to line ${traced.introducedLine} at ${traced.introducedPath}, introduced by round ${traced.introducedAtRound}'s fix`,
        };
      }
      if (finding.provenance === "original") return { status: "verified", value: "original" };
      return {
        status: "corrected",
        value: "original",
        reason: `asserted "${finding.provenance}" but line ${finding.line} at ${finding.path} traces to unchanged original line ${traced.originLine} at ${traced.originPath}`,
      };
    }
    if (traced.untouched) {
      if (finding.provenance === "original") return { status: "verified", value: "original" };
      return { status: "corrected", value: "original", reason: `asserted "${finding.provenance}" but ${traced.reason}` };
    }
    if (traced.latestPossible) {
      const { round, because } = traced.latestPossible;
      const computed = `round:${round}`;
      return {
        status: finding.provenance === computed ? "verified" : "corrected",
        value: computed,
        decided: true,
        reason: `asserted "${finding.provenance}"; round ${round}'s fix is the latest that could have introduced this: ${because}`,
      };
    }
    if (!traced.fallbackToLedger) {
      return { status: "unverified", value: finding.provenance, reason: traced.reason };
    }
  }
  if (pathOnly) {
    return { status: "unverified", value: finding.provenance, reason: "a finding without a line needs the round commits in Git from round 2 on" };
  }
  const originPath = resolveOriginPath(finding.path, finding.round, ledger);
  const relevant = ledgerEntriesForOrigin(originPath, finding.round, ledger);

  let introducedAtRound = null;
  for (const entry of relevant) {
    if ((entry.added_lines || []).includes(finding.line)) introducedAtRound = entry.round;
  }

  // A later round's insertion or deletion AT OR ABOVE this line shifts
  // every subsequent line number, so the ledger's recorded coordinate for
  // an EARLIER round's add no longer equals where that content now sits
  // (review round 2, confirmed) — a direct `=== finding.line` comparison
  // would then find no match, fall through, and wrongly verify "original"
  // for code that actually came from the earlier round, just renumbered.
  // Only entries STRICTLY AFTER the one that introduced this line (or,
  // when there is no introducing round at all — an "original" claim,
  // which predates every tracked round — any entry in `relevant`) can have
  // shifted ITS coordinate; an entry at or before the introducing round
  // cannot retroactively shift a position recorded after it. Shepherd-
  // stage cloud finding (round 2, about pre-existing code), confirmed: the
  // prior single-pass version considered EVERY entry regardless of
  // chronological relationship to `introducedAtRound`, so an earlier
  // round's own unrelated add at a lower line number falsely flagged
  // ambiguity for a line a LATER round introduced — the earlier add
  // predates and has no bearing on it.
  let ambiguousTouch = false;
  for (const entry of relevant) {
    if (introducedAtRound !== null && entry.round <= introducedAtRound) continue;
    const touchedAtOrAbove = [...(entry.added_lines || []), ...(entry.deleted_lines || [])].some((l) => l <= finding.line);
    if (touchedAtOrAbove) ambiguousTouch = true;
  }

  if (introducedAtRound !== null) {
    // Shepherd-stage cloud finding (round 2, about pre-existing code),
    // confirmed: this branch returned "verified"/"corrected" unconditionally,
    // never consulting `ambiguousTouch` the way the "original" branch below
    // already does. A later round's edit at-or-above this line can shift
    // what the ledger's round-N coordinate now actually points at — the
    // SAME reasoning that motivated ambiguousTouch in the first place — so
    // a round:N match found under an ambiguous touch is not safe to
    // confidently verify or correct either; report it undecidable instead.
    if (ambiguousTouch) {
      return {
        status: "unverified",
        value: finding.provenance,
        reason: `line ${finding.line} at ${finding.path} matches round ${introducedAtRound}'s own add, but its region was later modified; mechanical attribution is undecidable`,
      };
    }
    const computed = `round:${introducedAtRound}`;
    if (finding.provenance === computed) return { status: "verified", value: computed };
    return {
      status: "corrected",
      value: computed,
      reason: `asserted "${finding.provenance}" but line ${finding.line} at ${finding.path} was introduced by round ${introducedAtRound}'s fix`,
    };
  }

  if (finding.provenance === "original") {
    if (ambiguousTouch) {
      return { status: "unverified", value: "original", reason: "the anchor line's region was later modified; mechanical attribution is undecidable" };
    }
    return { status: "verified", value: "original" };
  }
  // No tracked round's fix added this line, so it predates every round —
  // the SAME positive conclusion the "original" branch above reaches via
  // introducedAtRound === null, just arriving here because the finding
  // asserted round:N instead of original. Post-merge cloud review,
  // confirmed: this previously stayed merely "unverified" rather than
  // being corrected, even though the ledger rules out every round
  // attribution — and provenance_share drops unverified findings from
  // both its numerator and denominator, so a wrongly-unverified claim can
  // silently produce a false diverging. Mirrors the "original" branch's
  // own ambiguousTouch handling: an ambiguous region stays undecidable,
  // otherwise the claim is corrected to what the ledger actually shows.
  if (ambiguousTouch) {
    return {
      status: "unverified",
      value: finding.provenance,
      reason: "asserted round:N but no tracked round's fix added this line, and the anchor line's region was later modified; mechanical attribution is undecidable",
    };
  }
  return {
    status: "corrected",
    value: "original",
    reason: `asserted "${finding.provenance}" but no tracked round's fix added line ${finding.line} at ${finding.path} — it predates every tracked round`,
  };
}

// Follow verified repeat links in both directions, including all sources
// of a shared decision validated against the accepted passes at assembly.
function findingsOfOneDefect(named, currentRound, allByStageId) {
  const repeats = (a, b) => a.fingerprintStatus === "verified" && a.verifiedFingerprint === `repeat-of:${b.id}`;
  const members = new Set([named]);
  for (const member of members) {
    for (const f of allByStageId.values()) {
      if (!(f.round < currentRound) || f.stage !== member.stage) continue;
      const shared = member.representative && member.round === f.round && member.representative === f.representative;
      if (shared || repeats(f, member) || repeats(member, f)) members.add(f);
    }
  }
  return [...members];
}

// `origin` is what verifyProvenance returned for the same finding; `otherStages`
// holds the findings of the run's other stages by id, with stage, round and receiptSeq.
function verifyFingerprint(finding, allByStageId, ledger, gitContext, origin, otherStages = new Map()) {
  const m = /^(repeat-of|supersedes):(.+)$/.exec(finding.fingerprint);
  if (!m) {
    if (finding.fingerprint !== "new") return { status: "unverified", value: finding.fingerprint, reason: "malformed fingerprint" };
    return { status: "verified", value: "new" };
  }
  const [, , targetId] = m;
  const target = allByStageId.get(targetId);
  // A stage's rounds and change ledger cannot prove a claim on another stage's
  // finding, so such a claim is settled as "new" (harmon-devkit#2579). Only a pass
  // receipted before the finding's own counts: retained-round recovery sees no
  // later one, and its answer has to be the live run's.
  const other = target ? undefined : otherStages.get(targetId);
  if (other && other.receiptSeq < finding.receiptSeq) {
    return {
      status: "corrected",
      value: "new",
      reason: `cannot prove "${finding.fingerprint}": it names a finding of ${other.stage} round ${other.round}, and a claim is judged only against the ${finding.stage} stage's own rounds; corrected to "new"`,
    };
  }
  if (!target) return { status: "unverified", value: finding.fingerprint, reason: `referenced id "${targetId}" is not a known earlier finding` };
  if (target.round >= finding.round) {
    return { status: "unverified", value: finding.fingerprint, reason: `referenced id "${targetId}" is not from an earlier round` };
  }
  const isDeferredRepeat = m[1] === "repeat-of" && ["defer", "decline", "file"].includes(target.disposition);
  // Nothing tells a finder which id of a defect to name, so the fix of any of its
  // findings counts. For one that was left open, a fix made before it does not.
  const fixes = findingsOfOneDefect(target, finding.round, allByStageId).filter(
    (f) => CODE_CHANGING_DISPOSITIONS.includes(f.disposition) && (!isDeferredRepeat || f.round >= target.round),
  );
  // Path (or rename-tracked path) evidence alone connects two DIFFERENT
  // lines in the same file, which two genuinely unrelated findings in that
  // file would also satisfy — review round 1, confirmed: two unrelated
  // findings could be marked a verified repeat merely by sharing a path,
  // letting a fabricated repeat-of claim falsely trigger repeat_after_fix.
  // Require the current finding's own line to be one that a fix of the same
  // defect wrote, by the origin verifyProvenance proved for it
  // (harmon-devkit#2520), so a genuine repeat (the same defect resurfacing on
  // the line the fix touched) still verifies after its line number moved,
  // while a same-file coincidence does not.
  // The origin of the finding already is its line mapped back through every
  // later round. Only a PROVEN origin in one of the fixes proves the claim: a
  // decided one says that this fix could have written the line, not that it did.
  const proven = origin.status !== "unverified" && !origin.decided;
  const writtenIn = proven && origin.value !== "original" ? Number(origin.value.slice("round:".length)) : null;
  const fix = fixes.find((f) => f.round === writtenIn);
  if (fix) {
    // A path can be freed and reused, so the line also has to come from the file
    // that this fix left where its finding was.
    const file = ledger.find((e) => e.round === fix.round && e.renamed_from === fix.path)?.path ?? fix.path;
    if (file === resolveOriginPath(finding.path, finding.round, ledger.filter((e) => e.round > fix.round))) {
      return { status: "verified", value: finding.fingerprint, targetDisposition: fix.disposition };
    }
  }
  const place = finding.line === null ? `the finding names no line, and "${finding.path}"` : `line ${finding.line} at "${finding.path}"`;
  const found = fix
    ? `${place} comes from another file than "${fix.path}" of round ${fix.round}`
    : origin.decided
      ? `its origin is decided, not proven (${origin.reason})`
      : proven
        ? `${place} was written by ${writtenIn === null ? "no round" : `round ${writtenIn}`}'s fix`
        : origin.reason;
  const named = [...new Set(fixes.map((f) => f.round))].sort((a, b) => a - b).map((r) => `round ${r}'s`).join(" or ");
  const unproven = `cannot prove "${finding.fingerprint}"${fixes.length > 0 ? ` against ${named} own fix: ${found}` : ""}`;
  // No fix proves it. A finding that was left open can also recur unchanged.
  const alsoUnproven = fixes.length > 0 ? `${unproven}; nor as an unresolved repeat` : unproven;
  const originA = resolveOriginPath(finding.path, finding.round, ledger);
  const originB = resolveOriginPath(target.path, target.round, ledger);
  if (isDeferredRepeat && originA !== originB && finding.path !== target.path) {
    return { status: "corrected", value: "new", reason: `${alsoUnproven}: no rename evidence connects "${finding.path}" back to "${target.path}"; corrected to "new"` };
  }
  if (!ledger) {
    return { status: "unverified", value: finding.fingerprint, reason: "no change ledger is available to verify against" };
  }
  // An unresolved finding can recur without a fix. Prefer trusted Git
  // history to map the current anchor line back to the earlier finding's
  // anchor line with unchanged bytes even when other lines changed in
  // between; fall back to the ledger-only check when no repo is available
  // or archived commits are absent. Any unprovable repeat-of against a
  // deferred, declined, or filed finding is corrected to "new" with the
  // reason recorded so it never blocks publication or triggers repeat_after_fix.
  if (isDeferredRepeat) {
    const anchored =
      Number.isInteger(finding.line) &&
      finding.line > 0 &&
      Number.isInteger(target.line) &&
      target.line > 0;
    if (!anchored) {
      return {
        status: "corrected",
        value: "new",
        reason: `${alsoUnproven} against ${target.path}:${target.line} (round ${target.round}): finding or target is not line-anchored; corrected to "new"`,
      };
    }
    if (gitContext && gitContext.repoRoot) {
      if (typeof target.reviewedHead === "string" && gitContext.roundHeads.get(target.round) !== target.reviewedHead) {
        return {
          status: "corrected",
          value: "new",
          reason: `${alsoUnproven} against ${target.path}:${target.line} (round ${target.round}): target reviewed head does not match trusted round ${target.round} head; corrected to "new"`,
        };
      }
      const traced = traceLineOriginInGit(finding, ledger, gitContext, { stopAtRound: target.round });
      if (traced.ok) {
        const contentUnchanged =
          Buffer.isBuffer(traced.originLineContent) &&
          Buffer.isBuffer(traced.findingLineContent) &&
          traced.originLineContent.equals(traced.findingLineContent);
        const neighborOk = !traced.blobChanged || traced.hasUnchangedNeighbor;
        if (
          traced.introducedAtRound === null &&
          traced.originPath === target.path &&
          traced.originLine === target.line &&
          contentUnchanged &&
          neighborOk
        ) {
          return { status: "verified", value: finding.fingerprint, targetDisposition: target.disposition };
        }
        const detail =
          traced.introducedAtRound !== null
            ? `line ${finding.line} at "${finding.path}" was introduced in round ${traced.introducedAtRound} after round ${target.round}`
            : !contentUnchanged
              ? `line ${finding.line} at "${finding.path}" changed content since round ${target.round}`
              : traced.originPath !== target.path || traced.originLine !== target.line
                ? `line ${finding.line} at "${finding.path}" maps to ${traced.originPath}:${traced.originLine} in round ${target.round}, not ${target.path}:${target.line}`
                : `line ${finding.line} at "${finding.path}" has no unchanged neighboring line mapping back to round ${target.round}`;
        return {
          status: "corrected",
          value: "new",
          reason: `${alsoUnproven}: ${detail}; corrected to "new"`,
        };
      }
      if (!traced.fallbackToLedger) {
        return {
          status: "corrected",
          value: "new",
          reason: `${alsoUnproven} against ${target.path}:${target.line} (round ${target.round}): ${traced.reason}; corrected to "new"`,
        };
      }
    }
    const sameAnchor = finding.line === target.line;
    const changed = ledgerEntriesForOrigin(originA, finding.round, ledger)
      .some((e) => e.round >= target.round);
    if (sameAnchor && !changed) {
      return { status: "verified", value: finding.fingerprint, targetDisposition: target.disposition };
    }
    return {
      status: "corrected",
      value: "new",
      reason: `${alsoUnproven} against ${target.path}:${target.line} (round ${target.round}): anchor differs or source changed without trusted Git line proof; corrected to "new"`,
    };
  }
  return { status: "corrected", value: "new", reason: `${unproven}${fixes.length > 0 ? "" : ": the named finding has no fix"}; corrected to "new"` };
}

function applyVerification(rounds, ledger, { repoRoot = null, otherStages = new Map() } = {}) {
  const corrections = [];
  const allByStageId = new Map();
  for (const r of rounds) for (const f of r.findings) allByStageId.set(f.id, f);
  const gitContext = createGitProvenanceContext(repoRoot, rounds);

  for (const r of rounds) {
    for (const f of r.findings) {
      const pv = verifyProvenance(f, ledger, gitContext);
      f.verifiedProvenance = pv.value;
      f.provenanceStatus = pv.status;
      f.provenanceReason = pv.decided ? pv.reason : null;
      if (pv.status === "corrected") {
        corrections.push({ finding_id: f.id, field: "provenance", asserted: f.provenance, corrected: pv.value, evidence: pv.reason });
      }

      const fv = verifyFingerprint(f, allByStageId, ledger, gitContext, pv, otherStages);
      f.verifiedFingerprint = fv.value;
      f.fingerprintStatus = fv.status;
      f.fingerprintTargetDisposition = fv.targetDisposition || null;
      if (fv.status === "corrected") {
        corrections.push({ finding_id: f.id, field: "fingerprint", asserted: f.fingerprint, corrected: fv.value, evidence: fv.reason });
      }
    }
  }
  return corrections;
}

// ---------------------------------------------------------------------------
// Predicate catalog (specs/dev-flow-v2.md § Convergence model v0)
// ---------------------------------------------------------------------------

function gatingFindings(round) {
  // Keep all IDs available for provenance and later repeat-of references,
  // but count a shared decision only once in concentration and growth.
  return round.findings.filter((f) => (!f.representative || f.representative === f.id) &&
    (f.adjudicated_priority === "P0" || f.adjudicated_priority === "P1"));
}

function predicate_no_gating_findings(currentRound) {
  return gatingFindings(currentRound).length === 0;
}

function predicate_provenance_share(currentRound, params) {
  const excludeClasses = new Set(params.exclude_classes || []);
  // The strongest source represents the decision, but its class can be
  // excluded. Check each source before counting the decision in either set.
  const eligible = new Set();
  const fromPriorRounds = new Set();
  for (const f of currentRound.findings) {
    if (f.adjudicated_priority !== "P0" && f.adjudicated_priority !== "P1") continue;
    if (excludeClasses.has(f.class) || (f.provenanceStatus !== "verified" && f.provenanceStatus !== "corrected")) continue;
    const decision = f.representative ?? f.id;
    eligible.add(decision);
    if (f.verifiedProvenance.startsWith("round:")) fromPriorRounds.add(decision);
  }
  return eligible.size > 0 && fromPriorRounds.size / eligible.size >= params.min;
}

function predicate_count_rising(retainedRoundsAsc, currentIndex, params) {
  const need = params.increases;
  if (currentIndex < need) return false;
  const window = retainedRoundsAsc.slice(currentIndex - need, currentIndex + 1);
  for (let i = 1; i < window.length; i++) {
    if (gatingFindings(window[i]).length <= gatingFindings(window[i - 1]).length) return false;
  }
  const currentRound = retainedRoundsAsc[currentIndex];
  // "corrected" is evidence-backed exactly like "verified" — it is what a
  // producer's own "original" claim becomes once the ledger PROVES the line
  // was actually introduced by an earlier round's fix (verifyProvenance);
  // excluding it here (review round 2, confirmed) let a strictly-rising,
  // evidence-corrected self-feeding trajectory evade count_rising's guard
  // merely because the producer itself never asserted round:N.
  const hasVerifiedRoundProvenance = gatingFindings(currentRound).some(
    (f) => (f.provenanceStatus === "verified" || f.provenanceStatus === "corrected") && f.verifiedProvenance.startsWith("round:"),
  );
  return hasVerifiedRoundProvenance;
}

// `split` joins fix/restructure/delete as a disposition that CHANGED THE CODE
// (specs/dev-flow-v2.md § The split strategy): splitting removes the mechanism
// from the change under review, so a finding that recurs afterwards is the
// same "the remedy did not stop it" signal a repeat after a fix is — not the
// producer disagreeing, which is what `decline` marks and what this list has
// always excluded.
const CODE_CHANGING_DISPOSITIONS = ["fix", "restructure", "delete", "split"];

function predicate_repeat_after_fix(currentRound) {
  // Any of the agreeing finders may have identified the earlier fix.
  return currentRound.findings.some((f) => {
    if (f.adjudicated_priority !== "P0" && f.adjudicated_priority !== "P1") return false;
    if (f.fingerprintStatus === "unverified") return false;
    if (!f.verifiedFingerprint.startsWith("repeat-of:")) return false;
    return CODE_CHANGING_DISPOSITIONS.includes(f.fingerprintTargetDisposition);
  });
}

function evalPredicate(name, params, ctx) {
  switch (name) {
    case "no_gating_findings":
      return predicate_no_gating_findings(ctx.currentRound);
    case "provenance_share":
      return predicate_provenance_share(ctx.currentRound, params);
    case "count_rising":
      return predicate_count_rising(ctx.retainedRoundsAsc, ctx.currentIndex, params);
    case "repeat_after_fix":
      return predicate_repeat_after_fix(ctx.currentRound);
    default:
      throw new ExitIndeterminate(`unknown predicate "${name}"`);
  }
}

// Mirrors devflow-policy.mjs's validatePredicateExpr recursion: a list entry
// is either a leaf (`predicate` string) or a nested `{any:[...]}|{all:[...]}`
// composition node, evaluated by recursing into evalExpr itself. The resolved
// policy already validated this shape at resolve time; this only interprets
// it, matching "every implementation accepts and evaluates the expression
// with exactly the catalog semantics" (exit-computation spec.md).
function evalExpr(expr, ctx) {
  const results = expr.list.map((entry) => {
    if (typeof entry.predicate === "string") {
      return { name: entry.predicate, hit: evalPredicate(entry.predicate, entry, ctx) };
    }
    // A nested list entry is stored in its raw `{any:[...]}|{all:[...]}`
    // TOML/JSON shape (devflow-policy.mjs's validatePredicateExpr leaves
    // list entries untouched) — normalize to the same {kind, list} shape
    // evalExpr itself takes before recursing.
    const nestedKind = entry.all ? "all" : "any";
    const nested = evalExpr({ kind: nestedKind, list: entry[nestedKind] }, ctx);
    // For the diverging/converged "reason" field, surface an actual
    // triggering leaf predicate's name rather than just the composition
    // operator, when one hit.
    const innerHit = nested.results.find((r) => r.hit);
    return { name: innerHit ? innerHit.name : `(${nestedKind})`, hit: nested.overall, nested: nested.results };
  });
  const overall = expr.kind === "all" ? results.every((r) => r.hit) : results.some((r) => r.hit);
  return { overall, results };
}

// ---------------------------------------------------------------------------
// Split-candidate signal (specs/dev-flow-v2.md § The split strategy)
// ---------------------------------------------------------------------------
//
// A DIAGNOSTIC, never an outcome. It rides alongside whatever verdict
// computeVerdict returns and changes none of them — issue #747's "Out of
// scope" is explicit that the caps and the two-consecutive exit do not move.
// What it buys is that `capped` can say WHY it capped: a blocker report can
// offer "split the mechanism out" with evidence instead of only naming the
// spent limit, and a session can propose the split at round 2 rather than
// after nine rounds of hardening (omator#648).
//
// It takes NO configuration. Concentration is tested as unanimity — one
// mechanism holds EVERY gating finding of the round — rather than against a
// fraction, and the trajectory test is the immediately preceding round rather
// than a window. Both are the only knob-free readings of "findings
// concentrating in one mechanism across consecutive rounds", which is why
// .devflow.toml gains no per-stage concentration threshold (#747 criterion 3;
// openspec/changes/dev-flow-v2/specs/config/spec.md records the decision).

// The mechanism a finding lives in. The rename chain is resolved through the
// same ledger `verifyProvenance` uses, so a mechanism a later round renamed
// is still ONE mechanism rather than two paths that never concentrate.
function mechanismOf(finding, ledger) {
  return resolveOriginPath(finding.path, finding.round, ledger);
}

// The mechanism holding the most of this round's gating findings, with its
// share. Ties break on the path so two implementations agree (the spec's
// "two implementations given the same rounds and policy must return the same
// outcome and the same reason" applies to this projection too). Returns null
// for a round with no gating findings at all — there is nothing to
// concentrate.
function concentrationOf(round, ledger) {
  const gating = gatingFindings(round);
  if (gating.length === 0) return null;
  const byMechanism = new Map();
  for (const finding of gating) {
    const key = mechanismOf(finding, ledger);
    if (!byMechanism.has(key)) byMechanism.set(key, []);
    byMechanism.get(key).push(finding);
  }
  const ranked = [...byMechanism.entries()].sort((a, b) => b[1].length - a[1].length || (a[0] < b[0] ? -1 : 1));
  const [mechanism, findings] = ranked[0];
  return { mechanism, findings, concentration: findings.length / gating.length };
}

function computeSplitCandidate(retainedRoundsAsc, currentIndex, ledger) {
  const currentRound = retainedRoundsAsc[currentIndex];
  const current = concentrationOf(currentRound, ledger);
  if (!current) {
    return {
      detected: false,
      round: currentRound.round,
      mechanism: null,
      concentration: 0,
      provenance_share: 0,
      introduced_by_rounds: [],
      finding_ids: [],
      consecutive_rounds: [currentRound.round],
      reason: "no_gating_findings",
    };
  }

  // Round-wide, deliberately: the issue asks for "the share of a round's
  // findings whose subject was added by earlier rounds of the same stage",
  // which is the whole round, not just the concentrated mechanism. Unverified
  // provenance leaves both numerator and denominator, exactly as
  // predicate_provenance_share does — a claim no ledger could decide must
  // neither manufacture nor mask the signal. `exclude_classes` is NOT applied:
  // that parameter tunes a gating predicate, and this projection is evidence
  // for a human rather than a gate.
  const roundDecidable = gatingFindings(currentRound).filter((f) => f.provenanceStatus !== "unverified");
  const roundAttributed = roundDecidable.filter((f) => f.verifiedProvenance.startsWith("round:"));
  const provenanceShare = roundDecidable.length === 0 ? 0 : roundAttributed.length / roundDecidable.length;

  const mechanismDecidable = current.findings.filter((f) => f.provenanceStatus !== "unverified");
  const mechanismAttributed = mechanismDecidable.filter((f) => f.verifiedProvenance.startsWith("round:"));
  const introducedByRounds = [...new Set(mechanismAttributed.map((f) => Number(f.verifiedProvenance.slice("round:".length))))].sort(
    (a, b) => a - b,
  );

  // The immediately preceding round by ROUND NUMBER, not merely the previous
  // array element — the same adjacency rule the two-consecutive convergence
  // exit uses, and for the same reason: a retained set with a round excluded
  // for ancestry would otherwise let two non-adjacent rounds pass as
  // "consecutive".
  const previousRound = currentIndex > 0 ? retainedRoundsAsc[currentIndex - 1] : null;
  const previousAdjacent =
    previousRound && previousRound.round === currentRound.round - 1 && previousRound.status === "complete"
      ? previousRound
      : null;
  const previous = previousAdjacent ? concentrationOf(previousAdjacent, ledger) : null;
  const previousConcentratedHere = !!previous && previous.concentration === 1 && previous.mechanism === current.mechanism;

  // The round's own finding order, not a lexicographic sort of the ids: with
  // ten or more findings "…-10" sorts before "…-2", which reads as a
  // corrupted list in a blocker report. Round order is already deterministic
  // (the pass's own findings array), which is all this projection owes.
  const findingIds = current.findings.map((f) => f.id);
  const base = {
    round: currentRound.round,
    mechanism: current.mechanism,
    concentration: current.concentration,
    provenance_share: provenanceShare,
    introduced_by_rounds: introducedByRounds,
    finding_ids: findingIds,
    // Only report the two-round sequence when the CURRENT round is itself
    // unanimous (cloud review, confirmed): otherwise a result carrying
    // `concentration: 2/3`, `detected: false` and reason `not_concentrated`
    // also claimed a concentrated pair of rounds, contradicting itself.
    consecutive_rounds:
      previousConcentratedHere && current.concentration === 1 ? [previousAdjacent.round, currentRound.round] : [currentRound.round],
  };

  if (current.concentration !== 1) return { ...base, detected: false, reason: "not_concentrated" };
  // "Most sharply a mechanism added by an earlier round of the same PR"
  // (#747): without at least one EVIDENCE-BACKED round:N attribution the
  // concentration is just a change with one hot file, which is ordinary
  // review, not a loop feeding on itself.
  if (introducedByRounds.length === 0) return { ...base, detected: false, reason: "no_round_provenance" };
  if (!previousConcentratedHere) return { ...base, detected: false, reason: "not_consecutive" };
  return { ...base, detected: true, reason: "concentrated_round_provenance" };
}

// ---------------------------------------------------------------------------
// Head ancestry
// ---------------------------------------------------------------------------

function loadHeadsMap(headsFile) {
  if (!headsFile) return null;
  return loadJson(headsFile);
}

function isAncestorOrEqual(candidate, currentHead, { headsMap, repoRoot }) {
  if (candidate === currentHead) return true;
  if (headsMap) {
    // A walk that ends at an explicit root (`parent: null`) or loops has
    // seen the map's whole recorded history for currentHead without meeting
    // candidate: a definitive "no". A walk that runs off the map — a head
    // the map holds no entry for, typically a fix commit pushed after the
    // map was last materialized — has proven nothing either way, and used to
    // return `false` all the same, dropping round N whenever its own fixes
    // moved the head (harmon-devkit#1240). That case is inconclusive: fall
    // through to --repo-root when the caller supplied one, else "unknown".
    let cur = currentHead;
    const seen = new Set();
    let ranOffMap = false;
    while (cur && !seen.has(cur)) {
      seen.add(cur);
      if (cur === candidate) return true;
      if (!Object.hasOwn(headsMap, cur)) {
        ranOffMap = true;
        break;
      }
      cur = headsMap[cur] ? headsMap[cur].parent : null;
    }
    if (!ranOffMap) return false;
  }
  if (repoRoot) {
    // `git merge-base --is-ancestor` documents exactly two meaningful exit
    // statuses: 0 (is an ancestor) and 1 (is not — a genuine, valid "no").
    // Any other status (128 for a missing/unreachable object in a shallow
    // or incomplete checkout, among others) or a spawn failure (`.error`)
    // is an execution error, not a valid "no" — shepherd-stage cloud
    // finding (round 2, about pre-existing code), confirmed: collapsing
    // every nonzero status to `false` mislabeled unavailable ancestry
    // evidence as definitively invalidated, which could dispatch another
    // round or escalate at the cap instead of correctly reporting
    // "unknown".
    const result = spawnSync("git", ["-C", repoRoot, "merge-base", "--is-ancestor", candidate, currentHead]);
    if (result.error || result.status === null) return "unknown";
    if (result.status === 0) return true;
    if (result.status === 1) return false;
    return "unknown";
  }
  return "unknown";
}

// ---------------------------------------------------------------------------
// Verdict computation
// ---------------------------------------------------------------------------

function effectiveMinRounds(roundsPolicy, cap) {
  return Math.min(roundsPolicy.min_rounds, cap);
}

// Computes ancestry for every round and filters to the RETAINED subset — a
// round whose reviewedHead is a true ancestor-or-equal of currentHead, or
// an incomplete round with no reviewedHead at all (slot_failures may omit
// `head`; its terminal nature is inherent to the exhausted slot, never
// contingent on comparing a head that does not exist — see computeVerdict's
// own use of this below). Shared with applyVerification/verifyFingerprint
// (post-merge cloud review, confirmed): they previously built their
// repeat-of lookup map from the FULL unfiltered rounds list, so a
// current-head finding could verify `repeat-of:<id>` against a finding
// from an ancestry-incomparable/excluded round that computeVerdict itself
// would never retain — both call sites now agree on exactly one retained
// set instead of computing it independently and risking drift.
function ancestryRetainedRounds(rounds, currentHead, ancestryOpts) {
  const withAncestry = rounds.map((r) => ({
    ...r,
    ancestry: r.reviewedHead ? isAncestorOrEqual(r.reviewedHead, currentHead, ancestryOpts) : "unknown",
  }));
  const retained = withAncestry.filter((r) => r.ancestry === true || (r.status !== "complete" && r.reviewedHead === null));
  retained.sort((a, b) => a.round - b.round);
  return { withAncestry, retained };
}

const EMPTY_HISTORY = Object.freeze({ reopened: false, maxRound: 0, completeRounds: 0 });

// currentEpochView — the ONE current-epoch view every confidence-stage
// decision reads (harmon-devkit#1008). A directive that redirected the run back
// into a stage it had already entered opened a new epoch; the latest recorded
// epoch of the stage fixes its boundary (`start`, the run-wide round count
// before it). Rounds at or below the boundary are history: they keep the
// trajectory, the cap, the round numbering and the min_rounds floor
// cumulative, but they are never the round an exit decides on, adjudicates,
// confirms with, or stops on as an incomplete round. Epoch 1 — and every
// record written before epochs existed — has no boundary, so the view is
// every round and the history is empty.
function currentEpochView(epochBoundary, runRecord, stage, rounds, retainedRounds) {
  // The same boundary run-record.mjs admits rounds against (lib/directives.mjs).
  const start = epochBoundary(runRecord, stage);
  const latest = [...(runRecord.stage_transitions ?? [])].reverse().find((t) => t?.stage === stage && t.epoch)?.epoch ?? null;
  const inEpoch = (round) => round.round > start;
  return {
    epoch: start > 0 ? { number: latest.number, first_round: start + 1 } : null,
    rounds: rounds.filter(inEpoch),
    retained: retainedRounds.filter(inEpoch),
    history: start > 0
      ? {
          reopened: true,
          maxRound: rounds.reduce((max, round) => Math.max(max, round.round), 0),
          completeRounds: retainedRounds.filter((round) => !inEpoch(round) && round.status === "complete").length,
        }
      : EMPTY_HISTORY,
  };
}

// `cap` is the stage's effective ceiling: the resolved cap, or the higher
// ceiling lib/cap-authorizations.mjs derives from authorized over-cap rounds.
//
// `rounds` is the stage's CURRENT-EPOCH view (currentEpochView, below) —
// every decision here is made on it alone. `history` carries the cumulative
// facts an earlier epoch still contributes: its highest round (cap,
// numbering) and its retained complete rounds (the min_rounds floor,
// rounds_counted). Without a reopened epoch the view is every round and the
// history is empty, so the verdict is exactly what it always was.
function computeVerdict({ stage, rounds, convergence, cap, minRounds, currentHead, ancestryOpts, ledger = null, history = EMPTY_HISTORY }) {
  const { withAncestry, retained } = ancestryRetainedRounds(rounds, currentHead, ancestryOpts);

  // An incomplete round (capped/finder_unavailable or
  // capped/breadth_exhausted) with NO recorded reviewedHead at all — a
  // slot_failures entry is permitted to omit `head` — must still be
  // retained: its terminal nature is inherent to the exhausted slot
  // itself, never contingent on comparing a head that does not exist.
  // Shepherd-stage cloud finding (round 3), confirmed: `ancestry === true`
  // alone excluded it (reviewedHead null always computes ancestry
  // "unknown"), so the round-2 "any incomplete round anywhere in retained
  // is immediately terminal" check never even saw it, and the trajectory
  // fell through to continue/no_rounds_yet below the cap instead of the
  // recorded terminal outcome. Scoped narrowly to reviewedHead === null
  // specifically (not "any unknown ancestry") — a round that DOES carry a
  // head but whose ancestry could not be verified (no --heads/--repo-root
  // supplied at all) stays correctly excluded, unchanged from before.
  // (retained/withAncestry now come from the shared ancestryRetainedRounds
  // helper above, which already applies exactly this rule.)

  const maxRoundNumber = withAncestry.reduce((m, r) => Math.max(m, r.round), history.maxRound);
  const capReached = maxRoundNumber >= cap;
  const latest = retained.length > 0 ? retained[retained.length - 1] : null;
  const isCurrentHeadRound = !!latest && latest.reviewedHead === currentHead;

  // rounds_counted is the count of COMPLETE logical rounds only — an
  // incomplete attempt (finder_unavailable / breadth_exhausted) counts no
  // logical round at all (exit-computation spec: "no logical round is
  // counted"). `retained` (and `latest` from it) still needs to include an
  // incomplete round so the incomplete-current-head-round check above can
  // find it; only the REPORTED metric excludes it.
  //
  // "Every substitution SHALL be recorded and disclosed" is unconditional
  // (exit-computation spec "Logical rounds require every configured
  // finder") — the "fallback substitutes for a blocked primary" scenario
  // explicitly covers a round that COMPLETES via a substitution, not only
  // a terminal/incomplete one. Post-merge cloud review, confirmed: only
  // the capped/finder_unavailable|breadth_exhausted branch below ever
  // carried `substitutions` on the returned verdict; every ordinary
  // continue/converged/capped-clean verdict dropped it entirely, even
  // though `fallback-substitutes-for-primary`'s own fixture exercises
  // exactly this case. Aggregated onto `base` once so every verdict below
  // inherits it via `...base`, as is the split-candidate diagnostic below.
  //
  // The split-candidate diagnostic rides on EVERY verdict that has an
  // adjudicated latest round to read — `capped` above all (a blocker report
  // that can only say "cap reached" is exactly what #747 exists to fix), but
  // `continue` and `diverging` too, so a session can propose the split at
  // round 2 instead of at the cap. It is computed from `latest` only when
  // that round is complete: an incomplete round (finder_unavailable /
  // breadth_exhausted) has no adjudication, so its findings carry no
  // adjudicated priority and nothing about concentration could be true or
  // false of it. Absent rather than false in that case — a reader must be
  // able to tell "no signal was computable" from "the signal is negative".
  // Suppressed once ANY retained round is incomplete (review round 1,
  // confirmed): the branch below terminalizes a finder exhaustion on the
  // grounds that "no later round is legal" after it, so a candidate computed
  // from such a later round would advertise evidence drawn from a round the
  // same verdict is about to declare illegal. Absent, not false — a reader
  // must still be able to tell "no signal was computable" from "the signal is
  // negative".
  const trajectoryIsComplete = retained.every((r) => r.status === "complete");
  // Also suppressed when the cap was reached but the round that reached it is
  // not the retained current-head round (cloud review, confirmed): that
  // verdict returns `capped`/`invalidated` precisely because the final
  // permitted round cannot be trusted, and `latest` is then an EARLIER round.
  // Attaching its candidate would let one verdict recommend splitting on
  // round 2's evidence while declaring round 3 untrustworthy.
  const capRoundIsTrusted = !capReached || (!!latest && isCurrentHeadRound && latest.round === maxRoundNumber);
  const splitCandidate =
    trajectoryIsComplete && capRoundIsTrusted && latest && latest.status === "complete"
      ? computeSplitCandidate(retained, retained.indexOf(latest), ledger)
      : null;

  const base = {
    stage,
    rounds_counted: history.completeRounds + retained.filter((r) => r.status === "complete").length,
    next_round: null,
    substitutions: retained.flatMap((r) => r.substitutions || []),
    ...(retained.some((r) => r.shortfall) ? { shortfalls: retained.filter((r) => r.shortfall).map((r) => r.shortfall) } : {}),
    ...(splitCandidate ? { split_candidate: splitCandidate } : {}),
  };

  // ANY incomplete round (finder_unavailable / breadth_exhausted) among the
  // retained trajectory is always terminal — "no later round is legal" once
  // a slot's retry and full fallback chain are exhausted (exit-computation
  // spec "Logical rounds require every configured finder"), independent of
  // whether the round-number ceiling was also reached, and independent of
  // whether it happens to be `latest` by round number. Checking only
  // `latest` (review round 2, confirmed) let a malformed or resumed
  // trajectory bypass an earlier exhaustion entirely whenever a LATER,
  // complete round also exists — re-dispatching a round at all after an
  // exhaustion is itself illegal, so its presence must never let the
  // exhaustion be silently overridden.
  const firstIncomplete = retained.find((r) => r.status !== "complete");
  if (firstIncomplete) {
    // The blocker report a human escalation needs names WHICH slot and
    // what was already tried, not just the generic reason — review round
    // 3 (P2, confirmed): this terminal verdict previously dropped
    // `unresolvedSlot`/`substitutions` entirely.
    return {
      ...base,
      outcome: "capped",
      reason: firstIncomplete.status.replace("capped/", ""),
      action: "escalate",
      unresolved_slot: firstIncomplete.unresolvedSlot,
      incomplete_round: firstIncomplete.round,
      substitutions: firstIncomplete.substitutions,
    };
  }

  if (capReached) {
    // A reopened epoch with no fresh round at the cap: the earlier epoch's
    // clean rounds cannot advance it, and no further round is admitted
    // without an authorization (a directive's extend-cap) lifting the ceiling.
    if (!latest && history.reopened) return { ...base, outcome: "capped", reason: "epoch_unreviewed", action: "escalate" };
    // The spec requires the FINAL PERMITTED ROUND ITSELF to review the
    // current head — not merely "some retained round does." If the round
    // actually at/beyond the cap (maxRoundNumber) got excluded from
    // `retained` (ancestry false/unknown) while an EARLIER round coincides
    // with currentHead, `latest` would point at that earlier round instead
    // — review round 2, confirmed: this must be invalidated/escalate, never
    // treated as if the earlier round were the qualifying final one.
    if (!latest || !isCurrentHeadRound || latest.round !== maxRoundNumber) {
      return { ...base, outcome: "capped", reason: "invalidated", action: "escalate" };
    }
    if (gatingFindings(latest).length === 0) {
      return { ...base, outcome: "capped", reason: "clean", action: "advance" };
    }
    return { ...base, outcome: "capped", reason: "findings_remain", action: "escalate" };
  }

  if (isCurrentHeadRound && latest.status === "complete") {
    const currentIndex = retained.indexOf(latest);
    const ctx = { currentRound: latest, retainedRoundsAsc: retained, currentIndex };
    const divergingEval = evalExpr(convergence.diverging, ctx);
    if (divergingEval.overall) {
      const hitName = divergingEval.results.find((r) => r.hit)?.name;
      // No next_round: `diverging` is an escalating outcome exactly like
      // `capped`/`converged` (neither of which sets one either, both
      // inheriting base.next_round === null) — a session must choose
      // delete/restructure/split/genuinely-in-scope before any further round is
      // legitimate, per AGENTS.md's round-2 checkpoint discipline; which of
      // those a fix disposition actually satisfies is the session's
      // judgement to record (issue #636's own "Out of scope" section), not
      // this script's to arbitrate from a free-text adjudication reason.
      // Shepherd-stage cloud finding, confirmed: handing back a concrete
      // next_round here, alongside an action string that names "fix" as one
      // of three options, reads as authorizing an automated continue —
      // exactly the self-feeding loop `diverging` exists to interrupt.
      return { ...base, outcome: "diverging", reason: hitName, action: "fix-delete-restructure-or-split" };
    }

    // base.rounds_counted (COMPLETE rounds only), not retained.length (which
    // still includes an incomplete finder_unavailable/breadth_exhausted
    // attempt kept in `retained` so the incomplete-current-head check above
    // can find it) — challenge round 3, confirmed: using the raw retained
    // count let one real complete round plus one stale incomplete attempt
    // satisfy min_rounds = 2.
    if (gatingFindings(latest).length === 0) {
      const convergedEval = evalExpr(convergence.converged, ctx);
      if (convergedEval.overall) {
        const isEmptyRound = latest.findings.length === 0;
        if (isEmptyRound) {
          // The empty-round shortcut: a round with NO findings at all ends
          // the stage by itself, but only once min_rounds has been met —
          // min_rounds constrains this exit alone (AGENTS.md "min_rounds
          // constrains the empty-round exit alone and needs no separate
          // check on the other two").
          if (base.rounds_counted >= minRounds) {
            return { ...base, outcome: "converged", reason: "empty_round", action: "advance" };
          }
        }
        // Every other clean round — nonempty, or empty but below the floor —
        // converges on the two-consecutive rule. An empty round below
        // min_rounds used to return `continue` here without consulting the
        // previous round, so two consecutive clean rounds failed to converge
        // whenever the floor exceeded 2 (harmon-devkit#1240 challenge round 2;
        // AGENTS.md: "Those rounds may be empty", "min_rounds constrains the
        // empty-round exit alone").
        // A clean round that does not take the empty-round exit
        // needs a SECOND CONSECUTIVE clean round to converge — AGENTS.md
        // "ends when two consecutive rounds adjudicate to zero P0 and
        // zero P1 findings", and explicitly NOT via min_rounds ("min_rounds
        // only governs the empty-round shortcut"). Post-merge cloud
        // review, confirmed: this branch previously let ANY round satisfy
        // convergence the moment rounds_counted >= minRounds, so with the
        // common min_rounds = 1, a single nonempty all-P2 round converged
        // immediately — never checking whether an earlier round was also
        // clean.
        // Array-adjacent, not round-number-adjacent, was wrong: if an
        // intervening round was excluded from `retained` (ancestry
        // incomparable/unknown), the array's previous ELEMENT is an
        // earlier, non-consecutive round — e.g. retained = [round 1,
        // round 3] with round 2 excluded, where round 1 is clean but is
        // not round 3's immediate predecessor. That still let round 3
        // converge on a confirmation that never actually happened.
        // Shepherd-stage cloud finding, confirmed: require the array
        // neighbor's OWN round number to be exactly one less, not merely
        // its array position.
        const previous = currentIndex > 0 ? retained[currentIndex - 1] : null;
        const previousClean = previous && previous.round === latest.round - 1 && previous.status === "complete" && gatingFindings(previous).length === 0;
        if (previousClean) {
          return { ...base, outcome: "converged", reason: "predicates_satisfied", action: "advance" };
        }
      }
    }
  }

  if (!latest && history.reopened) return { ...base, outcome: "continue", reason: "no_rounds_in_epoch", action: "dispatch", next_round: maxRoundNumber + 1 };
  if (!latest) return { ...base, outcome: "continue", reason: "no_rounds_yet", action: "dispatch", next_round: maxRoundNumber + 1 };
  if (!isCurrentHeadRound) return { ...base, outcome: "continue", reason: "invalidated", action: "dispatch", next_round: maxRoundNumber + 1 };
  return { ...base, outcome: "continue", reason: "below_threshold", action: "dispatch", next_round: maxRoundNumber + 1 };
}

// ---------------------------------------------------------------------------
// Integration stage (harmon-devkit#1272)
// ---------------------------------------------------------------------------
//
// The integration exit is computed from the integration adjudication record
// and the integrator passes it adjudicates — never from the confidence-stage
// machinery above, which this path does not call and cannot change. The
// policy is AGENTS.md § "Integration convergence" / "Integration fixing
// ceiling" and the integration checkpoint (harmon-init#1521):
//
// - A COMPLETED cycle is a round whose integrator pass reports a non-null,
//   non-carried codex_cycle with a terminal exit (0 clean, 10 findings). A
//   carry adds no cycle; an incomplete attempt or a retry is not a completed
//   cycle; a round repeating the latest cycle ordinal (a re-dispatch after
//   settling) folds into that cycle. Exempt cycles count like any other.
// - A cycle is CLEAN when it adjudicates to zero P0/P1 (P2-only is clean). A
//   confirmed P0/P1 adjudicated in ANY integration round — a late human
//   review included — breaks the clean streak.
// - `converged`: two consecutive clean cycles, counted across whatever heads
//   remediation pushes moved them to. This is the fixing ceiling: no further
//   remediation push for P2s.
// - `diverging`: the tell — a nonempty cycle at ordinal 2 or later whose
//   every finding records checkpoint.attacks_remediation. A remediation push
//   after a tell cycle is accepted only when that cycle recorded a delete or
//   restructure remedy and nothing it kept (`retain`); otherwise the record is
//   indeterminate.
// - A REMEDIATION PUSH is what the run record says it is, never what a
//   cycle's `charged` flag suggests (harmon-devkit#1386): the integration
//   transition that re-enters integration after a push records
//   `remediation: {head, findings}`. A head move with no such record — a
//   server-side catch-up — is never a remediation push. A push is placed in
//   time by its re-entry's entered_at and judged by the rounds whose
//   settled_at precedes it (and that reviewed another head). Its head must
//   be accounted for: reviewed or carried, or superseded by a catch-up's
//   review, before the next push. After the latest cycle before it
//   closed a clean streak of two (the fixing ceiling), every fix push is
//   refused (indeterminate): a confirmed P0/P1 would have broken the streak,
//   so none is outstanding. A carry may attest only a pure base reconciliation (a push
//   with no findings). Every integration re-entry owes its own record; with
//   review history to classify, an unrecorded one is indeterminate.
// - `capped`: the clean streak is broken and the charged cycles have reached
//   the integration cap. `continue` otherwise; a single clean cycle is
//   `continue`/`last_cycle_clean`, because one terminal clean cycle with every
//   finding settled ends the stage through the readiness gate, not through
//   this exit. The engine never tries to prove a P0/P1 was answered by a fix
//   push; settling one is the readiness gate's existing conditions.

const INTEGRATION_PASS_NAME = /^integration-r([1-9][0-9]*)(?:-[a-z0-9-]+)?$/;
const PUSH_REMEDIES = ["delete", "restructure"];
const TELL_REMEDIES = ["delete", "restructure", "stop-and-file"];

function integrationIndeterminate(message, code) {
  const err = new ExitIndeterminate(message);
  err.code = code;
  return err;
}

function isGatingEntry(entry) {
  return entry.adjudicated_priority === "P0" || entry.adjudicated_priority === "P1";
}

// Loads and validates the integration half of a run directory: one
// integrator pass per round (stage integration accepts exactly one --pass),
// each schema- and run-bound, and each adjudication validated against its
// own pass. Returns the rounds in ascending order.
function validatedIntegrationPasses(runDir, validatorPath = DEFAULT_VALIDATOR, receiptsPartial = false) {
  const { runRecord } = runDir;
  receiptTransitions(runRecord, receiptsPartial);
  validatePassDigests(runRecord.receipts ?? [], runDir.passes);
  if (typeof runRecord.run_id !== "string" || !runRecord.run_id) {
    throw integrationIndeterminate("run.json has no run_id — cannot bind any integrator pass to an active run identity", "run-unbound");
  }
  const byRound = new Map();
  const roundOf = (n) => {
    if (!byRound.has(n)) byRound.set(n, { round: n, pass: null, adjudication: null });
    return byRound.get(n);
  };
  for (const p of runDir.passes) {
    const match = INTEGRATION_PASS_NAME.exec(p.name);
    if (!match || p.envelope.role !== "integrator") continue;
    const round = Number(match[1]);
    const entry = roundOf(round);
    if (entry.pass) {
      throw integrationIndeterminate(`integration round ${round} has more than one integrator pass (${entry.pass.name}, ${p.name})`, "duplicate-pass");
    }
    const check = validatePassSchema(validatorPath, p.file, { runId: runRecord.run_id, initiatedBy: runRecord.initiated_by });
    if (!check.ok) throw integrationIndeterminate(`integrator pass ${p.name} is invalid: ${check.message}`, "invalid-pass");
    if (p.envelope.payload?.integration_round !== round) {
      throw integrationIndeterminate(`integrator pass ${p.name} reports integration_round ${p.envelope.payload?.integration_round}, not ${round}`, "invalid-pass");
    }
    entry.pass = p;
  }
  for (const a of runDir.adjudications) {
    if (a.doc?.stage !== "integration") continue;
    const entry = roundOf(a.doc.round);
    if (entry.adjudication) {
      throw integrationIndeterminate(`integration round ${a.doc.round} has more than one adjudication document`, "duplicate-adjudication");
    }
    if (!entry.pass) {
      throw integrationIndeterminate(`adjudication ${a.name} has no integrator pass for integration round ${a.doc.round}`, "adjudication-without-pass");
    }
    const check = validateAdjudicationSchema(validatorPath, a.file, [entry.pass.file]);
    if (!check.ok) throw integrationIndeterminate(`adjudication ${a.name} is invalid: ${check.message}`, "invalid-adjudication");
    entry.adjudication = a;
  }
  return [...byRound.values()].sort((x, y) => x.round - y.round);
}

async function loadIntegrationRounds(runDir, validatorPath, receiptsPartial = false) {
  const { runRecord } = runDir;
  const rounds = validatedIntegrationPasses(runDir, validatorPath, receiptsPartial);
  const { checkerCycleHistory } = await import("./lib/checker-cycle-history.mjs");
  let history;
  try { history = checkerCycleHistory(runRecord, runDir.directory); }
  catch (error) { throw integrationIndeterminate(error.message, "checker-history-invalid"); }
  // The initial checker observation is not a role pass and consumes no
  // dispatched integration round. Its cycle ordinal remains exactly one.
  return [...history.map((receipt) => ({ round: null, checker: receipt, adjudication: null })), ...rounds];
}

// Reads the explicit remediation-push records (harmon-devkit#1386) from the
// run record's own stage_transitions: every integration entry after the first
// is one integration -> implement -> integration loop (the count
// readiness-gate.sh holds against --remediation-cap), and the loop's push is
// recorded on that re-entry. A loop without the record is counted, not
// guessed at. A push may also answer a challenge or review finding deferred
// to integration, so those stages' adjudications are indexed by id too.
function canonical(value) {
  if (value === null || typeof value !== 'object') return JSON.stringify(value);
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`;
  return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${canonical(value[key])}`).join(',')}}`;
}

// Admissions are retained through the writer's existing no-clobber ruling
// store.  Unlike a digest embedded in run.json, an admission remains visible
// when the mutable projection (or its reference) is deleted or rehashed.
function retainedPreCycleAdmissions(runRecord, dir) {
  const admissions = new Map();
  const rulings = path.join(dir, 'rulings');
  for (const name of existsSync(rulings) ? readdirSync(rulings) : []) {
    if (!/^[0-9a-f]{64}$/.test(name)) continue;
    const file = path.join(rulings, name);
    const bytes = readFileSync(file);
    if (createHash('sha256').update(bytes).digest('hex') !== name) throw integrationIndeterminate('pre-cycle admission ruling digest does not match', 'pre-cycle-admission-tampered');
    let admission;
    try { admission = JSON.parse(bytes); } catch { continue; }
    if (admission?.kind !== 'pre-cycle-remediation-admission') continue;
    if (admission?.schema !== 1 || admission?.kind !== 'pre-cycle-remediation-admission' || admission?.run_id !== runRecord.run_id ||
        !Number.isSafeInteger(admission?.transition_index) || !/^[0-9a-f]{40}$/.test(admission?.remediation_head ?? '') || !Array.isArray(admission?.findings) || admission.findings.length === 0) {
      throw integrationIndeterminate('pre-cycle admission ruling is malformed or belongs to another run', 'pre-cycle-admission-malformed');
    }
    if (admissions.has(name)) throw integrationIndeterminate('pre-cycle admission is retained more than once', 'pre-cycle-admission-duplicate');
    admissions.set(name, admission);
  }
  return admissions;
}

function firstRetainedReservation(runRecord, dir) {
  const rulings = path.join(dir, 'rulings');
  const times = [];
  for (const name of existsSync(rulings) ? readdirSync(rulings) : []) {
    if (!/^[0-9a-f]{64}$/.test(name)) continue;
    let authority;
    try { authority = JSON.parse(readFileSync(path.join(rulings, name))); } catch { continue; }
    const snapshot = authority?.snapshot;
    if (authority?.schema === 1 && authority?.kind === 'reserve' && snapshot?.run_id === runRecord.run_id &&
        typeof snapshot.reserved_at === 'string' && Number.isFinite(Date.parse(snapshot.reserved_at))) times.push(Date.parse(snapshot.reserved_at));
  }
  return times.length === 0 ? null : Math.min(...times);
}

// A repair is an owner intervention, never an edit to stage history. Re-prove
// it on every read, using the pass receipts on either side of this exact loop.
// Looking up a head or finding anywhere in the run would let a later push
// explain an earlier gap.
const RECOVERY_PREFIX = "remediation-recovery v1 ";

function recoveredRemediations(record, rounds) {
  const recovered = new Map();
  for (const entry of record.interventions ?? []) {
    if (!entry?.note?.startsWith(RECOVERY_PREFIX)) continue;
    const refuse = (reason) => {
      throw integrationIndeterminate(`invalid remediation recovery: ${reason}`, "remediation-recovery-invalid");
    };
    let repair;
    try { repair = JSON.parse(entry.note.slice(RECOVERY_PREFIX.length)); }
    catch { refuse("malformed record"); }
    const { index, head, findings } = repair ?? {};
    const stages = record.stage_transitions ?? [];
    const target = stages[index];
    const integrations = stages.flatMap((t, i) => t?.stage === "integration" ? [i] : []);
    const visit = integrations.indexOf(index);
    if (entry.kind !== "other" || visit < 1 || target.remediation !== undefined || recovered.has(index)) {
      refuse("expected one missing remediation at the specified re-entry index");
    }

    const receipts = record.receipts ?? [];
    const visits = receipts.flatMap((r, i) => r.kind === "transition" && r.stage === "integration" ? [i] : []);
    const start = visits[visit];
    const previous = visits[visit - 1];
    const prior = integrations[visit - 1];
    const between = receipts.slice(previous + 1, start);
    // A return can go through verify and security. Match the entire path,
    // but collect findings only until the preceding integration visit ends.
    const path = between.filter((r) => r.kind === "transition");
    if (receipts[start]?.entered_at !== target.entered_at ||
        receipts[previous]?.entered_at !== stages[prior].entered_at ||
        path[0]?.stage !== "implement" || path.length !== index - prior - 1 ||
        path.some((r, i) => r.stage !== stages[prior + 1 + i].stage ||
          r.entered_at !== stages[prior + 1 + i].entered_at)) refuse("transition receipts do not match the loop");

    const passes = new Map(rounds.filter((r) => r.pass).map((r) => [r.pass.name, r]));
    const before = between.slice(0, between.indexOf(path[0])).map((r) => r.kind === "pass" && passes.get(r.file));
    const after = passes.get(receipts[start + 1]?.file);
    const completed = (r) => r?.pass?.envelope.status === "completed" &&
      !integrationCycle(r)?.carried && [0, 10].includes(integrationCycle(r)?.exit_code) &&
      roundHead(r) === r.pass.envelope.head;
    if (receipts[start + 1]?.kind !== "pass" || !completed(after) || roundHead(after) !== head ||
        !(settledAt(after) > realInstant(target.entered_at) && settledAt(after) <= realInstant(entry.at)) ||
        (stages[index + 1] && settledAt(after) > realInstant(stages[index + 1].entered_at))) {
      refuse("head must match the first completed review of the re-entry");
    }
    if (!before.length || before.some((r) => !completed(r) || r.round >= after.round ||
        integrationCycle(r).cycle >= integrationCycle(after).cycle || roundHead(r) === head ||
        settledAt(r) < realInstant(stages[prior].entered_at) || settledAt(r) > realInstant(stages[prior + 1].entered_at) ||
        (!r.adjudication && r.pass.envelope.payload.findings.length))) {
      refuse("missing or inconsistent preceding review evidence");
    }
    const fixed = before.flatMap((r) => (r.adjudication?.doc.adjudications ?? [])
      .filter((e) => ["fix", "restructure", "delete"].includes(e.disposition)).map((e) => e.finding_id));
    if (!Array.isArray(findings) || !fixed.length || findings.length !== fixed.length ||
        new Set(findings).size !== findings.length || fixed.some((id) => !findings.includes(id))) {
      refuse("finding ids must match the preceding integration fixes");
    }
    recovered.set(index, { head, findings });
  }
  return recovered;
}

function loadRemediationPushes(runRecord, rounds, adjudications = [], dir = null, integrationCap = null, requiresCodex = integrationCap !== 0) {
  const transitions = runRecord.stage_transitions ?? [];
  if (!Array.isArray(transitions)) {
    throw integrationIndeterminate("run.json's stage_transitions is present but not an array — remediation pushes cannot be read", "remediation-malformed");
  }
  const pushes = [];
  const recovered = recoveredRemediations(runRecord, rounds);
  const preCycles = [];
  const admissions = dir ? retainedPreCycleAdmissions(runRecord, dir) : new Map();
  // A disabled or optional Codex finder has no cycle to reserve. Its narrow
  // pre-cycle recovery still retains and validates the authenticated finding,
  // but cannot owe evidence from a reviewer the resolved policy does not
  // require.
  const firstReservation = admissions.size > 0 && requiresCodex
    ? firstRetainedReservation(runRecord, dir)
    : null;
  const usedAdmissions = new Set();
  let unrecorded = 0;
  let lastIntegrationTransition = null;
  for (const [index, t] of transitions.entries()) {
    const priorIntegrationEntry = lastIntegrationTransition;
    const reentry = t?.stage === "integration" && priorIntegrationEntry !== null;
    if (t?.stage === "integration") lastIntegrationTransition = t;
    const rem = recovered.has(index) ? recovered.get(index) : t?.remediation;
    if (rem === undefined) {
      if (reentry) unrecorded++;
      continue;
    }
    if (!reentry) {
      throw integrationIndeterminate(`stage_transitions[${index}] records a remediation push, but only an integration re-entry can`, "remediation-misplaced");
    }
    const wellFormed =
      rem !== null && typeof rem === "object" && typeof rem.head === "string" && /^[0-9a-f]{40}$/.test(rem.head) &&
      Array.isArray(rem.findings) && rem.findings.every((id) => typeof id === "string" && id !== "");
    if (!wellFormed) {
      throw integrationIndeterminate(`stage_transitions[${index}].remediation is not {head: <40-hex>, findings: [<finding id>, …]}`, "remediation-malformed");
    }
    const at = typeof t.entered_at === "string" ? Date.parse(t.entered_at) : NaN;
    if (Number.isNaN(at)) {
      throw integrationIndeterminate(`stage_transitions[${index}] records a remediation push without a readable entered_at — the push cannot be placed in time`, "remediation-malformed");
    }
    pushes.push({ index, head: rem.head, findings: rem.findings, at });
    if (rem.pre_cycle !== undefined) {
      if (rem.findings.length !== 0) {
        throw integrationIndeterminate(`stage_transitions[${index}] mixes pre-cycle evidence with ordinary adjudicated remediation ids`, "pre-cycle-mixed-remediation");
      }
      const digest = rem.pre_cycle?.admission_digest;
      const admission = admissions.get(digest);
      if (!admission || admission.transition_index !== index || admission.remediation_head !== rem.head || canonical(admission.findings) !== canonical(rem.pre_cycle?.findings)) {
        throw integrationIndeterminate(`stage_transitions[${index}] has no matching independently retained pre-cycle admission`, 'pre-cycle-admission-missing');
      }
      const integrationEnteredAt = realInstant(priorIntegrationEntry?.entered_at);
      if (integrationEnteredAt === null) {
        throw integrationIndeterminate(`stage_transitions[${index}] has pre-cycle remediation whose preceding integration entry lacks a readable entered_at`, "remediation-malformed");
      }
      usedAdmissions.add(digest);
      for (const evidence of admission.findings) preCycles.push({ index, head: rem.head, at, evidence, firstReservation, integrationEnteredAt });
    }
  }
  if (dir) for (const [digest] of admissions) if (!usedAdmissions.has(digest)) throw integrationIndeterminate('a retained pre-cycle admission has no matching mutable projection', 'pre-cycle-admission-missing');
  const confidence = new Map();
  for (const a of adjudications) {
    if (a.doc?.stage !== "challenge" && a.doc?.stage !== "review") continue;
    for (const e of Array.isArray(a.doc.adjudications) ? a.doc.adjudications : []) confidence.set(e.finding_id, e);
  }
  return { pushes, preCycles, unrecorded, confidence };
}

function preCycleDigest(evidence, previous) {
  const value = {
    adjudicated_priority: evidence.adjudicated_priority,
    finding_id: evidence.finding_id,
    original_priority: evidence.original_priority,
    source: evidence.source,
    verification: evidence.verification,
    prev_digest: previous,
  };
  const canonical = (item) => {
    if (item === null || typeof item !== "object") return JSON.stringify(item);
    if (Array.isArray(item)) return `[${item.map(canonical).join(",")}]`;
    return `{${Object.keys(item).sort().map((key) => `${JSON.stringify(key)}:${canonical(item[key])}`).join(",")}}`;
  };
  return createHash("sha256").update(canonical(value), "utf8").digest("hex");
}

// Validate the narrow before-cycle recovery evidence without turning it into
// a fictional integrator receipt. The writer authenticated the source comment
// and its reply while recording; this reader proves the retained, chained
// bytes bind the recorded remediation head and, when Codex is required,
// the exact head that cycle 1 subsequently reviewed.
function validatePreCycleEvidence(preCycles, cycles, requiresCodex = true) {
  if (preCycles.length === 0) return;
  const first = cycles.at(0) ?? null;
  if (requiresCodex && first && first.cycle !== 1) {
    throw integrationIndeterminate("pre-cycle remediation evidence exists but no genuine first completed Codex cycle can bind its verified fix", "pre-cycle-missing-cycle");
  }
  let previous = "genesis";
  const ids = new Set();
  for (const { index, head, at, evidence, firstReservation = null, integrationEnteredAt } of preCycles) {
    if (typeof integrationEnteredAt !== "number" || !Number.isFinite(integrationEnteredAt)) {
      throw integrationIndeterminate(`pre-cycle remediation at stage_transitions[${index}] has no valid integration entry timestamp`, "remediation-malformed");
    }
    const source = evidence?.source;
    const verification = evidence?.verification;
    if (!evidence || typeof evidence !== "object" || !source || !verification ||
        !/^pre-cycle-[a-z0-9][a-z0-9-]*-[1-9][0-9]*$/.test(evidence.finding_id ?? "") ||
        !["P0", "P1"].includes(evidence.original_priority) ||
        evidence.adjudicated_priority !== evidence.original_priority ||
        !/^[0-9a-f]{40}$/.test(source.head ?? "") || !/^[0-9a-f]{40}$/.test(verification.head ?? "") ||
        !/^sha256:[0-9a-f]{64}$/.test(source.body_digest ?? "") || !/^sha256:[0-9a-f]{64}$/.test(verification.body_digest ?? "") ||
        !Number.isSafeInteger(source.comment_id) || source.comment_id < 1 || !Number.isSafeInteger(source.author_actor_id) || source.author_actor_id < 1 ||
        !Number.isSafeInteger(verification.reply_id) || verification.reply_id < 1 || !Number.isSafeInteger(verification.author_actor_id) || verification.author_actor_id < 1) {
      throw integrationIndeterminate(`pre-cycle remediation at stage_transitions[${index}] is malformed`, "pre-cycle-malformed");
    }
    if (ids.has(evidence.finding_id)) throw integrationIndeterminate(`pre-cycle finding ${evidence.finding_id} is retained more than once`, "pre-cycle-duplicate");
    ids.add(evidence.finding_id);
    if (evidence.seq !== ids.size - 1 || evidence.prev_digest !== previous || evidence.digest !== preCycleDigest(evidence, previous)) {
      throw integrationIndeterminate(`pre-cycle remediation at stage_transitions[${index}] has altered or non-contiguous retained evidence`, "pre-cycle-tampered");
    }
    previous = evidence.digest;
    const sourceCreatedAt = realInstant(source.created_at);
    const sourceUpdatedAt = realInstant(source.updated_at);
    const verificationCreatedAt = realInstant(verification.created_at);
    const verifiedAt = realInstant(verification.updated_at);
    // Bounding source.created_at and verification.created_at to >= integrationEnteredAt
    // also bounds source.updated_at and verification.updated_at because
    // sourceCreatedAt <= sourceUpdatedAt and verificationCreatedAt <= verifiedAt are enforced below.
    if (source.head === verification.head || verification.head !== head || sourceCreatedAt === null || sourceUpdatedAt === null || verificationCreatedAt === null || verifiedAt === null ||
        !(sourceCreatedAt <= sourceUpdatedAt && verificationCreatedAt <= verifiedAt && sourceUpdatedAt <= verifiedAt && verifiedAt <= at &&
          integrationEnteredAt <= sourceCreatedAt && integrationEnteredAt <= verificationCreatedAt &&
          (firstReservation === null || verifiedAt < firstReservation))) {
      throw integrationIndeterminate(`pre-cycle remediation at stage_transitions[${index}] has invalid finding/fix chronology`, "pre-cycle-chronology");
    }
    if (requiresCodex && first && firstReservation === null) {
      throw integrationIndeterminate('pre-cycle admission has no independently retained first review reservation', 'pre-cycle-reservation-missing');
    }
    if (requiresCodex && first && (first.head !== verification.head || !(at < first.settled_at))) {
      throw integrationIndeterminate(`pre-cycle remediation at stage_transitions[${index}] is not covered by clean cycle 1 on its verified fix head`, "pre-cycle-wrong-head");
    }
  }
}

// Any late round folded into an existing cycle — a round with no completed
// cycle of its own, or a same-ordinal re-dispatch — contributes only its
// adjudicated P0/P1 entries, which make the cycle gating; its P2/P3 entries
// never change whether the cycle is clean or a tell (#1272 review rounds 1-3).
function foldLateRound(cycle, entries) {
  const gating = entries.filter(isGatingEntry);
  cycle.entries.push(...gating);
  if (gating.length > 0) cycle.clean = false;
}

// Assembles completed cycles from integration rounds in order (the rules in
// the section comment above), plus the review history: every head a new
// completed cycle reviewed or a carry attested, with the round that did it.
function assembleIntegrationCycles(rounds, accounting, settlements) {
  const cycles = [];
  const reviewed = [];
  let streak = 0;
  let ordinal = 0;
  let awaiting = null;
  for (const r of rounds) {
    const findings = r.checker ? [] : r.pass.envelope.payload?.findings ?? [];
    if (!r.adjudication && findings.length > 0) {
      // Only the latest round may still be awaiting its adjudication; an
      // unadjudicated round behind an adjudicated one is a gap in the record.
      awaiting = r.round;
      continue;
    }
    if (awaiting !== null) {
      throw integrationIndeterminate(`integration round ${awaiting} has findings but no adjudication, yet a later round ${r.round} exists`, "unadjudicated-round");
    }
    const entries = r.adjudication ? r.adjudication.doc.adjudications : [];
    const roundGating = entries.some(isGatingEntry);
    const cc = integrationCycle(r);
    // Over EVERY pass carrying a cycle, completed or not: ordinals run 1, 2,
    // 3, …; a carry or a retry repeats the current one, a new one is exactly
    // the next, so no cycle is ever missing from the record.
    if (cc !== null) {
      const spentGap = settlements.hasGap(ordinal, cc.cycle,
        new Date(settledAt(r)).toISOString());
      if (cc.cycle !== ordinal && cc.cycle !== ordinal + 1 && !spentGap) {
        throw integrationIndeterminate(`integration round ${r.round} reports cycle ${cc.cycle} after cycle ${ordinal} — cycle ordinals run 1, 2, 3, … with a carry or retry repeating the current one`, "cycle-sequence");
      }
      // Even a timeout advances the ordinal. A later completion of this
      // same cycle will no longer see the settlement gap.
      if (spentGap) streak = 0;
      ordinal = cc.cycle;
    }
    const completed = cc !== null && !cc.carried && (cc.exit_code === 0 || cc.exit_code === 10);
    const latest = cycles.at(-1);
    if (cc?.carried) reviewed.push({ head: cc.head, kind: "carry", at: settledAt(r) });
    else if (completed && cc.cycle !== latest?.cycle) reviewed.push({ head: cc.head, kind: "cycle", at: settledAt(r) });
    if (!completed) {
      // No cycle of its own: a cap-0 pass, a carried head, an incomplete
      // attempt. It folds into the latest completed cycle; before any, it
      // only breaks the streak.
      if (latest) foldLateRound(latest, entries);
      if (roundGating) streak = 0;
      continue;
    }
    const { charged, exempt } = accounting(cc);
    if (latest && cc.cycle === latest.cycle) {
      if (cc.head !== latest.head) {
        throw integrationIndeterminate(`integration round ${r.round} reports cycle ${cc.cycle} on ${cc.head}, but that cycle reviewed ${latest.head}`, "cycle-regression");
      }
      latest.charged = charged;
      latest.exempt = exempt;
      if (!r.checker) latest.rounds.push(r.round);
      foldLateRound(latest, entries);
      if (roundGating) streak = 0;
      continue;
    }
    // Spent ordinals are not earlier reviews whose remediation a finding can
    // attack. The schema separately requires checkpoints from integration round 2.
    if (cc.cycle >= 2 && latest) {
      const missing = entries.find((e) => e.checkpoint === undefined);
      if (missing) {
        throw integrationIndeterminate(`${missing.finding_id} (cycle ${cc.cycle}) records no checkpoint after a completed review`, "checkpoint-missing");
      }
    }
    const cycle = {
      cycle: cc.cycle,
      head: cc.head,
      charged,
      exempt,
      rounds: r.checker ? [] : [r.round],
      settled_at: settledAt(r),
      entries: [...entries],
      clean: !roundGating,
    };
    cycles.push(cycle);
    streak = cycle.clean ? streak + 1 : 0;
  }
  return { cycles, reviewed, streak, awaiting };
}

// When a round completed: its integrator pass's settled_at (required by
// result.integrator.schema.json).
function settledAt(r) {
  return Date.parse(r.checker?.captured_at ?? r.pass.envelope.payload?.settled_at);
}

// The head a round reviewed: its cycle's head (a carry's attested head), or
// the pass head when it carries no cycle.
function roundHead(r) {
  return integrationCycle(r)?.head ?? r.pass.envelope.head;
}

function integrationCycle(r) {
  return r.checker?.cycle ?? r.pass.envelope.payload?.codex_cycle ?? null;
}

async function computeIntegrationExit(rounds, integrationCap, { pushes = [], preCycles = [], unrecorded = 0, confidence = new Map(), run = null, recordDir = null, requiresCodex = integrationCap !== 0 } = {}) {
  // Deferred until invocation, after the CLI's closure delegation boundary.
  const { integrationCycleAccounting, authorizedCeiling } = await import("./lib/cap-authorizations.mjs");
  const { integrationSettlementHistory } = await import("./lib/checker-cycle-history.mjs");
  const settlements = integrationSettlementHistory(run, recordDir);
  const accounting = (cycle) => {
    let spend;
    try {
      spend = integrationCycleAccounting(cycle, { run, cap: integrationCap });
    } catch (err) {
      throw integrationIndeterminate(err.message, "cycle-accounting");
    }
    if (!spend.admitted) {
      throw integrationIndeterminate(
        `integration charged cycle ${spend.charged} exceeds the resolved cap ${integrationCap} without a contiguous authorization (total cycles ${spend.cycle})`,
        integrationCap === 0 ? "cycle-under-cap-zero" : "cycle-over-cap",
      );
    }
    return spend;
  };
  // Check incomplete attempts too: awaiting adjudication cannot hide spend.
  for (const r of rounds) accounting(integrationCycle(r));
  const settledSpend = settlements.cycles.reduce((spent, cycle) =>
    Math.max(spent, accounting(cycle).charged), 0);
  const ceiling = authorizedCeiling(run, "integration", integrationCap);
  const { cycles, reviewed, streak, awaiting } = assembleIntegrationCycles(rounds, accounting, settlements);
  validatePreCycleEvidence(preCycles, cycles, requiresCodex);
  // A remediation push is judged only by the rounds that completed before
  // its re-entry and reviewed another head, never by its findings' origin: a
  // finding first adjudicated on the pushed head, or later, never authorizes
  // the push.
  const findingIndex = new Set();
  for (const r of rounds) {
    for (const e of r.adjudication?.doc.adjudications ?? []) findingIndex.add(e.finding_id);
  }

  const isTell = (c) => c.cycle >= 2 && c.entries.length > 0 && c.entries.every((e) => e.checkpoint?.attacks_remediation === true);
  // Every integration -> implement -> integration loop owes its own record:
  // with review history to classify, an unrecorded loop leaves some head
  // move unexplainable as a push or a catch-up.
  if (unrecorded > 0 && reviewed.length > 0) {
    throw integrationIndeterminate(
      `the record holds ${unrecorded} integration re-entr${unrecorded === 1 ? "y" : "ies"} without a remediation record — every remediation loop records its push, or no head move can be told from a catch-up`,
      "remediation-unrecorded",
    );
  }
  for (const [k, push] of pushes.entries()) {
    // A push is placed in time by its re-entry's entered_at and judged by
    // exactly the rounds that completed before it. Its head only has to be
    // accounted for: never reviewed before it, and — unless it is the latest
    // push, still awaiting review — reviewed or carried, or superseded by a
    // catch-up's review, before the next push.
    const nextAt = k + 1 < pushes.length ? pushes[k + 1].at : Infinity;
    if (reviewed.some((e) => e.at <= push.at && e.head === push.head)) {
      throw integrationIndeterminate(`the remediation push recorded at stage_transitions[${push.index}] names ${push.head}, a head already reviewed before that push`, "remediation-head-order");
    }
    const following = reviewed.filter((e) => e.at > push.at && e.at <= nextAt);
    if (following.length === 0 && k !== pushes.length - 1 &&
        !settlements.hasHead(push.head, push.at, nextAt)) {
      throw integrationIndeterminate(`the remediation push recorded at stage_transitions[${push.index}] names ${push.head}, but no cycle or carry reviewed anything before the next push`, "remediation-head-unreviewed");
    }
    // A carry attests an identical diff, so it can follow only a pure base
    // reconciliation (no findings); a fix push changed the diff.
    if (following.some((e) => e.kind === "carry" && e.head === push.head) && push.findings.length > 0) {
      throw integrationIndeterminate(`the remediation push recorded at stage_transitions[${push.index}] answers findings, yet a carry attested its head ${push.head} — a fix push changes the reviewed diff`, "remediation-head-carried");
    }
    const before = rounds.filter((r) => settledAt(r) <= push.at);
    for (const id of push.findings) {
      if (findingIndex.has(id)) continue;
      // A challenge or review finding is answerable during integration only
      // when it was deferred there.
      const deferred = confidence.get(id);
      if (!deferred) {
        throw integrationIndeterminate(`the remediation push recorded at stage_transitions[${push.index}] names ${id}, which no adjudication holds`, "remediation-finding-unknown");
      }
      if (deferred.disposition !== "defer") {
        throw integrationIndeterminate(`the remediation push recorded at stage_transitions[${push.index}] names ${id}, a confidence-stage finding adjudicated ${deferred.disposition}, not deferred to integration`, "remediation-finding-not-deferred");
      }
    }
    // The state before the push: only rounds that reviewed another head.
    const prefix = assembleIntegrationCycles(before.filter((r) => roundHead(r) !== push.head), accounting, settlements);
    const prior = prefix.cycles.at(-1) ?? null;
    // A pure base reconciliation, or a push before the first cycle, has
    // nothing to judge. The reconciliation stays open after convergence: a
    // conflicting base can be reconciled only by the local-merge fallback,
    // and the readiness gate never promotes a BEHIND or DIRTY head.
    if (push.findings.length === 0 || !prior) continue;
    if (isTell(prior)) {
      // A push remedy counts only when the entry's disposition IS that remedy:
      // `fix` with remedy `delete` is a hardening push wearing a delete label
      // (#1272 challenge round 1; the validator refuses the pairing).
      const remedies = prior.entries.map((e) => e.checkpoint.remedy);
      const pushed = prior.entries.some((e) => PUSH_REMEDIES.includes(e.checkpoint.remedy) && e.disposition === e.checkpoint.remedy);
      if (!remedies.every((m) => TELL_REMEDIES.includes(m)) || !pushed) {
        throw integrationIndeterminate(
          `cycle ${prior.cycle} met the tell, but a remediation push followed it (${push.head}) without a recorded delete or restructure remedy — the tell licenses no hardening push`,
          "tell-remediation-unrecorded",
        );
      }
    }
    // While converged there is no outstanding P0/P1: one would have broken
    // the streak. So every fix push after it is refused; a new P0/P1 enters
    // as a finding in a cycle, ends the converged state, and the next push is
    // judged against that cycle.
    if (prefix.streak >= 2) {
      throw integrationIndeterminate(
        `cycle ${prior.cycle} closed two consecutive clean cycles, but a remediation push followed it (${push.head}) — the fixing ceiling allows no further remediation push until a cycle records a P0/P1`,
        "fixing-ceiling",
      );
    }
  }

  const latest = cycles.at(-1);
  const trailingSettled = Boolean(latest) && settlements.cycles.some((cycle) => cycle.cycle > latest.cycle);
  const effectiveStreak = trailingSettled ? 0 : streak;
  const summary = cycles.map((c) => ({ cycle: c.cycle, rounds: c.rounds, head: c.head, clean: c.clean, tell: isTell(c) }));
  const base = { stage: "integration", rounds_counted: cycles.length, next_round: null, clean_streak: effectiveStreak, cycles: summary };
  if (ceiling > integrationCap) base.authorized_ceiling = ceiling;
  if (awaiting !== null) base.incomplete_round = awaiting;
  if (integrationCap === 0) {
    if (cycles.length > 0) {
      throw integrationIndeterminate(`the resolved integration cap is 0 but the record holds ${cycles.length} completed Codex cycle(s)`, "cycle-under-cap-zero");
    }
    return { ...base, outcome: "capped", reason: "disabled", action: "advance" };
  }
  if (awaiting !== null) return { ...base, outcome: "continue", reason: "awaiting_adjudication", action: "adjudicate" };
  if (!latest) {
    if (settledSpend >= ceiling) return { ...base, outcome: "capped", reason: "cap_reached_without_completed_cycle", action: "escalate" };
    const ordinal = settlements.cycles.reduce((last, cycle) => Math.max(last, cycle.cycle), 0);
    return { ...base, outcome: "continue", reason: "no_completed_cycle", action: "dispatch", next_round: ordinal + 1 };
  }
  if (trailingSettled) {
    if (Math.max(latest.charged, settledSpend) >= ceiling) {
      return { ...base, outcome: "capped", reason: "cap_reached_without_completed_cycle", action: "escalate" };
    }
    const ordinal = settlements.cycles.reduce((last, cycle) => Math.max(last, cycle.cycle), latest.cycle);
    return { ...base, outcome: "continue", reason: "no_completed_cycle", action: "dispatch", next_round: ordinal + 1 };
  }
  if (isTell(latest)) {
    return !latest.clean
      ? { ...base, outcome: "diverging", reason: "tell_with_gating_findings", action: "escalate" }
      : { ...base, outcome: "diverging", reason: "tell", action: "stop-fix-loop" };
  }
  if (streak >= 2) return { ...base, outcome: "converged", reason: "two_consecutive_clean", action: "settle-without-push" };
  if (streak === 0 && Math.max(latest.charged, settledSpend) >= ceiling) return { ...base, outcome: "capped", reason: "cap_reached_with_gating_findings", action: "escalate" };
  const ordinal = settlements.cycles.reduce((last, cycle) => Math.max(last, cycle.cycle), latest.cycle);
  if (streak === 0) return { ...base, outcome: "continue", reason: "gating_findings", action: "fix", next_round: ordinal + 1 };
  return { ...base, outcome: "continue", reason: "last_cycle_clean", action: "settle", next_round: ordinal + 1 };
}

// The one entry point both the CLI and readiness-gate.sh use: load, validate,
// compute. Returns a promise; rejects with ExitIndeterminate (with a `code`)
// on anything it cannot establish. The helper import remains behind closure
// delegation, so the CLI never loads candidate authorization code first.
async function integrationExitForRunDir(dir, { integrationCap, validatorPath = DEFAULT_VALIDATOR }) {
  const runDir = loadRunDir(dir);
  let policy;
  try {
    policy = loadJson(path.join(dir, "policy.json"));
  } catch (err) {
    throw integrationIndeterminate(`run policy projection cannot be read: ${err.message}`, "policy-unreadable");
  }
  const { codexRequired } = await import("./lib/integration-finder-requirements.mjs");
  const requiresCodex = codexRequired(runDir.runRecord, policy, integrationCap);
  const rounds = await loadIntegrationRounds(runDir, validatorPath);
  return computeIntegrationExit(rounds, integrationCap, {
    ...loadRemediationPushes(runDir.runRecord, rounds, runDir.adjudications, dir, integrationCap, requiresCodex), run: runDir.runRecord, recordDir: dir, requiresCodex,
  });
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

// Pull every occurrence of a repeatable `--flag value` pair out of an argv,
// returning the values and the argv without them — the same helper
// devflow-policy.mjs carries, for the same reason: parseArgs is last-wins and
// is shared with every other flag, so a dropped occurrence would silently
// reduce the finder set rather than erroring.
function extractRepeatable(argv, flag) {
  const values = [];
  const rest = [];
  // BOTH spellings. `--flag value` and the equally conventional
  // `--flag=value` must mean the same thing: the equals form used to fall
  // through to generic parsing, which recorded an unused composite key and
  // left the run resolving to the configured finders alone — exit 0, no
  // disclosure, a requested slot silently gone. The closure guard already
  // treats `--flag=` as a selection request, so ignoring it here was
  // internally inconsistent as well as lossy.
  const eq = `${flag}=`;
  for (let i = 0; i < argv.length; i++) {
    if (argv[i].startsWith(eq)) {
      values.push(argv[i].slice(eq.length));
      continue;
    }
    if (argv[i] !== flag) {
      rest.push(argv[i]);
      continue;
    }
    const value = argv[i + 1];
    if (value === undefined || value.startsWith("--")) {
      values.push("");
      continue;
    }
    values.push(value);
    i++;
  }
  return { values, rest };
}

function parseArgs(argv) {
  const args = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith("--")) {
      const key = a.slice(2);
      const next = argv[i + 1];
      if (next === undefined || next.startsWith("--")) {
        args[key] = true;
      } else {
        args[key] = next;
        i++;
      }
    }
  }
  return args;
}

// Where the trusted reader may sit inside a `--closure` directory, most
// specific first — the same probe list devflow-policy.mjs uses, for the same
// reason (harmon-devkit#974): this reader is a vendored skill asset now, it
// was a repository-root `scripts/` script before, and a consumer's flattened
// `.claude/skills/` tree puts it somewhere else again. Keeping the `scripts/`
// layout last is what lets a branch whose merge base predates the relocation
// still pass its own self-modification check instead of refusing outright.
// Every candidate lives inside the same caller-materialized closure directory
// and is therefore equally trusted: this widens where the trusted copy may
// sit, never whose copy counts.
const CLOSURE_READER_PATHS = [
  ["dev-flow-exit.mjs"],
  ["assets", "dev-flow-exit.mjs"],
  ["ai", "skills", "universal", "dev-flow-support", "assets", "dev-flow-exit.mjs"],
  [".claude", "skills", "dev-flow-support", "assets", "dev-flow-exit.mjs"],
  [".agents", "skills", "dev-flow-support", "assets", "dev-flow-exit.mjs"],
  ["scripts", "dev-flow-exit.mjs"],
];

// probeClosure DIR LAYOUTS — the reader to start, at the first layout that is
// there, or null; throws when it could run a file from outside DIR (harmon-devkit#1113).
// Node loads a linked reader or lib/ from the link's target, so any link in the
// reader's whole directory tree refuses. A dangling link in the reader's place
// counts as there; one earlier in the path means that layout is not there. A
// directory link on the way may stay inside DIR: it is resolved once, as Node
// does it, and that one path is checked and started. Both entrypoints carry this
// same text, since the engine may import nothing before it delegates;
// run-exit-fixtures.mjs compares the two.
function probeClosure(closureDir, layouts) {
  const refuse = (what) => { throw new Error(`${what}; a closure-resident path must be a regular file`); };
  const present = (file) => {
    try { return lstatSync(file); } catch (err) { if (err.code !== "ENOENT" && err.code !== "ENOTDIR") throw err; }
  };
  const reader = layouts.map((rel) => path.join(closureDir, ...rel)).find(present);
  if (!reader) return null;
  const dirs = [realpathSync(path.dirname(reader))];
  const script = path.join(dirs[0], path.basename(reader));
  const inside = path.relative(realpathSync.native(closureDir), dirs[0]);
  if (path.isAbsolute(inside) || inside.split(path.sep)[0] === "..") refuse(`${reader} resolves outside ${closureDir}`);
  for (const dir of dirs) {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const file = path.join(dir, entry.name);
      if (entry.isSymbolicLink()) refuse(`${file} is a symlink`);
      if (entry.isDirectory()) dirs.push(file);
    }
  }
  if (!present(script)?.isFile()) refuse(`${script} is not a regular file`);
  return script;
}

// Same self-modification boundary as devflow-policy.mjs's own --closure
// (see its tryDelegateToClosure for the full rationale): this script's own
// exit computation is exactly as gate-able as the policy it resolves, so a
// change touching dev-flow-exit.mjs itself must also resolve under its
// merge-base copy. Checked first, ahead of every other argument.
function tryDelegateToClosure(argv) {
  const idx = argv.indexOf("--closure");
  if (idx === -1) return null;
  const closureDir = argv[idx + 1];
  if (!closureDir) {
    console.error("dev-flow-exit: --closure requires a directory argument");
    return 1;
  }
  let trustedScript;
  try {
    trustedScript = probeClosure(closureDir, CLOSURE_READER_PATHS);
  } catch (err) {
    console.error(`dev-flow-exit: ${err.message}`);
    return 1;
  }
  if (!trustedScript) {
    // Same reasoning as devflow-policy.mjs's tryDelegateToClosure: a merge
    // base that predates this reader's own existence has no trusted copy to
    // delegate to — refuse outright, never fall back to the branch copy. Name
    // every probed layout so the caller can see which were looked for.
    console.error(
      `dev-flow-exit: --closure directory has no dev-flow-exit.mjs (${closureDir}) — probed ${CLOSURE_READER_PATHS.map((rel) => rel.join("/")).join(", ")}; the reader must land on the merge base before a self-referential check can run; never falling back to the branch copy`,
    );
    return 1;
  }
  const passthrough = [...argv.slice(0, idx), ...argv.slice(idx + 2)];
  // Same guard as devflow-policy.mjs's, for the same reason and on the same
  // trust boundary: a merge-base reader written before per-run finder
  // selection existed IGNORES --add-finder/--select-finder, so the run would
  // resolve to the configured slots alone and exit 0 with no disclosure — an
  // explicitly requested finder silently gone. Fixing only the policy reader
  // left this sibling path unguarded, which is exactly the hole the closure
  // mechanism exists to close.
  const wantsSelection = passthrough.some(
    (a) =>
      a === "--add-finder" ||
      a === "--select-finder" ||
      a.startsWith("--add-finder=") ||
      a.startsWith("--select-finder="),
  );
  let trustedSource = "";
  const readTrustedSource = () => {
    if (trustedSource) return trustedSource;
    try {
      trustedSource = readFileSync(trustedScript, "utf8");
    } catch (err) {
      console.error(`dev-flow-exit: could not read the --closure reader to check its flag support: ${err.message}`);
      return null;
    }
    return trustedSource;
  };
  let selected = wantsSelection;
  if (wantsSelection) {
    const src = readTrustedSource();
    if (!src) return 1;
    if (!src.includes("--add-finder") || !src.includes("--select-finder")) {
      console.error(
        `dev-flow-exit: the --closure reader (${trustedScript}) predates --add-finder/--select-finder and would silently drop the requested finder(s) — refusing rather than computing an exit over a narrower set with no disclosure`,
      );
      return 1;
    }
  }
  // #810: a persisted finder_selection in run.json widens the slot set the
  // same way --add-finder does. An older merge-base reader that predates
  // persisted selection would silently ignore the field and compute exit over
  // the configured finders alone, dropping the recorded finder's pass and
  // potentially reporting false convergence. This check is unconditional:
  // when flags coexist with a persisted selection, the flag-support guard
  // above covers the flags but not the persisted field, and main()'s
  // disagreement check never runs because delegation exits first.
  {
    const runIdx = passthrough.lastIndexOf("--run"); // the one parseArgs keeps
    if (runIdx !== -1 && passthrough[runIdx + 1]) {
      const runJsonPath = path.join(passthrough[runIdx + 1], "run.json");
      try {
        if (existsSync(runJsonPath)) {
          const runDoc = JSON.parse(readFileSync(runJsonPath, "utf8"));
          if (Array.isArray(runDoc.finder_selection) && runDoc.finder_selection.length > 0) {
            selected = true;
            const src = readTrustedSource();
            if (!src) return 1;
            if (!src.includes("finder_selection")) {
              console.error(
                `dev-flow-exit: the run record carries a persisted finder_selection but the --closure reader (${trustedScript}) predates that feature — refusing rather than computing an exit that silently drops the recorded finder set`,
              );
              return 1;
            }
          }
        }
      } catch {
        // run.json parse failures are handled properly in main() after
        // delegation — don't duplicate the error path here.
      }
    }
  }
  // An older engine ignores the registry flags. Look for the marker line: its
  // text already names --merge-base-registry, to say that it takes none.
  if (selected) {
    const src = readTrustedSource();
    if (!src) return 1;
    if (!/^\/\/ dev-flow-capability: selection-registry-v1$/m.test(src)) {
      console.error(`dev-flow-exit: the --closure reader (${trustedScript}) does not check added finders against the registry — refusing`);
      return 1;
    }
  }
  // Same hazard as devflow-policy.mjs's own --closure guard: a trusted copy
  // written before --merge-base-policy-absent ignores it and lets the
  // branch's policy govern the exit — the one outcome the flag prevents.
  if (passthrough.some((a) => a === "--merge-base-policy-absent" || a.startsWith("--merge-base-policy-absent="))) {
    const src = readTrustedSource();
    if (!src) return 1;
    if (!src.includes("merge-base-policy-absent")) {
      console.error(
        `dev-flow-exit: the --closure reader (${trustedScript}) predates --merge-base-policy-absent and would silently drop it, letting the branch policy govern — refusing`,
      );
      return 1;
    }
  }
  const result = spawnSync(process.execPath, [trustedScript, ...passthrough], { stdio: "inherit" });
  if (result.error) {
    console.error(`dev-flow-exit: could not exec the --closure reader: ${result.error.message}`);
    return 1;
  }
  return result.status === null ? 1 : result.status;
}

// mergeBaseUsageError ARGS — the merge-base argument checks. Presence, not
// truthiness: an empty --merge-base-policy (an unset variable in the caller)
// must never fall through to "no merge-base policy", which lets the branch's
// own policy govern (harmon-devkit#1345). main() runs them on the raw argv
// BEFORE --closure delegation, because an older closure would skip them; they
// are pure argument checks and need nothing from the closure.
function mergeBaseUsageError(args) {
  const given = args["merge-base-policy"] !== undefined;
  const absent = args["merge-base-policy-absent"] !== undefined;
  if (absent && args["merge-base-policy-absent"] !== true) return "--merge-base-policy-absent takes no value";
  if (given && absent) return "--merge-base-policy-absent cannot be combined with --merge-base-policy";
  if (given && (args["merge-base-policy"] === "" || args["merge-base-policy"] === true)) {
    return "--merge-base-policy must be a non-empty file path";
  }
  return null;
}

// selectionErrors: the reader's validateSelectedFinders over every finder that
// the flags' disclosures or run.json added. `resolved`, before any selection,
// says what is configured, never the record. The registry is read only when a
// finder was added; readRegistry returns undefined when there is none.
export function selectionErrors(validate, resolved, runRecord, disclosures, readRegistry) {
  const recorded = Array.isArray(runRecord.finder_selection) ? runRecord.finder_selection : [];
  const added = [...recorded, ...disclosures].flatMap((entry) => {
    const configured = resolved.stages?.[entry?.stage]?.finders ?? [];
    const effective = Array.isArray(entry?.effective) ? entry.effective : [];
    if (effective.every((slug) => configured.includes(slug))) return [];
    return [{ stage: entry.stage, configured, requested: effective, effective }];
  });
  if (added.length === 0) return [];
  const registryDoc = readRegistry();
  return validate(resolved, registryDoc, added, { registrySupplied: registryDoc !== undefined });
}

// registryAt: for the callers, the commit's agent-registry.json written to
// `file`. False when the commit has none; throws when it cannot be read.
export function registryAt(repoRoot, commit, file) {
  const listed = gitPlumbing(repoRoot, ["ls-tree", "--full-tree", commit, "--", "agent-registry.json"]);
  if (listed.ok && listed.stdout === "") return false;
  const blob = gitPlumbing(repoRoot, ["cat-file", "blob", `${commit}:agent-registry.json`]);
  if (!listed.ok || !blob.ok) throw new Error(`agent-registry.json at ${commit} cannot be read: ${listed.stderr || blob.stderr}`);
  writeFileSync(file, blob.stdout);
  return true;
}

async function main() {
  const argv = process.argv.slice(2);
  // `--key=value` is refused, ahead of --closure delegation too, and so are
  // the merge-base argument checks below (harmon-devkit#1345, review round 1). parseArgs
  // keeps such a token whole as the option NAME, so `--merge-base-policy=` or
  // `--merge-base-policy-absent=false` would be an unknown key, slip past the
  // presence checks below, and let the branch policy govern (harmon-devkit#1345,
  // challenge round 1). No caller spells an option that way; the repeatable
  // finder flags are the one exception, because extractRepeatable parses both
  // spellings of them.
  const eqForm = argv.find(
    (a) =>
      a.startsWith("--") && a.includes("=") && !a.startsWith("--add-finder=") && !a.startsWith("--select-finder="),
  );
  if (eqForm !== undefined) {
    console.error(
      `dev-flow-exit: "${eqForm.slice(0, eqForm.indexOf("=") + 1)}…" is not accepted — pass the option and its value as separate arguments`,
    );
    return 1;
  }
  const mergeBaseError = mergeBaseUsageError(parseArgs(argv));
  if (mergeBaseError) {
    console.error(`dev-flow-exit: ${mergeBaseError}`);
    return 1;
  }
  const delegated = tryDelegateToClosure(argv);
  if (delegated !== null) return delegated;

  // Deferred until here — see the comment where these used to be static
  // top-level imports, above. Resolves relative to THIS file, same as a
  // static import would; the only difference that matters is WHEN it runs.
  const { parseToml, TomlError } = await import("./lib/toml-lite.mjs");
  const { resolveStagePolicy, PolicyIndeterminate, crossValidate, PolicyError, applyFinderSelection, validateSelectedFinders, readBranchPolicy } =
    await import("./devflow-policy.mjs");
  // The over-cap authorization predicate (harmon-devkit#1239), deferred for
  // the same reason as the two modules above.
  const { authorizedCeiling, contiguousRounds } = await import("./lib/cap-authorizations.mjs");
  const { codexRequired } = await import("./lib/integration-finder-requirements.mjs");
  // Human workflow directives (harmon-devkit#1008), deferred like the modules
  // above. A stage a directive ended never yields a dispatch verdict.
  const { directiveState, directiveLabel, epochBoundary, offRouteDirective, offRouteReason } = await import("./lib/directives.mjs");

  // --add-finder / --select-finder are repeatable and must be lifted out
  // before parseArgs, which is last-wins. See devflow-policy.mjs's own
  // extractRepeatable for why a repeatable option is separated rather than
  // changing how every flag parses.
  const addFinders = extractRepeatable(argv, "--add-finder");
  const selectFinders = extractRepeatable(addFinders.rest, "--select-finder");
  const args = parseArgs(selectFinders.rest);
  if (!args.run || !args.stage || !args.policy) {
    console.error(
      "usage: dev-flow-exit.mjs --run <dir> --stage <challenge|review|integration> --policy <file>\n" +
        "       [--add-finder <stage>:<slug>]... [--select-finder <stage>:<slug>]... [options]",
    );
    return 1;
  }
  if (args.stage !== "challenge" && args.stage !== "review" && args.stage !== "integration") {
    console.error(`dev-flow-exit: --stage must be "challenge", "review" or "integration", got "${args.stage}"`);
    return 1;
  }

  // mergeBaseUsageError already refused every malformed merge-base argument,
  // ahead of --closure delegation.
  const mergeBasePolicyGiven = args["merge-base-policy"] !== undefined;
  const mergeBasePolicyAbsent = args["merge-base-policy-absent"] !== undefined;

  let policyDoc, mergeBaseDoc;
  try {
    // The reader's own rule: a missing --policy is the built-in fallback, so
    // the engine resolves the same governing policy as the reader in every
    // merge-base state, including a repository with no policy anywhere.
    policyDoc = readBranchPolicy(args.policy);
    if (mergeBasePolicyGiven) mergeBaseDoc = parseToml(readFileSync(args["merge-base-policy"], "utf8"));
  } catch (err) {
    console.error(`dev-flow-exit: could not read/parse policy inputs: ${err.message}`);
    return 1;
  }

  let resolved;
  try {
    // The stage entry point (harmon-devkit#2268): a schema v3 policy is
    // accepted and stopped as indeterminate; an older or mixed one is refused.
    resolved = resolveStagePolicy(policyDoc, { rigor: args.rigor, mergeBaseDoc, mergeBasePolicyAbsent });
  } catch (err) {
    if (err instanceof PolicyIndeterminate) return indeterminate(args, err.message, "policy-v3-indeterminate");
    if (err instanceof PolicyError || err instanceof TomlError) {
      console.error(`dev-flow-exit: ${err.message}`);
      return 1;
    }
    throw err;
  }

  // No registry or task targets here on purpose (see this file's header
  // comment) — but the registry/task-target-INDEPENDENT half of
  // cross-validation (breadth sufficiency, a confidence stage with a
  // nonzero cap but no configured finders) still has to run here too.
  // Without it, a policy `devflow-policy.mjs resolve` would refuse (e.g.
  // breadth too small for its own configured fallback chain) could still
  // compute exits when this script is invoked directly — review round 1,
  // confirmed.
  const crossErrors = crossValidate(resolved, null, null).filter((e) => !e.startsWith("indeterminate:"));
  if (crossErrors.length > 0) {
    console.error(`dev-flow-exit: policy fails cross-validation: ${crossErrors[0]}`);
    return 1;
  }

  const receiptsPartial = args["receipts-partial"] === true;
  let runDir;
  try {
    runDir = loadRunDir(args.run);
    // Stage selection (including stage-not-active) assumes a valid history.
    receiptTransitions(runDir.runRecord, receiptsPartial);
  } catch (err) {
    if (err instanceof ExitIndeterminate) {
      return indeterminate(args, err.message);
    }
    console.error(`dev-flow-exit: could not read --run: ${err.message}`);
    return 1;
  }
  // The directive view every verdict below answers to. An inconsistent
  // directives[] array is indeterminate: no verdict may be computed over a
  // record whose human instructions cannot be read.
  let directives;
  try {
    directives = directiveState(runDir.runRecord);
  } catch (err) {
    return indeterminate(args, err.message, "directives-inconsistent");
  }
  const closedBy = directives.cancelled ?? directives.ended.get(args.stage) ?? null;
  // `continue` (and the verification projection's `dispatch`) would authorize
  // more work in a stage the operator ended; retrospective verdicts and an
  // adjudication of an already-receipted round stay readable.
  // A pending destination the run may not reach through this stage refuses
  // new work in it too (stage-off-route), after the ended/cancelled check —
  // only an actual dispatch: adjudicating, fixing or settling evidence already
  // received (an integration `continue` included) stays readable, so it can
  // be resolved before the run returns to implement.
  const offRoute = closedBy ? null : offRouteDirective(runDir.runRecord, args.stage);
  const refuseClosedDispatch = (verdict) => {
    if (closedBy && (verdict.outcome === "continue" || verdict.action === "dispatch")) {
      return indeterminate(
        args,
        `${args.stage} was ended by ${directiveLabel(closedBy)} — no further ${args.stage} work is dispatched without a newer directive that reopens it`,
        "stage-ended-by-directive",
      );
    }
    return offRoute && verdict.action === "dispatch" ? indeterminate(args, offRouteReason(offRoute, args.stage), "stage-off-route") : null;
  };

  // Before any stage computes, and on a copy, so that no verdict moves.
  const flagged = applyFinderSelection(structuredClone(resolved), addFinders.values, selectFinders.values);
  if (flagged.error) {
    console.error(`dev-flow-exit: ${flagged.error}`);
    return 1;
  }
  let problems;
  try {
    problems = selectionErrors(validateSelectedFinders, resolved, runDir.runRecord, flagged.disclosures, () => {
      const file = args[mergeBasePolicyGiven || mergeBasePolicyAbsent ? "merge-base-registry" : "registry"];
      return file === undefined ? undefined : JSON.parse(readFileSync(file, "utf8"));
    });
  } catch (err) {
    console.error(`dev-flow-exit: could not read/parse the registry: ${err.message}`);
    return 1;
  }
  const refused = problems.find((e) => !e.startsWith("indeterminate:"));
  if (refused) {
    console.error(`dev-flow-exit: policy fails cross-validation: ${refused}`);
    return 1;
  }
  if (problems.length > 0) {
    const unused = args.registry !== undefined && args["merge-base-registry"] === undefined && (mergeBasePolicyGiven || mergeBasePolicyAbsent);
    const hint = unused ? "; --registry does not count under a merge base, pass --merge-base-registry" : "";
    return indeterminate(args, problems[0].replace("indeterminate: ", "") + hint, "finder-selection-unchecked");
  }

  // The integration stage has its own self-contained computation (see
  // computeIntegrationExit). It branches off here, before any of the
  // confidence-stage finder-selection, receipt, or round-assembly logic
  // below, so adding it cannot move a challenge or review verdict.
  if (args.stage === "integration") {
    const requiresCodex = codexRequired(runDir.runRecord, resolved, resolved.rounds.integration);
    let verdict;
    try {
      const rounds = await loadIntegrationRounds(runDir, args.validator || DEFAULT_VALIDATOR, receiptsPartial);
      verdict = await computeIntegrationExit(
        rounds,
        resolved.rounds.integration,
        {
          ...loadRemediationPushes(runDir.runRecord, rounds, runDir.adjudications, args.run, resolved.rounds.integration, requiresCodex),
          run: runDir.runRecord,
          recordDir: args.run,
          requiresCodex,
        },
      );
    } catch (err) {
      if (err instanceof ExitIndeterminate) return indeterminate(args, err.message, err.code ?? null);
      throw err;
    }
    const refusedIntegration = refuseClosedDispatch(verdict);
    if (refusedIntegration !== null) return refusedIntegration;
    if (args.json) console.log(JSON.stringify(verdict, null, 2));
    else console.log(`integration: ${verdict.outcome} (${verdict.reason}) rounds_counted=${verdict.rounds_counted} next_round=${verdict.next_round ?? "-"}`);
    return exitCodeForVerdict(verdict);
  }

  // A per-run finder selection has to reach THIS resolution too (#796
  // challenge round 3): devflow-policy.mjs applies --add-finder to its own
  // in-memory result, and this script re-resolves the same file
  // independently, so without the identical union its primarySlots would omit
  // the added finder, drop that finder's pass and findings, and could report
  // the round converged on the configured slots alone.
  //
  // AFTER cross-validation, exactly as the reader does it (#796 challenge
  // round G). Applying it before put the added finder inside crossValidate's
  // breadth arithmetic, so a tight policy the RESOLVER accepts was rejected
  // here — the same rule disagreeing with itself across two files, and the
  // skill says confidence finders never consume [breadth].max_agent_runs.
  //
  // #810: when the run record carries a persisted finder_selection, use it
  // instead of requiring the caller to repeat the flags. A recorded
  // selection and a repeated flag that disagree is a blocker — the run
  // cannot have been two different shapes. A run with no recorded selection
  // behaves exactly as before.
  const hasPersistedSelection = Array.isArray(runDir.runRecord.finder_selection) && runDir.runRecord.finder_selection.length > 0;
  const hasFlagSelection = addFinders.values.length > 0 || selectFinders.values.length > 0;

  if (hasPersistedSelection && hasFlagSelection) {
    // Both a persisted selection and CLI flags are present — they must agree
    // or the run cannot be trusted: a recorded selection says "this is what
    // the run used", and a flag saying something different means someone is
    // re-running with a different shape, which the issue spec says is a
    // blocker, not a silent preference for either.
    const persistedSelection = applyFinderSelection(resolved, addFinders.values, selectFinders.values);
    if (persistedSelection.error) {
      console.error(`dev-flow-exit: ${persistedSelection.error}`);
      return 1;
    }
    const persistedStages = new Set(runDir.runRecord.finder_selection.map((e) => e.stage));
    for (const d of persistedSelection.disclosures || []) {
      if (!persistedStages.has(d.stage)) {
        console.error(
          `dev-flow-exit: flags add a finder selection for stage "${d.stage}" which has no entry ` +
            `in the run record's persisted finder_selection — a recorded selection and a repeated ` +
            `flag that disagree is a blocker, not a silent preference for either`,
        );
        return 1;
      }
    }
    for (const recorded of runDir.runRecord.finder_selection) {
      const fromFlags = (persistedSelection.disclosures || []).find((d) => d.stage === recorded.stage);
      const flagEffective = fromFlags ? fromFlags.effective : (resolved.stages[recorded.stage]?.finders ?? []);
      const recordedEffective = recorded.effective;
      if (
        flagEffective.length !== recordedEffective.length ||
        flagEffective.some((f, i) => f !== recordedEffective[i])
      ) {
        console.error(
          `dev-flow-exit: the run record's persisted finder_selection for stage "${recorded.stage}" ` +
            `(effective: [${recordedEffective.join(", ")}]) disagrees with the flags passed to this ` +
            `invocation (effective: [${flagEffective.join(", ")}]) — a recorded selection and a repeated ` +
            `flag that disagree is a blocker, not a silent preference for either`,
        );
        return 1;
      }
    }
  } else if (hasPersistedSelection) {
    // The run record has a persisted selection but no flags were passed —
    // replay the recorded effective set directly rather than re-resolving
    // from requested against the current policy. The persisted effective
    // array is the authoritative record of what the run used; re-resolving
    // would silently gain or lose slots if the policy's configured finders
    // changed after the selection was made (#810 challenge round 1,
    // confirmed).
    for (const entry of runDir.runRecord.finder_selection) {
      if (resolved.stages?.[entry.stage]) {
        resolved.stages[entry.stage].finders = [...entry.effective];
      }
    }
    resolved.finder_selection = runDir.runRecord.finder_selection;
  } else {
    // No persisted selection — apply flags as before (backward compat).
    const selection = applyFinderSelection(resolved, addFinders.values, selectFinders.values);
    if (selection.error) {
      console.error(`dev-flow-exit: ${selection.error}`);
      return 1;
    }
  }

  // Stage-skipping (computing REVIEW's exit while challenge is the trusted
  // receipt sequence's EXPLICITLY active stage) is only legal when
  // challenge is fully disabled — post-merge cloud review, confirmed:
  // nothing previously compared the requested --stage against the receipt
  // sequence's own active stage at all, so `--stage review` computed a
  // valid continue/no_rounds_yet verdict (authorizing review's first
  // dispatch) even while a transition into "challenge" was the latest one
  // recorded and its cap was nonzero. Scoped specifically to
  // activeStage === "challenge" (not "no transition recorded at all"): the
  // no-transition case already has its own considered, fixture-proven
  // behavior below (a pass that arrived before any transition is rejected
  // as invalid on its own terms, naturally yielding continue/no_rounds_yet
  // with zero valid rounds) — this check must not relitigate that.
  //
  // The BACKWARD direction (--stage challenge while review is active) is
  // handled separately, below verdict computation, rather than as an
  // equally-unconditional early gate here — a second, later cloud finding
  // confirmed that a blanket symmetric gate at this point wrongly refuses
  // a legitimate retrospective query (challenge's OWN already-converged
  // result, computed after the run moved on to review — see the
  // stale-pass-after-stage-moved-on fixture, which exercises exactly this
  // and expects `converged/empty_round` to still compute correctly). What
  // must never happen is a backward query resolving to `continue`/dispatch
  // (implying more challenge work should be authorized after review has
  // already begun) — see the post-verdict guard below.
  const activeStage = latestActiveStage(runDir.runRecord.receipts);
  // A verification-only query is a RETROSPECTIVE read of review's own
  // already-retained rounds, never a request to authorize new review work —
  // that authorization question belongs solely to the final verdict below,
  // which this carve-out never touches. Scoped to the case a remediation loop
  // actually produces (review ran, then challenge was re-entered): only when
  // the trusted receipts record review having been entered at some earlier
  // point, distinct from "review is the latest active stage now". A run that
  // skipped review entirely (no such transition ever recorded) still hits the
  // guard below exactly as before — validateReceipts' own activeStageBefore
  // binds each pass to the stage active WHEN IT ARRIVED, never to the run's
  // current stage, so this only unblocks reading what was already legitimately
  // retained. Integration cycle 2, confirmed.
  const reviewRetrospectiveDuringChallenge =
    args.stage === "review" &&
    activeStage === "challenge" &&
    args["verification-only"] &&
    hasEnteredStage(runDir.runRecord.receipts, "review");
  if (
    args.stage === "review" &&
    activeStage === "challenge" &&
    resolved.rounds.challenge !== 0 &&
    !reviewRetrospectiveDuringChallenge
  ) {
    return indeterminate(
      args,
      `--stage review was requested but the trusted receipt sequence's active stage is still "challenge" (cap ${resolved.rounds.challenge}, not disabled) — review cannot be active until challenge exits`,
      "stage-not-active",
    );
  }

  // harmon-devkit#685: "stage-skipping in stage_transitions (verify ->
  // review without challenge, verify -> security without review) is valid
  // only under the corresponding cap-0 policy". The check above catches
  // review being computed while challenge is STILL ACTIVE; this catches
  // the other, quieter shape — a trajectory that records having gone
  // straight past a confidence stage that its own resolved policy still
  // budgets rounds for.
  //
  // Deliberately keyed on a RECORDED verify -> <stage> edge, i.e. two
  // consecutive transition receipts, never on "no challenge transition
  // exists anywhere in this receipt list". The run directory's receipts
  // array is a documented SUBSET (ai/schemas/README.md "Run directory
  // layout") — the ordinary case records only the transition(s) for the
  // stage under test, and inferring a skip from an absence would reject
  // every such trajectory. An explicit verify -> review edge is a positive
  // claim about what the run did, and the resolved policy is exactly what
  // decides whether that claim is legal.
  //
  // verify -> security is checked here too even though this script never
  // computes security's own exit: the trajectory being read is what makes
  // the claim, and this process holds the policy that settles it — the
  // same reasoning as every other internal-consistency refusal in this
  // file (duplicate transitions, over-cap rounds, duplicate adjudications).
  //
  // A Map, not an object literal: `stage` is branch-controlled content, and
  // a plain object's inherited keys ("constructor", "toString", ...) resolve
  // to truthy values that are not stages at all — the same hazard
  // lib/toml-lite.mjs's own __proto__ handling exists for.
  // Each recorded verify -> <stage> edge names EVERY confidence stage it
  // bypasses, not just the nearest one: verify -> security skips challenge
  // and review alike, and the budgets are independent, so checking only
  // review let a `review = 0, challenge = 3` policy advance on an edge that
  // silently skipped challenge too (integrate cycle 4 on PR #800, confirmed).
  const SKIP_EDGE_GUARDS = new Map([
    ["review", ["challenge"]],
    ["security", ["challenge", "review"]],
  ]);
  const transitionStages = (runDir.runRecord.receipts || []).filter((r) => r.kind === "transition");

  // "A cap-0 stage has no rounds" is the other half of the same criterion,
  // and it holds for EVERY confidence stage the run records, not only for
  // the one whose exit is being computed. The cap-integrity checks further
  // down are all scoped to args.stage, so a policy disabling challenge
  // while the trajectory plainly shows challenge having run was invisible
  // whenever review was the stage under computation — and the cap-0 branch
  // of the skip guard below would then accept the skip on the strength of
  // the very cap the trajectory contradicts. Challenge round 2, confirmed.
  for (const stage of ["challenge", "review"]) {
    if (resolved.rounds[stage] !== 0) continue;
    const visited = transitionStages.some((t) => t.stage === stage);
    const hasPass = runDir.passes.some((p) => p.envelope.payload && p.envelope.payload.stage === stage);
    const hasAdjudication = runDir.adjudications.some((a) => a.doc.stage === stage);
    const hasSlotFailure = (Array.isArray(runDir.runRecord.slot_failures) ? runDir.runRecord.slot_failures : []).some(
      (sf) => sf.stage === stage,
    );
    const evidence = [
      visited ? "a transition into it" : null,
      hasPass ? "a pass naming it" : null,
      hasAdjudication ? "an adjudication naming it" : null,
      hasSlotFailure ? "a slot_failures record naming it" : null,
    ].filter(Boolean);
    if (evidence.length > 0) {
      return indeterminate(
        args,
        `the resolved ${stage} cap is 0 (disabled) but the trajectory records ${evidence.join(", ")} — trajectory inconsistent with its own policy`,
      );
    }
  }

  for (let i = 1; i < transitionStages.length; i++) {
    if (transitionStages[i - 1].stage !== "verify") continue;
    const skippedStages = SKIP_EDGE_GUARDS.get(transitionStages[i].stage);
    if (!skippedStages) continue;
    for (const skipped of skippedStages) {
      // Disabled is always fine, and a stage the run demonstrably entered
      // earlier was not skipped at all: a remediation loop back into review
      // (review -> implement -> verify -> review, both edges on
      // run.schema.json's own ALLOWED_EDGES) records exactly this edge after
      // challenge has already run and exited, and the same shape takes
      // security -> implement -> verify -> security back into security.
      if (resolved.rounds[skipped] === 0) continue;
      if (transitionStages.slice(0, i).some((t) => t.stage === skipped)) continue;
      // A stage an attributable directive ended (skip-stage, harmon-devkit#1008)
      // was skipped on a human instruction, not by the default flow.
      if (directives.everEnded.has(skipped)) continue;
      return indeterminate(
        args,
        `the trusted receipt sequence records a "verify" -> "${transitionStages[i].stage}" transition with no earlier transition into "${skipped}", but the resolved ${skipped} cap is ${resolved.rounds[skipped]} (not disabled) — stage-skipping is legal only under a cap-0 policy for every stage the edge bypasses`,
      );
    }
  }

  const validatorPath = args.validator || DEFAULT_VALIDATOR;
  // Preflight the validator's own existence before ever spawning it.
  // Shepherd-stage cloud finding (round 2, about pre-existing code),
  // confirmed: runValidator's `status === 0` check cannot distinguish "the
  // validator ran and rejected this pass" from "the validator process
  // itself couldn't even load" (a missing/broken --validator path spawns
  // node successfully but node then exits non-zero on its own
  // MODULE_NOT_FOUND) — every pass in the run would fail identically,
  // silently degrading a valid completed round into what reads as "no
  // passes at all" (continue/no_rounds_yet) instead of the indeterminate
  // dependency failure it actually is. Preflighting here, once, before any
  // pass is validated, closes the gap without needing to sniff error text
  // per invocation.
  if (!existsSync(validatorPath)) {
    return indeterminate(args, `--validator path does not exist: ${validatorPath}`);
  }
  // Scratch space for the --known-ids file validateReceipts() feeds to
  // validate-result-schemas.mjs — deliberately OUTSIDE --run (never written
  // into the run directory, which may be a committed fixture) and cleaned
  // up unconditionally.
  const tmpDir = args.tmp || mkdtempSync(path.join(os.tmpdir(), "dev-flow-exit-"));

  let validPasses, diagnostics;
  try {
    ({ validPasses, diagnostics } = validateReceipts(runDir.runRecord, runDir.passes, {
      validatorPath,
      tmpDir,
      receiptsPartial,
    }));
  } catch (err) {
    if (err instanceof ExitIndeterminate) {
      return indeterminate(args, err.message);
    }
    throw err;
  } finally {
    if (!args.tmp) rmSync(tmpDir, { recursive: true, force: true });
  }

  // Adjudications must be validated BEFORE assembleLogicalRounds joins them
  // to findings and reads their adjudicated_priority for gating — an
  // invalid adjudication (wrong run/head, schema violation) that were
  // merely logged here and still consumed downstream could silently
  // downgrade a real P0/P1 into an exit-computation result that trusts it.
  const validAdjudications = [];
  for (const adj of runDir.adjudications) {
    if (adj.doc.stage !== args.stage) {
      validAdjudications.push(adj);
      continue;
    }
    // Manual run_id check as a floor even when no matching pass survives
    // to bind --pass against below (every pass for this round rejected,
    // or genuinely none exists yet) — --pass's own cross-check covers the
    // common case more thoroughly (reviewed_head and finding-completeness
    // too), but only when at least one pass is available to supply it.
    if (adj.doc.run_id !== runDir.runRecord.run_id) {
      diagnostics.push({
        pass: adj.name,
        level: "reject",
        // subject discriminates a rejected ADJUDICATION document from a
        // rejected PASS (validateReceipts' own diagnostics above, which
        // carry no subject) — a caller that must fail closed only on a
        // corrupt retained adjudication, never on an ordinary rejected
        // pass, needs this to tell the two apart without pattern-matching
        // `reason`'s free text. Additive; no existing field changes.
        // Integration cycle 3, confirmed.
        subject: "adjudication",
        reason: `adjudication run_id "${adj.doc.run_id}" does not match the active run "${runDir.runRecord.run_id}"`,
      });
      continue;
    }
    const matchingPasses = validPasses
      .filter((p) => p.payload.stage === adj.doc.stage && p.payload.round === adj.doc.round)
      .map((p) => p.file);
    const { ok, message } = validateAdjudicationSchema(validatorPath, adj.file, matchingPasses);
    if (ok) {
      validAdjudications.push(adj);
    } else {
      diagnostics.push({ pass: adj.name, level: "reject", subject: "adjudication", reason: `adjudication schema validation failed: ${message}` });
    }
  }

  let rounds;
  try {
    rounds = assembleLogicalRounds(args.stage, validPasses, validAdjudications, confidenceFinderPlan(resolved, args.stage), runDir.runRecord, {
      allPasses: runDir.passes,
    });
  } catch (err) {
    if (err instanceof ExitIndeterminate) {
      return indeterminate(args, err.message);
    }
    throw err;
  }

  const cap = resolved.rounds[args.stage];
  const minRounds = effectiveMinRounds(resolved.rounds, cap);
  // The highest round the run record admits for this stage: the resolved cap,
  // lifted only by a contiguous run of maintainer authorizations in run.json's
  // cap_authorizations[] (harmon-devkit#1239). `cap` itself is never changed;
  // the ceiling is reported beside it and is what the capped-final-round exit
  // applies at.
  const ceiling = authorizedCeiling(runDir.runRecord, args.stage, cap);

  // Cap integrity applies before BOTH output modes. --verification-only is a
  // pre-adjudication projection, not permission to create/adjudicate a round
  // the resolved policy forbids. Check retained and raw evidence here, before
  // that mode can return successfully.
  const overCapRound = rounds.find((r) => r.round > ceiling);
  if (overCapRound) {
    return indeterminate(
      args,
      `round ${overCapRound.round} exceeds the resolved ${args.stage} cap (${cap})${ceiling > cap ? ` and its authorized ceiling (${ceiling})` : " with no recorded cap authorization"} — trajectory inconsistent with its own policy`,
    );
  }
  if (cap === 0 && rounds.length > 0) {
    return indeterminate(args, `${args.stage} cap is 0 (disabled) but the trajectory contains round ${rounds[0].round} — trajectory inconsistent with its own policy`);
  }
  // Over-cap evidence anywhere in the trajectory, not only in the stage
  // being computed. Every one of these checks used to be scoped to
  // args.stage, so a challenge round 4 under a challenge cap of 3 stayed
  // invisible while review's exit was computed and review could converge on
  // a trajectory its own policy forbids (integrate cycle 3 on PR #800,
  // confirmed). The cap-0 emptiness rule above is already cross-stage; this
  // is the same rule for a positive cap.
  for (const otherStage of CONFIDENCE_STAGES) {
    const otherCap = resolved.rounds[otherStage];
    if (typeof otherCap !== "number" || otherCap === 0) continue; // cap 0 handled above
    // An authorized over-cap round of another stage is ordinary evidence; the
    // same predicate admits it here as in that stage's own computation.
    const otherCeiling = authorizedCeiling(runDir.runRecord, otherStage, otherCap);
    const overCapPass = runDir.passes
      .map((p) => p.envelope.payload)
      .find((p) => p && p.stage === otherStage && typeof p.round === "number" && p.round > otherCeiling);
    if (overCapPass) {
      return indeterminate(args, `a ${otherStage} pass names round ${overCapPass.round}, exceeding the resolved ${otherStage} cap (${otherCap}), even though it did not survive receipt validation — trajectory inconsistent with its own policy`);
    }
    const overCapAdj = runDir.adjudications.find((a) => a.doc.stage === otherStage && a.doc.round > otherCeiling);
    if (overCapAdj) {
      return indeterminate(args, `a ${otherStage} adjudication names round ${overCapAdj.doc.round}, exceeding the resolved ${otherStage} cap (${otherCap}), even though it did not survive validation — trajectory inconsistent with its own policy`);
    }
    // slot_failures is round evidence too — assembleLogicalRounds derives a
    // round number from it exactly as it does from a pass — so a round that
    // exists ONLY as a slot failure is as over-cap as one with a pass. The
    // cap-0 emptiness scan above already counts it; leaving it out here made
    // the two halves of the same rule disagree (integrate cycle 4 on PR #800,
    // confirmed).
    const overCapSlotFailure = (Array.isArray(runDir.runRecord.slot_failures) ? runDir.runRecord.slot_failures : []).find(
      (sf) => sf.stage === otherStage && typeof sf.round === "number" && sf.round > otherCeiling,
    );
    if (overCapSlotFailure) {
      return indeterminate(args, `a ${otherStage} slot_failures record names round ${overCapSlotFailure.round}, exceeding the resolved ${otherStage} cap (${otherCap}) — trajectory inconsistent with its own policy`);
    }
  }
  const presentRoundNumbers = [...new Set(rounds.map((r) => r.round))].sort((a, b) => a - b);
  if (!contiguousRounds(presentRoundNumbers)) {
    return indeterminate(args, `${args.stage} rounds are not contiguous from 1 (present: ${presentRoundNumbers.join(", ")}) — trajectory inconsistent with its own policy`);
  }

  // Every retained COMPLETE round needs its own adjudication document,
  // including a clean, zero-finding one — review round 2, confirmed: the
  // prior `findings.length > 0` guard meant a completed round with no
  // findings at all bypassed this check entirely, so a clean round could
  // certify convergence with no adjudication document ever having existed
  // for it (exit-computation spec: "every retained pass to have exactly
  // one adjudication document").
  //
  // This direction stays scoped to the stage under computation, deliberately.
  // Integrate cycle 7 asked for it to be cross-stage like its mirror above,
  // and cycle 9 then proved that widening unsound as built: `validAdjudications`
  // passes OTHER-stage adjudications through unvalidated (see its construction
  // above — only `args.stage` documents get the run_id and schema checks), which
  // is harmless for the orphan scan that reads just `.stage` and `.round`, but
  // not for a coverage scan, where an invalid or foreign-run document does not
  // merely fail to be an orphan — it actively SATISFIES `hasAdjudication`. A
  // foreign `run_id` on a challenge adjudication converged and returned
  // `action: "advance"` with zero diagnostics (integrate cycle 9 on PR #800,
  // confirmed and reproduced), which is a regression on exactly the kind of
  // trajectory-integrity property harmon-devkit#685 exists to enforce.
  //
  // Reverted rather than hardened in place: doing it correctly means validating
  // every confidence stage's adjudications before this scan, which is the same
  // work as making BOTH directions cross-stage over validated inputs, and that
  // belongs in one change with its own review rather than bolted onto this one.
  // Tracked as harmon-devkit#824; until it lands, the asymmetry is the safe
  // state — an unenforced invariant is weaker than this file should be, but
  // an invariant an invalid document can satisfy is worse than not checking.
  const missingAdjudication = rounds.some(
    (r) => r.status === "complete" && (!r.hasAdjudication || r.findings.some((f) => f.adjudicated_priority === null)),
  );
  if (missingAdjudication && !args["verification-only"]) {
    return indeterminate(args, "a completed round has no adjudication document, or a finding in it has no matching adjudication entry");
  }

  // --current-head must be an INDEPENDENTLY captured value (the caller's own
  // `git rev-parse HEAD`), never derived from the evidence being certified —
  // falling back to "whichever round is latest" would make that round
  // trivially "the current head round" by construction, defeating head
  // ancestry verification entirely (a stale round could certify convergence
  // simply by being the last one recorded). Moved ahead of
  // applyVerification (post-merge cloud review fix, see
  // ancestryRetainedRounds above): fingerprint verification needs the same
  // ancestry-retained set computeVerdict uses, so currentHead/ancestryOpts
  // must exist before it runs, not after.
  const currentHead = args["current-head"];
  if (!currentHead) {
    return indeterminate(args, "--current-head is required (an independently captured value, never derived from a round's own reviewed_head)");
  }
  // A typo'd --current-head (e.g. "typo") was accepted outright, so every
  // real round's reviewed_head silently failed to match it and the
  // trajectory was treated as fully invalidated instead of flagging the
  // malformed input itself. Shepherd-stage cloud finding, confirmed. Same
  // 40-hex-char full-SHA contract this schema family uses elsewhere
  // (ai/schemas/run.schema.json's promotion.head pattern).
  if (!/^[0-9a-f]{40}$/.test(currentHead)) {
    return indeterminate(args, `--current-head must be a full 40-character commit SHA, got ${JSON.stringify(currentHead)}`);
  }

  // --heads and --history are optional evidence dependencies; an unreadable
  // or malformed file should produce the same structured indeterminate
  // result as other failures that prevent exit computation, not an
  // uncaught exception with an empty --json stdout. Shepherd-stage cloud
  // finding, confirmed.
  // Without --heads, the run directory's own heads.json is the head map:
  // it is where the confidence-stage skill materializes the trusted map
  // (review/SKILL.md, `--heads <record>/heads.json`), from the same
  // feature-owner state as every other record this invocation already
  // trusts. A caller naming only --run otherwise had no ancestry evidence at
  // all, so every round but the exact current-head one was dropped and two
  // consecutive clean rounds read as one whenever round N's fixes moved the
  // head (harmon-devkit#1240). An explicit --heads still wins.
  const runHeadsFile = path.join(args.run, "heads.json");
  const headsFile = args.heads || (existsSync(runHeadsFile) ? runHeadsFile : null);
  let headsMap;
  try {
    headsMap = loadHeadsMap(headsFile);
  } catch (err) {
    // Name the file actually read: without --heads it is the run's own
    // heads.json default, which the caller never typed.
    const source = args.heads ? "--heads" : `the run directory's default head map ${runHeadsFile}`;
    return indeterminate(args, `${source} could not be read as JSON: ${err.message}`);
  }
  const ancestryOpts = { headsMap, repoRoot: args["repo-root"] };

  let ledger;
  try {
    ledger = loadLedger({ historyFile: args.history, repoRoot: args["repo-root"] });
  } catch (err) {
    return indeterminate(args, `--history could not be read as JSON: ${err.message}`);
  }
  // Fingerprint verification (verifyFingerprint's repeat-of check) must
  // never resolve a target finding from a round computeVerdict would
  // exclude — an ancestry-incomparable or otherwise non-retained round is
  // not part of the trajectory being certified, so a claim referencing one
  // has no legitimate target to verify against, retained or not.
  const { retained: ancestryRetainedForVerification } = ancestryRetainedRounds(rounds, currentHead, ancestryOpts);
  // The one current-epoch view every decision below reads; the trajectory,
  // verified findings, corrections and counts stay cumulative.
  const epochView = currentEpochView(epochBoundary, runDir.runRecord, args.stage, rounds, ancestryRetainedForVerification);
  // Every receipted pass that validates counts, whether its slot counted in its
  // own stage or not: the writers admit configured finders only, and the answer
  // changes no priority and no exit.
  const otherStages = new Map(
    validPasses
      .filter((p) => p.payload.stage !== args.stage)
      .flatMap((p) => p.payload.findings.map((f) => [f.id, { stage: p.payload.stage, round: p.payload.round, receiptSeq: p.receiptSeq }])),
  );
  const corrections = applyVerification(ancestryRetainedForVerification, ledger, {
    repoRoot: args["repo-root"] || null,
    otherStages,
  });

  // The full (pre-ancestry-filter) trajectory, for a caller that reports
  // history rather than gates on it (harmon-devkit#1001) — deliberately
  // built from `rounds`, not `ancestryRetainedForVerification`: a multi-
  // round local record's earlier rounds must still be reported even when
  // this invocation's --current-head/--repo-root cannot establish real git
  // ancestry for them. applyVerification above already mutated every
  // gating finding it could reach IN PLACE (findings are shared by
  // reference between `rounds` and its ancestry-retained subset), so a
  // finding here from an ancestry-excluded round simply carries no
  // provenanceStatus/fingerprintStatus yet — surfaced below as
  // "not-measured", never fabricated.
  const roundsForTrajectory = rounds.map((r) => ({
    round: r.round,
    status: r.status,
    reviewed_head: r.reviewedHead,
    unresolved_slot: r.unresolvedSlot,
    substitutions: r.substitutions,
    ...(r.shortfall ? { shortfall: r.shortfall } : {}),
    has_adjudication: r.hasAdjudication,
    adjudication: r.adjudication,
    passes: r.passes,
    blocked_passes: r.blockedPasses,
    findings: r.findings.map((f) => ({
      id: f.id,
      adjudicated_priority: f.adjudicated_priority,
      disposition: f.disposition,
      provenance_status: f.provenanceStatus ?? "not-measured",
      verified_provenance: f.verifiedProvenance ?? null,
      fingerprint_status: f.fingerprintStatus ?? "not-measured",
      verified_fingerprint: f.verifiedFingerprint ?? null,
    })),
  }));
  const retainedCompleteRounds = ancestryRetainedForVerification.filter((r) => r.status === "complete");
  const retainedRoundNumbers = retainedCompleteRounds.map((r) => r.round);
  const allCompleteRoundNumbers = rounds.filter((r) => r.status === "complete").map((r) => r.round);
  const retentionChanged =
    retainedRoundNumbers.length !== allCompleteRoundNumbers.length ||
    retainedRoundNumbers.some((round, index) => round !== allCompleteRoundNumbers[index]);
  const verifiedFindings = retainedCompleteRounds.flatMap((r) =>
    r.findings.map((f) => ({
      id: f.id,
      provenance_status: f.provenanceStatus,
      verified_provenance: f.verifiedProvenance,
      // Only an origin that was decided, not proven, carries its reason.
      ...(f.provenanceReason ? { provenance_reason: f.provenanceReason } : {}),
      fingerprint_status: f.fingerprintStatus,
      verified_fingerprint: f.verifiedFingerprint,
    })),
  );

  // A stage needs verified provenance and fingerprint facts before it can
  // author this round's adjudication. This read-only projection never grants
  // an exit; ordinary computation above still rejects a complete round that
  // lacks an adjudication document.
  if (args["verification-only"]) {
    const incompleteRound = epochView.retained.find((r) => r.status !== "complete");
    // Adjudication authority belongs to the newest logical round itself,
    // never to any older retained round that happens to match current HEAD.
    // An older round can still equal HEAD while a newer, unadjudicated pass
    // reviewed only an ancestor; selecting the older match would then grant
    // authority to adjudicate the newer stale evidence. The newest round must
    // be complete, still unadjudicated, ancestry-retained, and an exact-head
    // review before this projection may return `action: adjudicate`.
    const latestRound = epochView.rounds.length > 0 ? epochView.rounds[epochView.rounds.length - 1] : null;
    const adjudicationTarget =
      latestRound && latestRound.status === "complete" && !latestRound.hasAdjudication ? latestRound : null;
    const currentHeadRound = adjudicationTarget
      ? retainedCompleteRounds.find((r) => r.round === adjudicationTarget.round && r.reviewedHead === currentHead)
      : null;
    const verification = incompleteRound
      ? {
          stage: args.stage,
          outcome: "capped",
          reason: incompleteRound.status.replace("capped/", ""),
          action: "escalate",
          rounds_counted: retainedCompleteRounds.length,
          next_round: null,
          incomplete_round: incompleteRound.round,
          unresolved_slot: incompleteRound.unresolvedSlot,
          substitutions: incompleteRound.substitutions,
          partial_findings: incompleteRound.findings.map((finding) => finding.id),
          corrections,
          diagnostics,
          verified_findings: verifiedFindings,
        }
      : !currentHeadRound
        ? {
            ...computeVerdict({
              stage: args.stage,
              rounds: epochView.rounds,
              convergence: resolved.convergence,
              cap: ceiling,
              minRounds,
              currentHead,
              ancestryOpts,
              ledger,
              history: epochView.history,
            }),
            corrections,
            diagnostics,
            verified_findings: verifiedFindings,
          }
      : {
          stage: args.stage,
          outcome: "verification",
          reason: "pre_adjudication",
          action: "adjudicate",
          adjudication_groups: confidenceFindingGroups(currentHeadRound.findings),
          corrections,
          // Do not offer an adjudication target from an ancestry-invalidated
          // round. applyVerification still receives the full retained
          // ancestry above so repeat/fingerprint facts can be checked, while
          // this projection exposes only the trajectory the caller may now
          // adjudicate.
          verified_findings: verifiedFindings,
        };
    // Attached uniformly across all three shapes above (the `pre_adjudication`
    // shape previously carried no `diagnostics` at all — harmless in
    // isolation, but a caller reading this projection uniformly needs it in
    // every reachable shape, not just two of three).
    verification.rounds = roundsForTrajectory;
    const shortfalls = retainedCompleteRounds.filter((r) => r.shortfall).map((r) => r.shortfall);
    if (shortfalls.length) verification.shortfalls = shortfalls;
    verification.diagnostics = diagnostics;
    if (retentionChanged) verification.retained_rounds = retainedRoundNumbers;
    // Additive: the resolved round-caps policy THIS invocation actually used
    // (from `resolved.rounds`, the same object the cap-integrity checks
    // above already consult) — a caller that separately retained a run's
    // OWN policy projection at dispatch time (harmon-devkit#1001 local-
    // record harvester: policy.json) can compare the two and fail closed on
    // drift, rather than silently trusting whichever caps a later
    // .devflow.toml edit happens to resolve today. Integration cycle 5,
    // confirmed. No existing field, predicate, or exit code changes.
    verification.resolved_rounds = {
      challenge: resolved.rounds.challenge,
      review: resolved.rounds.review,
      integration: resolved.rounds.integration,
      remediation: resolved.rounds.remediation,
      min_rounds: resolved.rounds.min_rounds,
    };
    // Beside the resolved cap, never in place of it (harmon-devkit#1239).
    if (ceiling > cap) verification.authorized_ceiling = ceiling;
    // A retrospective read (reviewRetrospectiveDuringChallenge, above) is a
    // report on review's own already-retained history — never a request this
    // invocation may act on. Without this, the ordinary verification-only
    // projection could still return `action: "adjudicate"` for a complete,
    // unadjudicated retained round (or "dispatch"/"advance"/"escalate" from
    // any of the other two shapes) — and `/review` treats that action as the
    // SOLE authorization to write an adjudication (review/SKILL.md), so a
    // review query issued only because challenge happens to be active could
    // authorize new evidence in the wrong stage. Override the action alone,
    // whatever the rounds contain; outcome/reason/rounds/diagnostics keep
    // reporting the real retained state. Integration cycle 4, confirmed P1.
    if (reviewRetrospectiveDuringChallenge) {
      verification.action = "report-only";
      verification.retrospective = true;
    }
    const refusedVerification = refuseClosedDispatch(verification);
    if (refusedVerification !== null) return refusedVerification;
    if (closedBy) verification.ended_by_directive = closedBy.seq;
    if (epochView.epoch) verification.epoch = epochView.epoch;
    if (args.json) console.log(JSON.stringify(verification, null, 2));
    else console.log(`${args.stage}: ${verification.outcome} (${verification.reason})`);
    return incompleteRound ? EXIT_CODES.capped : 0;
  }

  let verdict;
  if (cap === 0) {
    verdict = { stage: args.stage, outcome: "capped", reason: "disabled", action: "advance", rounds_counted: 0, next_round: null };
  } else {
    verdict = computeVerdict({
      stage: args.stage,
      rounds: epochView.rounds,
      convergence: resolved.convergence,
      // The capped-final-round exit applies at the highest authorized round.
      cap: ceiling,
      minRounds,
      currentHead,
      ancestryOpts,
      ledger,
      history: epochView.history,
    });
  }

  // A BACKWARD stage request (--stage challenge while review is already
  // the active transition) resolving to `continue`/dispatch would
  // authorize more challenge work after the run has moved past it — no
  // legitimate exception exists for this direction; a real challenge
  // re-entry must first record its own new transition, at which point
  // activeStage would already read "challenge" again. Scoped to `continue`
  // specifically (not every mismatch) because a backward query correctly
  // reporting an already-settled converged/capped/diverging verdict for a
  // superseded stage is a legitimate retrospective read, not an
  // authorization to dispatch — see stale-pass-after-stage-moved-on.
  // Shepherd-stage cloud finding, confirmed.
  // A directive-ended stage is reported as such first: it names the
  // instruction a resumed session must not override (harmon-devkit#1008).
  const refusedVerdict = refuseClosedDispatch(verdict);
  if (refusedVerdict !== null) return refusedVerdict;
  if (activeStage !== null && args.stage !== activeStage && activeStage !== "challenge" && verdict.outcome === "continue") {
    return indeterminate(
      args,
      `--stage ${args.stage} was requested but the trusted receipt sequence's active stage is "${activeStage}" — a backward stage request cannot be authorized to dispatch more work`,
    );
  }

  // Additive: the directive that ended this stage, for a retrospective read.
  if (closedBy) verdict.ended_by_directive = closedBy.seq;
  // Additive: the epoch whose evidence decided this verdict (harmon-devkit#1008).
  if (epochView.epoch) verdict.epoch = epochView.epoch;
  verdict.corrections = corrections;
  verdict.diagnostics = diagnostics;
  // applyVerification() already computed these per finding; corrections[]
  // only records a MISMATCH (asserted != evidence-derived), so a claim that
  // was simply confirmed as asserted — or left "unverified" because no
  // evidence could decide it — has no other way to reach a caller (or the
  // conformance corpus) short of exposing the full verified state here.
  // The final confidence projection has the same evidence boundary as the
  // pre-adjudication projection above: only complete logical rounds can
  // contribute adjudicated, verified findings. A partial round can still
  // contain a successful finder's raw findings when another configured
  // slot exhausts its fallbacks, but those findings intentionally have no
  // adjudication. They remain in passes/ for the blocker renderer; putting
  // them here would falsely present them as verified adjudication evidence
  // and make the blocker record internally inconsistent.
  verdict.verified_findings = verifiedFindings;
  // Deliberately NOT `verdict.rounds = roundsForTrajectory` here. The final
  // verdict is the public projection the confidence-stage skill's fenced
  // comment is built from (review/SKILL.md: "publish only the verified or
  // corrected provenance and fingerprint values, never the producer's
  // superseded assertions"); `rounds` carries every pass's raw envelope,
  // which belongs only in the read-only --verification-only projection above
  // (never published) that the harvester's trajectory reads it from. No
  // caller reads `.rounds` off this non-verification-only path — the
  // harvester only ever invokes this script with --verification-only.
  // Integration cycle 2, confirmed.
  if (verdict.outcome === "capped" && (verdict.reason === "finder_unavailable" || verdict.reason === "breadth_exhausted")) {
    const incompleteRound = epochView.retained.find((round) => round.status !== "complete");
    verdict.partial_findings = incompleteRound ? incompleteRound.findings.map((finding) => finding.id) : [];
  }
  if (retentionChanged) verdict.retained_rounds = retainedRoundNumbers;
  // The in-memory ceiling a maintainer's cap_authorizations[] lifted this
  // stage to, reported beside the resolved cap (resolved_rounds, policy.json)
  // rather than in place of it. Absent when nothing was authorized.
  if (ceiling > cap) verdict.authorized_ceiling = ceiling;

  if (args.json) {
    console.log(JSON.stringify(verdict, null, 2));
  } else {
    console.log(`${args.stage}: ${verdict.outcome} (${verdict.reason}) rounds_counted=${verdict.rounds_counted} next_round=${verdict.next_round ?? "-"}`);
    if (corrections.length > 0) {
      console.log("corrections:");
      for (const c of corrections) console.log(`  - ${c.finding_id} ${c.field}: ${c.asserted} -> ${c.corrected} (${c.evidence})`);
    }
    if (diagnostics.length > 0) {
      console.log("diagnostics:");
      for (const d of diagnostics) console.log(`  - ${d.pass}: ${d.reason}`);
    }
  }

  return exitCodeForVerdict(verdict);
}

const isMain =
  process.argv[1] &&
  (() => {
    try {
      return realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1]);
    } catch {
      return fileURLToPath(import.meta.url) === process.argv[1];
    }
  })();
if (isMain) {
  main().then((code) => {
    process.exitCode = code;
  });
}

export {
  LEDGER_DIFF,
  ledgerDiffEnv,
  RECOVERY_PREFIX,
  recoveredRemediations,
  validatedIntegrationPasses,
  isRunStage,
  isAllowedStageEdge,
  ExitIndeterminate,
  computeSplitCandidate,
  loadRunDir,
  validateReceipts,
  validateAdjudicationSchema,
  assembleLogicalRounds,
  loadLedger,
  verifyProvenance,
  verifyFingerprint,
  applyVerification,
  evalPredicate,
  evalExpr,
  computeVerdict,
  computeIntegrationExit,
  integrationExitForRunDir,
  isAncestorOrEqual,
  EXIT_CODES,
};
