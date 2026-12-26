#!/usr/bin/env node
// lib/run-exit-fixtures.mjs — drives the ai/schemas/fixtures/exit/
// conformance corpus against dev-flow-exit.mjs and
// devflow-policy.mjs, and checks each case's expected.json.
// Invoked by test-dev-flow-exit.sh; see ai/schemas/README.md for the
// fixture directory layout this reads.

import { readFileSync, existsSync, readdirSync, mkdtempSync, rmSync, mkdirSync, copyFileSync, cpSync, symlinkSync, writeFileSync, chmodSync, realpathSync } from "node:fs";
import { spawnSync } from "node:child_process";
import path from "node:path";
import os from "node:os";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
// The scripts this driver exercises are its own package siblings, one level up
// in `assets/`. The fixture corpus is NOT: it is an authoring-tree directory
// under `ai/schemas/`, which only harmon-devkit has. Counting `..` reached
// both correctly while this file lived at `scripts/lib/`; after the move to a
// vendored skill package (harmon-devkit#974) the same count lands inside the
// package, so the repository root is found by walking up to the checkout that
// owns this file instead of by a fixed depth.
const SCRIPTS_DIR = path.dirname(HERE);
// Secondary anchors (Gemini review 4056955657 / 4056955667): `.git` alone is
// not always present at the root a caller means — a `git archive` export, a
// vendored copy inside another project, or a CI checkout with the metadata
// stripped all have none. Recognising the files that mark THIS repository's
// root as well means the walk stops in the right place there instead of
// walking to `/` and falling back to the start directory.
const ROOT_ANCHORS = [".git", "Taskfile.yml", "agent-registry.json", ".devflow.toml"];

function findRepoRoot(start) {
  let dir = path.resolve(start);
  for (;;) {
    if (ROOT_ANCHORS.some((anchor) => existsSync(path.join(dir, anchor)))) return dir;
    const parent = path.dirname(dir);
    if (parent === dir) return path.resolve(start);
    dir = parent;
  }
}
const REPO_ROOT = findRepoRoot(SCRIPTS_DIR);
const FIXTURES_DIR = path.join(REPO_ROOT, "ai/schemas/fixtures/exit");
const EXIT_SCRIPT = path.join(SCRIPTS_DIR, "dev-flow-exit.mjs");
const POLICY_SCRIPT = path.join(SCRIPTS_DIR, "devflow-policy.mjs");

let failures = 0;
let passes = 0;

function report(name, ok, detail) {
  if (ok) {
    passes++;
    console.log(`PASS: ${name}`);
  } else {
    failures++;
    console.log(`FAIL: ${name}${detail ? ` — ${detail}` : ""}`);
  }
}

function readJsonIfExists(file) {
  if (!existsSync(file)) return null;
  return JSON.parse(readFileSync(file, "utf8"));
}

// Build a CLI argv from an invoke.json object. Any value naming a file that
// exists in `dir` resolves to its absolute path; everything else is passed
// as a literal string.
function buildArgs(invoke, dir) {
  const args = [];
  for (const [key, value] of Object.entries(invoke || {})) {
    args.push(`--${key}`);
    if (value === true) continue;
    const asPath = path.join(dir, String(value));
    args.push(existsSync(asPath) ? asPath : String(value));
  }
  return args;
}

function run(script, args, options = {}) {
  const result = spawnSync(process.execPath, [script, ...args], { encoding: "utf8", ...options });
  return { status: result.status, stdout: result.stdout, stderr: result.stderr };
}

// Every key checkVerdict knows how to assert on. Review round 1 (confirmed):
// four fixtures declared corrections_field/corrections_status/
// no_corrections_for/verified_provenance_for/no_repeat_relationship
// expectations that nothing here ever read, so those fixtures passed
// whether or not the behavior they claimed to cover actually held.
const VERDICT_EXPECTATION_KEYS = new Set([
  "outcome",
  "reason",
  // reason_contains: a SUBSTRING match on `reason`, for the indeterminate
  // refusals whose reason is a full diagnostic sentence rather than a short
  // enum-like token. Added by harmon-devkit#685's audit lane: a fixture
  // declaring only {"indeterminate": true} passes for ANY refusal, so two
  // completely different bugs satisfy it identically — every receipt
  // invariant carried here names the refusal it is actually about.
  "reason_contains",
  "rounds_counted",
  "incomplete_round",
  "diagnostic_contains",
  "corrections_field",
  "corrections_status",
  "no_corrections_for",
  "verified_provenance_for",
  "verified_findings_count",
  "no_repeat_relationship",
  // The split-candidate diagnostic (#747). `split_candidate_absent` asserts
  // the field is missing entirely — computable only from a complete latest
  // round, so "no signal" and "a negative signal" are deliberately distinct
  // and a fixture must be able to pin either one.
  "split_candidate_absent",
  "split_candidate_detected",
  "split_candidate_reason",
  "split_candidate_mechanism",
  "split_candidate_introduced_by_rounds",
  "split_candidate_finding_ids",
  "split_candidate_consecutive_rounds",
  "unresolved_slot",
  "substitutions_json",
  "next_round",
  // authorized_ceiling: the in-memory ceiling a run's cap_authorizations[]
  // lifted the stage to (harmon-devkit#1239). `null` asserts it is absent —
  // nothing authorized, so the verdict reports the resolved cap alone.
  "authorized_ceiling",
  // Route flag only (see runExitFixture's `expected.indeterminate` branch,
  // which checks exit code 2 and delegates the JSON body itself to this
  // same function) — not a field checkVerdict compares against `actual`.
  "indeterminate",
]);

function checkVerdict(expected, actual) {
  const unknown = Object.keys(expected).filter((k) => !VERDICT_EXPECTATION_KEYS.has(k));
  if (unknown.length > 0) return `expected.json has unsupported key(s): ${unknown.join(", ")}`;

  if (expected.outcome !== undefined && actual.outcome !== expected.outcome) {
    return `outcome: expected "${expected.outcome}", got "${actual.outcome}"`;
  }
  if (expected.reason !== undefined && actual.reason !== expected.reason) {
    return `reason: expected "${expected.reason}", got "${actual.reason}"`;
  }
  if (expected.reason_contains !== undefined) {
    if (typeof actual.reason !== "string" || !actual.reason.includes(expected.reason_contains)) {
      return `reason does not contain "${expected.reason_contains}", got ${JSON.stringify(actual.reason)}`;
    }
  }
  if (expected.rounds_counted !== undefined && actual.rounds_counted !== expected.rounds_counted) {
    return `rounds_counted: expected ${expected.rounds_counted}, got ${actual.rounds_counted}`;
  }
  if (expected.incomplete_round !== undefined && actual.incomplete_round !== expected.incomplete_round) {
    return `incomplete_round: expected ${expected.incomplete_round}, got ${actual.incomplete_round}`;
  }
  if (expected.diagnostic_contains) {
    const found = (actual.diagnostics || []).some((d) => d.reason && d.reason.includes(expected.diagnostic_contains));
    if (!found) return `no diagnostic contains "${expected.diagnostic_contains}" (${JSON.stringify(actual.diagnostics)})`;
  }
  if (expected.unresolved_slot !== undefined && actual.unresolved_slot !== expected.unresolved_slot) {
    return `unresolved_slot: expected "${expected.unresolved_slot}", got ${JSON.stringify(actual.unresolved_slot)}`;
  }
  if (expected.substitutions_json !== undefined) {
    const got = JSON.stringify(actual.substitutions || []);
    if (got !== expected.substitutions_json) return `substitutions: expected ${expected.substitutions_json}, got ${got}`;
  }
  if ("next_round" in expected && actual.next_round !== expected.next_round) {
    return `next_round: expected ${JSON.stringify(expected.next_round)}, got ${JSON.stringify(actual.next_round)}`;
  }
  if ("authorized_ceiling" in expected && (actual.authorized_ceiling ?? null) !== expected.authorized_ceiling) {
    return `authorized_ceiling: expected ${JSON.stringify(expected.authorized_ceiling)}, got ${JSON.stringify(actual.authorized_ceiling ?? null)}`;
  }
  // corrections_field/corrections_status: at least one verified_findings
  // entry has that field's status — verdict.corrections[] only records a
  // MISMATCH (status "corrected"), never "unverified" or a plain
  // "verified" match, so these two read verified_findings instead.
  if (expected.corrections_field !== undefined || expected.corrections_status !== undefined) {
    const field = expected.corrections_field; // "provenance" | "fingerprint"
    const statusKey = field === "fingerprint" ? "fingerprint_status" : "provenance_status";
    const found = (actual.verified_findings || []).some((f) => f[statusKey] === expected.corrections_status);
    if (!found) {
      return `no verified_findings entry has ${statusKey} === "${expected.corrections_status}" (${JSON.stringify(actual.verified_findings)})`;
    }
  }
  if (expected.no_corrections_for !== undefined) {
    const found = (actual.corrections || []).some((c) => c.finding_id === expected.no_corrections_for);
    if (found) return `expected no correction for "${expected.no_corrections_for}", but one exists (${JSON.stringify(actual.corrections)})`;
  }
  if (expected.verified_provenance_for !== undefined) {
    const { id, value } = expected.verified_provenance_for;
    const entry = (actual.verified_findings || []).find((f) => f.id === id);
    if (!entry || entry.verified_provenance !== value) {
      return `verified_findings[id=${id}].verified_provenance: expected "${value}", got ${JSON.stringify(entry)}`;
    }
  }
  if (expected.verified_findings_count !== undefined) {
    const count = (actual.verified_findings || []).length;
    if (count !== expected.verified_findings_count) {
      return `verified_findings count: expected ${expected.verified_findings_count}, got ${count}`;
    }
  }
  const splitProblem = checkSplitCandidate(expected, actual)
  if (splitProblem) return splitProblem
  if (expected.no_repeat_relationship !== undefined) {
    // [originId, claimantId]: claimantId must NOT be a verified repeat-of
    // (or supersedes) originId — a fabricated same-file claim must stay
    // unverified, not silently confirmed by path coincidence alone.
    const [originId, claimantId] = expected.no_repeat_relationship;
    const entry = (actual.verified_findings || []).find((f) => f.id === claimantId);
    if (entry && entry.fingerprint_status === "verified" && entry.verified_fingerprint === `repeat-of:${originId}`) {
      return `expected "${claimantId}" to have no verified repeat relationship with "${originId}", but its fingerprint verified as repeat-of:${originId}`;
    }
  }
  return null;
}

// The split-candidate projection (#747). Every assertion below other than
// `split_candidate_absent` requires the field to be present, so a fixture
// cannot silently pass because the whole projection went missing — the exact
// failure mode review round 1 caught in the corrections/provenance keys.
function checkSplitCandidate(expected, actual) {
  const candidate = actual.split_candidate
  if (expected.split_candidate_absent !== undefined) {
    const absent = candidate === undefined
    if (expected.split_candidate_absent !== absent) {
      return `split_candidate: expected ${expected.split_candidate_absent ? 'absent' : 'present'}, got ${JSON.stringify(candidate)}`
    }
  }
  const assertions = [
    ["split_candidate_detected", "detected"],
    ["split_candidate_reason", "reason"],
    ["split_candidate_mechanism", "mechanism"],
    ["split_candidate_introduced_by_rounds", "introduced_by_rounds"],
    ["split_candidate_finding_ids", "finding_ids"],
    ["split_candidate_consecutive_rounds", "consecutive_rounds"],
  ];
  for (const [key, field] of assertions) {
    if (expected[key] === undefined) continue;
    if (candidate === undefined) return `${key}: verdict carries no split_candidate at all`;
    const got = JSON.stringify(candidate[field]);
    const want = JSON.stringify(expected[key]);
    if (got !== want) return `split_candidate.${field}: expected ${want}, got ${got}`;
  }
  return null;
}

// Recognized only once `resolve_fails` has been ruled out by the caller
// (runPolicyFixture never reaches this function for a resolve_fails case),
// so "resolve_fails"/"message_contains" are deliberately not members here.
const POLICY_EXPECTATION_KEYS = new Set([
  "rigor_level",
  "rounds",
  "gates",
  "decoded_from",
  "breadth",
  "convergence_json",
  "role_tiers",
  "stage_finders_empty",
  "cross_validation_error_contains",
  "branch_cross_validation_error_contains",
  "branch_cross_validation_absent",
]);

function checkPolicyResolution(expected, actual) {
  const unknown = Object.keys(expected).filter((k) => !POLICY_EXPECTATION_KEYS.has(k));
  if (unknown.length > 0) return `expected.json has unsupported key(s): ${unknown.join(", ")}`;

  if (expected.rigor_level !== undefined && actual.rigor?.level !== expected.rigor_level) {
    return `rigor.level: expected "${expected.rigor_level}", got "${actual.rigor?.level}"`;
  }
  if (expected.rounds !== undefined) {
    for (const [k, v] of Object.entries(expected.rounds)) {
      if (actual.rounds?.[k] !== v) return `rounds.${k}: expected ${v}, got ${actual.rounds?.[k]}`;
    }
  }
  if (expected.gates !== undefined) {
    for (const [k, v] of Object.entries(expected.gates)) {
      if (actual.gates?.[k] !== v) return `gates.${k}: expected "${v}", got "${actual.gates?.[k]}"`;
    }
  }
  if (expected.decoded_from !== undefined && actual.decodedFrom !== expected.decoded_from) {
    return `decodedFrom: expected "${expected.decoded_from}", got "${actual.decodedFrom}"`;
  }
  if (expected.breadth !== undefined) {
    for (const [k, v] of Object.entries(expected.breadth)) {
      if (actual.breadth?.[k] !== v) return `breadth.${k}: expected ${JSON.stringify(v)}, got ${JSON.stringify(actual.breadth?.[k])}`;
    }
  }
  if (expected.convergence_json !== undefined) {
    const got = JSON.stringify({ converged: actual.convergence?.converged, diverging: actual.convergence?.diverging });
    if (got !== expected.convergence_json) return `convergence: expected ${expected.convergence_json}, got ${got}`;
  }
  if (expected.role_tiers !== undefined) {
    for (const [role, tier] of Object.entries(expected.role_tiers)) {
      if (actual.roles?.[role]?.tier !== tier) return `roles.${role}.tier: expected "${tier}", got "${actual.roles?.[role]?.tier}"`;
    }
  }
  if (expected.stage_finders_empty !== undefined) {
    for (const stage of expected.stage_finders_empty) {
      const finders = actual.stages?.[stage]?.finders;
      if (!Array.isArray(finders) || finders.length !== 0) return `stages.${stage}.finders: expected [], got ${JSON.stringify(finders)}`;
    }
  }
  if (expected.cross_validation_error_contains) {
    const errs = (actual.cross_validation && actual.cross_validation.errors) || [];
    const found = errs.some((e) => e.includes(expected.cross_validation_error_contains));
    if (!found) return `no cross_validation error contains "${expected.cross_validation_error_contains}" (${JSON.stringify(errs)})`;
  }
  // branch_cross_validation is populated only when --merge-base-policy and
  // --registry are BOTH supplied (devflow-policy.mjs cliResolve) — it
  // reports the BRANCH copy's own cross-validation, deliberately never
  // gating this command's exit code (the merge-base-mutation-invariant
  // fixtures poison the branch copy on purpose and must keep exiting 0).
  if (expected.branch_cross_validation_error_contains) {
    const errs = (actual.branch_cross_validation && actual.branch_cross_validation.errors) || [];
    const found = errs.some((e) => e.includes(expected.branch_cross_validation_error_contains));
    if (!found) return `no branch_cross_validation error contains "${expected.branch_cross_validation_error_contains}" (${JSON.stringify(errs)})`;
  }
  if (expected.branch_cross_validation_absent) {
    if (actual.branch_cross_validation !== null) return `expected branch_cross_validation to be null, got ${JSON.stringify(actual.branch_cross_validation)}`;
  }
  return null;
}

function runExitFixture(name, dir) {
  const invoke = readJsonIfExists(path.join(dir, "invoke.json")) || {};
  const expected = readJsonIfExists(path.join(dir, "expected.json"));
  if (!expected) return report(name, false, "missing expected.json");

  if (!invoke.stage) return report(name, false, "invoke.json has no stage");
  // The engine takes a registry only for a run's added finders, so a fixture
  // that needs one names it in invoke.json; a registry.json alone is not passed.
  const args = [
    "--run", path.join(dir, "run"),
    "--stage", invoke.stage,
    "--policy", path.join(dir, "policy.toml"),
    "--json",
  ];
  // poisoned_sibling/poisoned_helper: proves dev-flow-exit.mjs's OWN entry
  // point never executes branch-controlled top-level code from either its
  // policy sibling or integration helper before --closure delegates (see
  // reader-entry-poisoned-sibling-never-executes/README.md) — distinct
  // from entry_script (runPolicyFixture, below), which poisons
  // devflow-policy.mjs and runs it AS the entry to test ITS OWN closure
  // check. Here the REAL dev-flow-exit.mjs is the entry; only its sibling
  // is swapped for a poisoned one, in a scratch dir built fresh each run
  // from whatever this repo currently ships (never a copy committed here).
  let scriptPath = EXIT_SCRIPT;
  let scratchDir = null;
  let closureDir = null;
  if (invoke.poisoned_sibling || invoke.poisoned_helper) {
    scratchDir = mkdtempSync(path.join(os.tmpdir(), "devflow-poisoned-sibling-"));
    mkdirSync(path.join(scratchDir, "scripts", "lib"), { recursive: true });
    copyFileSync(EXIT_SCRIPT, path.join(scratchDir, "scripts", "dev-flow-exit.mjs"));
    copyFileSync(
      invoke.poisoned_sibling ? path.join(dir, invoke.poisoned_sibling) : POLICY_SCRIPT,
      path.join(scratchDir, "scripts", "devflow-policy.mjs"),
    );
    copyFileSync(path.join(SCRIPTS_DIR, "lib", "toml-lite.mjs"), path.join(scratchDir, "scripts", "lib", "toml-lite.mjs"));
    copyFileSync(
      invoke.poisoned_helper ? path.join(dir, invoke.poisoned_helper) : path.join(SCRIPTS_DIR, "lib", "integration-finder-requirements.mjs"),
      path.join(scratchDir, "scripts", "lib", "integration-finder-requirements.mjs"),
    );
    scriptPath = path.join(scratchDir, "scripts", "dev-flow-exit.mjs");
    closureDir = buildTrustedClosure();
    args.push("--closure", closureDir);
    // buildTrustedClosure() only copies the three files the self-modification
  // boundary itself is about (dev-flow-exit.mjs, devflow-policy.mjs,
  // their direct policy helpers); validate-result-schemas.mjs and its own dependencies
    // are a separate concern this finding never claimed, so point straight
    // at this repo's real copy rather than teaching the closure builder
    // about a script unrelated to what it exists to protect.
    args.push("--validator", path.join(SCRIPTS_DIR, "validate-result-schemas.mjs"));
  }
  for (const [key, value] of Object.entries(invoke)) {
    if (key === "stage" || key === "poisoned_sibling" || key === "poisoned_helper") continue;
    args.push(`--${key}`);
    // A boolean flag (`"merge-base-policy-absent": true`) takes no value —
    // the same convention buildArgs applies to the policy fixtures.
    if (value === true) continue;
    // An empty value stays empty: path.join(dir, "") is the fixture
    // directory itself, which exists and would turn "" into a real path.
    if (value === "") {
      args.push("");
      continue;
    }
    const asPath = path.join(dir, String(value));
    args.push(existsSync(asPath) ? asPath : String(value));
  }

  let result;
  try {
    result = run(scriptPath, args);
  } finally {
    if (scratchDir) rmSync(scratchDir, { recursive: true, force: true });
    if (closureDir) rmSync(closureDir, { recursive: true, force: true });
  }
  const { status, stdout, stderr } = result;

  // usage_error: the engine refuses its own command line (exit 1, a
  // diagnostic on stderr, no verdict) before reading the run at all — e.g.
  // an empty --merge-base-policy, or one combined with
  // --merge-base-policy-absent (harmon-devkit#1345). Exit 2 would mean
  // "indeterminate", which is a verdict, so it never satisfies this route.
  if (expected.usage_error) {
    const extra = Object.keys(expected).filter((k) => k !== "usage_error" && k !== "stderr_contains");
    if (extra.length > 0) return report(name, false, `a usage_error expectation takes only stderr_contains, got: ${extra.join(", ")}`);
    if (status !== 1) return report(name, false, `expected usage exit 1, got ${status}. stderr: ${stderr.trim()}`);
    if (stdout.trim() !== "") return report(name, false, `usage error also printed a verdict on stdout: ${stdout.trim()}`);
    if (typeof expected.stderr_contains !== "string" || !stderr.includes(expected.stderr_contains)) {
      return report(name, false, `usage error stderr does not contain ${JSON.stringify(expected.stderr_contains)}: ${stderr.trim()}`);
    }
    return report(name, true, null);
  }

  if (expected.indeterminate) {
    if (status !== 2) return report(name, false, `expected exit 2 (indeterminate), got ${status}. stderr: ${stderr.trim()}`);
    // Exit code alone used to be the whole check here, so a regression
    // that dropped the structured JSON body on the indeterminate path
    // (stdout empty, prose only on stderr) passed silently — post-merge
    // Codex cycle finding on PR#720, confirmed: the machine contract
    // requires a body on EVERY exit, indeterminate included, and the
    // Taskfile wrapper's own docs tell callers to read it because it may
    // not preserve the underlying process exit code.
    let body;
    try {
      body = JSON.parse(stdout);
    } catch {
      return report(name, false, `indeterminate exit did not emit a JSON verdict body on stdout (got: ${JSON.stringify(stdout)}). stderr: ${stderr.trim()}`);
    }
    if (body.outcome !== "indeterminate") {
      return report(name, false, `indeterminate JSON body: expected outcome "indeterminate", got ${JSON.stringify(body.outcome)}`);
    }
    if (typeof body.reason !== "string" || body.reason.length === 0) {
      return report(name, false, `indeterminate JSON body missing a non-empty "reason" string (got ${JSON.stringify(body.reason)})`);
    }
    if (!("rounds_counted" in body) || !("next_round" in body)) {
      return report(name, false, `indeterminate JSON body missing rounds_counted/next_round fields (got ${JSON.stringify(body)})`);
    }
    const problem = checkVerdict(expected, body);
    return report(name, !problem, problem);
  }

  let actual;
  try {
    actual = JSON.parse(stdout);
  } catch {
    return report(name, false, `could not parse stdout as JSON (exit ${status}). stderr: ${stderr.trim()}`);
  }
  const problem = checkVerdict(expected, actual) || checkExitCode(expected, actual, status);
  report(name, !problem, problem);
}

// dev-flow-exit.mjs's exit code IS part of its documented machine contract
// (continue 0, converged 20, diverging 21, capped escalation 22, capped
// advance 25) — review round 2
// (confirmed): the runner previously only parsed and checked stdout,
// leaving a verdict whose JSON was correct but whose process exit code
// disagreed with it (a real regression risk in computeVerdict's own
// return-value plumbing) completely unasserted.
const OUTCOME_EXIT_CODES = { continue: 0, converged: 20, diverging: 21, capped: 22 };

function checkExitCode(expected, actual, status) {
  if (expected.outcome === undefined) return null;
  const cappedAdvance = expected.outcome === "capped" && ["clean", "disabled"].includes(expected.reason);
  const wanted = cappedAdvance ? 25 : OUTCOME_EXIT_CODES[actual.outcome];
  if (wanted === undefined) return `outcome "${actual.outcome}" has no known exit code mapping`;
  if (status !== wanted) return `exit code: outcome "${actual.outcome}" documents exit ${wanted}, process actually exited ${status}`;
  return null;
}

// Builds the TRUSTED closure a --closure fixture re-execs into, from
// whatever devflow-policy.mjs + lib/toml-lite.mjs the
// repository currently ships — never a copy committed under
// ai/schemas/fixtures/, so a --closure fixture can never drift from the
// real reader (see reader-self-modification-boundary/README.md). `layout` is
// the directory the readers sit in below the closure; the default is the one
// the two committed --closure fixtures cover on purpose.
function buildTrustedClosure(layout = "scripts") {
  const tmp = mkdtempSync(path.join(os.tmpdir(), "devflow-closure-"));
  const dir = path.join(tmp, layout);
  mkdirSync(path.join(dir, "lib"), { recursive: true });
  copyFileSync(path.join(SCRIPTS_DIR, "devflow-policy.mjs"), path.join(dir, "devflow-policy.mjs"));
  copyFileSync(path.join(SCRIPTS_DIR, "dev-flow-exit.mjs"), path.join(dir, "dev-flow-exit.mjs"));
  copyFileSync(path.join(SCRIPTS_DIR, "lib", "toml-lite.mjs"), path.join(dir, "lib", "toml-lite.mjs"));
  // The exit engine's other deferred import (harmon-devkit#1239); a real
  // caller materializes the whole asset directory, so it is always there.
  copyFileSync(path.join(SCRIPTS_DIR, "lib", "cap-authorizations.mjs"), path.join(dir, "lib", "cap-authorizations.mjs"));
  copyFileSync(path.join(SCRIPTS_DIR, "lib", "integration-finder-requirements.mjs"), path.join(dir, "lib", "integration-finder-requirements.mjs"));
  // The directive replay (harmon-devkit#1008), another deferred import.
  copyFileSync(path.join(SCRIPTS_DIR, "lib", "directives.mjs"), path.join(dir, "lib", "directives.mjs"));
  return tmp;
}

function runPolicyFixture(name, dir) {
  const invoke = readJsonIfExists(path.join(dir, "invoke.json")) || {};
  const expected = readJsonIfExists(path.join(dir, "expected.json"));
  if (!expected) return report(name, false, "missing expected.json");

  const { entry_script: entryScript, ...restInvoke } = invoke;
  const entryPath = entryScript ? path.join(dir, entryScript) : POLICY_SCRIPT;

  let closureDir = null;
  const args = ["resolve", "--json"];
  if (existsSync(path.join(dir, "policy.toml"))) args.push("--policy", path.join(dir, "policy.toml"));
  if (existsSync(path.join(dir, "registry.json"))) args.push("--registry", path.join(dir, "registry.json"));
  if (existsSync(path.join(dir, "task-targets.json"))) args.push("--task-targets", path.join(dir, "task-targets.json"));
  if (entryScript) {
    closureDir = buildTrustedClosure();
    args.push("--closure", closureDir);
  }
  args.push(...buildArgs(restInvoke, dir));
  // devflow-policy.mjs resolve now refuses to fall back to --registry when
  // a merge-base policy is in play (review round 3, confirmed — mixing
  // trust revisions). A fixture invoking --merge-base-policy without
  // explicitly naming its own --merge-base-registry gets one auto-wired
  // here: registry.merge-base.json when the fixture supplies a distinct
  // one (proving the mismatch-protection itself), else the same
  // registry.json every other fixture already uses (preserving existing
  // merge-base fixtures' behavior without touching each one's invoke.json).
  if (restInvoke["merge-base-policy"] && !restInvoke["merge-base-registry"]) {
    const distinct = path.join(dir, "registry.merge-base.json");
    const shared = path.join(dir, "registry.json");
    if (existsSync(distinct)) args.push("--merge-base-registry", distinct);
    else if (existsSync(shared)) args.push("--merge-base-registry", shared);
  }

  let result;
  try {
    result = run(entryPath, args);
  } finally {
    if (closureDir) rmSync(closureDir, { recursive: true, force: true });
  }
  const { status, stdout, stderr } = result;

  if (expected.resolve_fails) {
    const ok = status === 1;
    const messageOk = expected.message_contains ? stderr.includes(expected.message_contains) : true;
    return report(name, ok && messageOk, ok ? `message did not contain "${expected.message_contains}": ${stderr.trim()}` : `expected exit 1, got ${status}: ${stderr.trim()}`);
  }

  let actual;
  try {
    actual = JSON.parse(stdout);
  } catch {
    return report(name, false, `could not parse stdout as JSON (exit ${status}). stderr: ${stderr.trim()}`);
  }
  // A fixture that declares neither resolve_fails nor
  // cross_validation_error_contains is implicitly claiming resolution
  // succeeds well enough to trust — review round 2 (confirmed):
  // devflow-policy.mjs still emits its resolved JSON on stdout even when
  // cross-validation produced HARD errors (exit 1), so parsing stdout alone
  // let a fixture's field assertions pass while masking a hard failure the
  // fixture never opted into (status 0 clean, or 3 indeterminate-only
  // cross-validation warnings, both remain acceptable).
  // cross_validation_error_contains fixtures deliberately want the JSON
  // body too (to read actual.cross_validation.errors), so they use this
  // path rather than the short-circuiting resolve_fails one above — their
  // own expectation is itself the acknowledgment that exit 1 is legitimate.
  if (status === 1 && !expected.cross_validation_error_contains) {
    return report(name, false, `resolve exited 1 (hard cross-validation error) but expected.json does not declare resolve_fails or cross_validation_error_contains: ${JSON.stringify(actual.cross_validation)}`);
  }
  const problem = checkPolicyResolution(expected, actual);
  report(name, !problem, problem);
}

// ---------------------------------------------------------------------------
// The --closure probe itself (harmon-devkit#1113), for both entrypoints.
// ---------------------------------------------------------------------------

// Where a reader may sit below a closure, first match first. Written out here
// and never read from the code under test: a layout dropped from a reader's
// own list has to fail these cases, not shorten them.
const CLOSURE_LAYOUTS = [
  ".",
  "assets",
  "ai/skills/universal/dev-flow-support/assets",
  ".claude/skills/dev-flow-support/assets",
  ".agents/skills/dev-flow-support/assets",
  "scripts",
];

const PROBE_FIXTURE = path.join(FIXTURES_DIR, "reader-entry-poisoned-sibling-never-executes");
const PROBE_POLICY = path.join(PROBE_FIXTURE, "policy.toml");
const PROBE_ENTRYPOINTS = [
  { script: POLICY_SCRIPT, args: ["resolve", "--policy", PROBE_POLICY, "--json"] },
  {
    script: EXIT_SCRIPT,
    args: [
      "--run", path.join(PROBE_FIXTURE, "run"), "--stage", "review", "--policy", PROBE_POLICY,
      "--current-head", "01".repeat(20), "--json",
      "--validator", path.join(SCRIPTS_DIR, "validate-result-schemas.mjs"),
    ],
  },
];

// Each case gets a scratch root of its own: `closure` is handed to the reader,
// `outside` holds stubs that only a followed link can reach. A stub announces
// itself on stdout, so "it did not run" is asserted, not inferred. A probe that
// hangs ends after 20 seconds with no exit status, which fails its case.
function probeCase(name, { script, args }, body) {
  // Resolved, because the probe names resolved paths in its refusals.
  const root = realpathSync(mkdtempSync(path.join(os.tmpdir(), "devflow-probe-")));
  const tool = path.basename(script, ".mjs");
  const at = (rel) => path.join(root, rel);
  const put = (rel, content) => {
    mkdirSync(path.dirname(at(rel)), { recursive: true });
    writeFileSync(at(rel), content);
  };
  const link = (rel, target) => {
    mkdirSync(path.dirname(at(rel)), { recursive: true });
    symlinkSync(target, at(rel));
  };
  const stub = (rel, label) => put(rel, `console.log("STUB ${label}");\n`);
  const probe = (closure, ...extra) => run(script, [...args, "--closure", closure, ...extra], { timeout: 20_000 });
  mkdirSync(at("closure"));
  stub(`outside/${tool}.mjs`, "outside");
  let problem;
  try {
    problem = body({ reader: `${tool}.mjs`, tool, args, script, at, put, link, stub, probe });
  } catch (err) {
    problem = err.message;
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
  report(`closure-probe/${tool}: ${name}`, !problem, problem);
}

const describeRun = (r) => `exit ${r.status}, stdout ${JSON.stringify(r.stdout.slice(0, 200))}, stderr ${JSON.stringify(r.stderr.slice(0, 400))}`;

// A refusal exits 1, says exactly this, and ran nothing.
function refusalProblem(tool, what, r) {
  const wanted = `${tool}: ${what}; a closure-resident path must be a regular file\n`;
  return r.status === 1 && r.stdout === "" && r.stderr === wanted ? null : `expected only ${JSON.stringify(wanted)}, got ${describeRun(r)}`;
}

function stubProblem(label, r) {
  return r.status === 0 && r.stdout === `STUB ${label}\n` ? null : `expected the ${label} stub to run, got ${describeRun(r)}`;
}

function runClosureProbeCases() {
  // The entrypoints cannot share a module: one that ran before delegation
  // would be the branch's own code. So the two texts are compared instead.
  const probeText = (script) => {
    const found = /^const CLOSURE_READER_PATHS = [^]*?^\];$|^function probeClosure[^]*?^}$/gm;
    return (readFileSync(script, "utf8").match(found) ?? []).join("\n").replaceAll(path.basename(script), "READER");
  };
  const [policyText, exitText] = [POLICY_SCRIPT, EXIT_SCRIPT].map(probeText);
  report(
    "closure-probe: both entrypoints carry the same layouts and the same probe",
    policyText === exitText && policyText.includes("function probeClosure("),
    "CLOSURE_READER_PATHS or probeClosure differs between devflow-policy.mjs and dev-flow-exit.mjs, or is missing",
  );

  for (const entry of PROBE_ENTRYPOINTS) {
    probeCase("refuses a reader that is a link", entry, ({ reader, tool, at, link, probe }) => {
      link(`closure/${reader}`, at(`outside/${reader}`));
      return refusalProblem(tool, `${at(`closure/${reader}`)} is a symlink`, probe(at("closure")));
    });
    probeCase("refuses a link before it reads the candidate for a flag it supports", entry, ({ reader, tool, at, link, probe }) => {
      link(`closure/${reader}`, at(`outside/${reader}`));
      return refusalProblem(tool, `${at(`closure/${reader}`)} is a symlink`, probe(at("closure"), "--merge-base-policy-absent"));
    });
    probeCase("refuses a linked lib/ beside a regular reader", entry, ({ reader, tool, at, put, link, stub, probe }) => {
      put(`closure/${reader}`, 'import "./lib/helper.mjs";\n');
      stub("outside/lib/helper.mjs", "outside lib");
      link("closure/lib", at("outside/lib"));
      return refusalProblem(tool, `${at("closure/lib")} is a symlink`, probe(at("closure")));
    });
    probeCase("refuses a linked file inside lib/", entry, ({ reader, tool, at, put, link, stub, probe }) => {
      put(`closure/${reader}`, 'import "./lib/helper.mjs";\n');
      stub("outside/lib/helper.mjs", "outside lib");
      link("closure/lib/helper.mjs", at("outside/lib/helper.mjs"));
      return refusalProblem(tool, `${at("closure/lib/helper.mjs")} is a symlink`, probe(at("closure")));
    });
    probeCase("refuses a linked schema", entry, ({ reader, tool, at, put, link, stub, probe }) => {
      stub(`closure/${reader}`, "closure");
      put("outside/run.schema.json", "{}\n");
      link("closure/schemas/run.schema.json", at("outside/run.schema.json"));
      return refusalProblem(tool, `${at("closure/schemas/run.schema.json")} is a symlink`, probe(at("closure")));
    });
    if (entry.script === EXIT_SCRIPT) {
      probeCase("refuses a linked devflow-policy.mjs beside the engine", entry, ({ reader, tool, at, put, link, stub, probe }) => {
        put(`closure/${reader}`, 'import "./devflow-policy.mjs";\n');
        stub("outside/devflow-policy.mjs", "outside policy reader");
        link("closure/devflow-policy.mjs", at("outside/devflow-policy.mjs"));
        return refusalProblem(tool, `${at("closure/devflow-policy.mjs")} is a symlink`, probe(at("closure")));
      });
    }
    probeCase("refuses a linked lib/ at a layout that is not the first", entry, ({ reader, tool, at, put, link, stub, probe }) => {
      put(`closure/scripts/${reader}`, 'import "./lib/helper.mjs";\n');
      stub("outside/lib/helper.mjs", "outside lib");
      link("closure/scripts/lib", at("outside/lib"));
      return refusalProblem(tool, `${at("closure/scripts/lib")} is a symlink`, probe(at("closure")));
    });
    probeCase("refuses a link below the reader that stays inside the closure", entry, ({ reader, tool, at, put, link, stub, probe }) => {
      put(`closure/${reader}`, 'import "./lib/helper.mjs";\n');
      stub("closure/other/helper.mjs", "inside helper");
      link("closure/lib/helper.mjs", "../other/helper.mjs");
      return refusalProblem(tool, `${at("closure/lib/helper.mjs")} is a symlink`, probe(at("closure")));
    });
    probeCase("refuses links that lead back to their own directory", entry, ({ reader, tool, at, link, stub, probe }) => {
      stub(`closure/${reader}`, "closure");
      link("closure/loop-a", ".");
      link("closure/loop-b", ".");
      const r = probe(at("closure"));
      const problems = ["loop-a", "loop-b"].map((name) => refusalProblem(tool, `${at(`closure/${name}`)} is a symlink`, r));
      return problems.includes(null) ? null : problems[0];
    });
    probeCase("refuses a link to a directory it may not read", entry, ({ reader, tool, at, link, stub, probe }) => {
      stub(`closure/${reader}`, "closure");
      mkdirSync(at("outside/locked"));
      link("closure/locked", at("outside/locked"));
      chmodSync(at("outside/locked"), 0o000);
      try {
        return refusalProblem(tool, `${at("closure/locked")} is a symlink`, probe(at("closure")));
      } finally {
        chmodSync(at("outside/locked"), 0o700);
      }
    });
    probeCase("refuses a fifo in the reader's place", entry, ({ reader, tool, at, probe }) => {
      const made = spawnSync("mkfifo", [at(`closure/${reader}`)], { encoding: "utf8" });
      if (made.status !== 0) return `mkfifo failed: ${made.error?.message ?? made.stderr}`;
      return refusalProblem(tool, `${at(`closure/${reader}`)} is not a regular file`, probe(at("closure")));
    });
    probeCase("refuses a layout it cannot look at, here behind a link loop", entry, ({ reader, tool, at, link, stub, probe }) => {
      link("closure/.claude/skills", "skills");
      stub(`closure/scripts/${reader}`, "later layout");
      const r = probe(at("closure"));
      return r.status === 1 && r.stdout === "" && r.stderr.startsWith(`${tool}: ELOOP: `) ? null : `expected an ELOOP refusal, got ${describeRun(r)}`;
    });
    probeCase("refuses a dangling link instead of taking a later layout", entry, ({ reader, tool, at, link, stub, probe }) => {
      link(`closure/${reader}`, at("nowhere"));
      stub(`closure/scripts/${reader}`, "later layout");
      return refusalProblem(tool, `${at(`closure/${reader}`)} is a symlink`, probe(at("closure")));
    });
    probeCase("refuses a candidate that is a directory", entry, ({ reader, tool, at, stub, probe }) => {
      stub(`closure/${reader}/index.mjs`, "directory");
      return refusalProblem(tool, `${at(`closure/${reader}`)} is not a regular file`, probe(at("closure")));
    });
    probeCase("refuses a reader reached through a directory link that leaves the closure", entry, ({ reader, tool, at, link, stub, probe }) => {
      stub(`outside/skills/dev-flow-support/assets/${reader}`, "outside tree");
      link("closure/.claude/skills", at("outside/skills"));
      const found = at(`closure/.claude/skills/dev-flow-support/assets/${reader}`);
      return refusalProblem(tool, `${found} resolves outside ${at("closure")}`, probe(at("closure")));
    });
    probeCase("refuses a tree outside the closure before it walks that tree", entry, ({ reader, tool, at, link, stub, probe }) => {
      stub(`outside/skills/dev-flow-support/assets/${reader}`, "outside tree");
      link("outside/skills/dev-flow-support/assets/another-link", at("nowhere"));
      link("closure/.claude/skills", at("outside/skills"));
      const found = at(`closure/.claude/skills/dev-flow-support/assets/${reader}`);
      return refusalProblem(tool, `${found} resolves outside ${at("closure")}`, probe(at("closure")));
    });
    // One path, two readings. The file system follows `hop` before it goes up
    // and arrives below x/. Node up to 24 goes up first and arrives elsewhere;
    // Node 26 reads the path as the file system does. What is checked has to be
    // what Node starts, so these cases ask the running Node where it arrives and
    // take the expected result from that, never from a version number.
    const readings = (at, rel, fileSystem, upFirst) => {
      const native = realpathSync.native(at(rel));
      const node = realpathSync(at(rel));
      if (native !== at(fileSystem) || ![native, at(upFirst)].includes(node)) {
        throw new Error(`the case is not set up: the file system arrives at ${native}, Node at ${node}`);
      }
      return { started: node === native ? fileSystem : upFirst, differ: node !== native };
    };
    // The bad file goes to the place that Node starts. Where the readings differ,
    // a clean reader lies at the other place, for a probe that looks there.
    const twoReadings = ({ reader, at, put, link }, clean = 'console.log("STUB the place Node does not start");\n') => {
      const [fileSystem, upFirst] = ["closure/x", "closure/.claude"].map((dir) => `${dir}/elsewhere/dev-flow-support/assets`);
      for (const dir of ["closure/x/y", fileSystem, upFirst]) put(`${dir}/README`, "");
      link("closure/.claude/hop", "../x/y");
      link("closure/.claude/skills", "hop/../elsewhere");
      const found = readings(at, "closure/.claude/skills/dev-flow-support/assets", fileSystem, upFirst);
      if (found.differ) put(`${fileSystem}/${reader}`, clean);
      return found;
    };
    probeCase("refuses a linked reader at the place that Node starts", entry, (c) => {
      const { started } = twoReadings(c);
      c.link(`${started}/${c.reader}`, c.at(`outside/${c.reader}`));
      return refusalProblem(c.tool, `${c.at(`${started}/${c.reader}`)} is a symlink`, c.probe(c.at("closure")));
    });
    probeCase("refuses a linked lib/ at the place that Node starts", entry, (c) => {
      const { started } = twoReadings(c);
      c.put(`${started}/${c.reader}`, 'import "./lib/helper.mjs";\n');
      c.stub("outside/lib/helper.mjs", "outside lib");
      c.link(`${started}/lib`, c.at("outside/lib"));
      return refusalProblem(c.tool, `${c.at(`${started}/lib`)} is a symlink`, c.probe(c.at("closure")));
    });
    // With one reading, a missing reader is an ordinary layout that is not there.
    probeCase("takes no later layout when only the place that Node starts has no reader", entry, (c) => {
      const { started, differ } = twoReadings(c);
      c.stub(`closure/scripts/${c.reader}`, "later layout");
      const r = c.probe(c.at("closure"));
      return differ ? refusalProblem(c.tool, `${c.at(`${started}/${c.reader}`)} is not a regular file`, r) : stubProblem("later layout", r);
    });
    probeCase("checks the flags a reader supports in the file that Node starts", entry, (c) => {
      const { started } = twoReadings(c, "// merge-base-policy-absent\n");
      c.stub(`${started}/${c.reader}`, "a reader without the flag");
      const r = c.probe(c.at("closure"), "--merge-base-policy-absent");
      return r.status === 1 && r.stdout === "" && r.stderr.includes("predates --merge-base-policy-absent") ? null : `expected the flag refusal, got ${describeRun(r)}`;
    });
    probeCase("runs the closure that the caller filled, or refuses when Node reads its path as another", entry, ({ reader, tool, at, put, link, stub, probe }) => {
      put("x/y/README", "");
      stub(`x/closure/scripts/${reader}`, "the closure the caller filled");
      stub(`closure/scripts/${reader}`, "another closure");
      link("hop", "x/y");
      link("given", "hop/../closure");
      const { differ } = readings(at, "given", "x/closure", "closure");
      const r = probe(at("given"));
      return differ ? refusalProblem(tool, `${at(`given/scripts/${reader}`)} resolves outside ${at("given")}`, r) : stubProblem("the closure the caller filled", r);
    });
    // Root may search any directory, so this refusal cannot be provoked there.
    if (process.getuid?.() !== 0) {
      probeCase("refuses a layout it may not search instead of taking a later one", entry, ({ reader, tool, at, stub, probe }) => {
        stub(`closure/assets/${reader}`, "locked layout");
        stub(`closure/scripts/${reader}`, "later layout");
        chmodSync(at("closure/assets"), 0o000);
        try {
          const r = probe(at("closure"));
          return r.status === 1 && r.stdout === "" && r.stderr.startsWith(`${tool}: EACCES: `) ? null : `expected an EACCES refusal, got ${describeRun(r)}`;
        } finally {
          chmodSync(at("closure/assets"), 0o700);
        }
      });
    }

    // The link's target is a directory that no layout names: skipping the link
    // would find no reader at all.
    probeCase("accepts a directory link that stays inside the closure", entry, ({ reader, at, link, stub, probe }) => {
      stub(`closure/elsewhere/dev-flow-support/assets/${reader}`, "inside");
      link("closure/.claude/skills", "../elsewhere");
      return stubProblem("inside", probe(at("closure")));
    });
    probeCase("accepts an inside link to a directory whose name starts with two dots", entry, ({ reader, at, link, stub, probe }) => {
      stub(`closure/..real/dev-flow-support/assets/${reader}`, "..real");
      link("closure/.claude/skills", "../..real");
      return stubProblem("..real", probe(at("closure")));
    });
    for (const name of ["ai", ".claude"]) {
      probeCase(`takes a later layout when ${name} is a regular file`, entry, ({ reader, at, put, stub, probe }) => {
        put(`closure/${name}`, "");
        stub(`closure/scripts/${reader}`, "later layout");
        return stubProblem("later layout", probe(at("closure")));
      });
    }
    probeCase("takes a later layout when .claude/skills is a link to nothing", entry, ({ reader, at, link, stub, probe }) => {
      link("closure/.claude/skills", at("nowhere"));
      stub(`closure/scripts/${reader}`, "later layout");
      return stubProblem("later layout", probe(at("closure")));
    });
    probeCase("accepts a closure path that is itself a link", entry, ({ reader, at, link, stub, probe }) => {
      stub(`closure/scripts/${reader}`, "linked closure");
      link("given", "closure");
      return stubProblem("linked closure", probe(at("given")));
    });
    probeCase("accepts a closure below a linked temporary directory", entry, ({ reader, at, link, stub, probe }) => {
      stub(`closure/scripts/${reader}`, "linked parent");
      link("tmp-link", at("."));
      return stubProblem("linked parent", probe(at("tmp-link/closure")));
    });

    probeCase("takes the first layout that has a reader", entry, ({ reader, at, stub, probe }) => {
      for (const layout of CLOSURE_LAYOUTS) stub(path.join("closure", layout, reader), layout);
      for (const layout of CLOSURE_LAYOUTS) {
        const problem = stubProblem(layout, probe(at("closure")));
        if (problem) return problem;
        rmSync(at(path.join("closure", layout, reader)));
      }
      const none = probe(at("closure"));
      return none.status === 1 && none.stderr.includes("the reader must land on the merge base") ? null : `with no reader left: ${describeRun(none)}`;
    });

    // The real reader answers as it does without --closure. A line put at the
    // top of the closure's copy proves that this copy gave the answer.
    const direct = run(entry.script, entry.args);
    const sameAnswer = (r) => r.status === direct.status && r.stdout === direct.stdout && direct.stdout.startsWith("{");
    for (const layout of CLOSURE_LAYOUTS) {
      probeCase(`runs the real reader at ${layout}`, entry, ({ reader, probe }) => {
        const closure = buildTrustedClosure(layout);
        try {
          const copy = path.join(closure, layout, reader);
          writeFileSync(copy, readFileSync(copy, "utf8").replace("\n", '\nconsole.error("CLOSURE COPY RAN");\n'));
          const r = probe(closure);
          return sameAnswer(r) && r.stderr.includes("CLOSURE COPY RAN\n") ? null : describeRun(r);
        } finally {
          rmSync(closure, { recursive: true, force: true });
        }
      });
    }
    probeCase("accepts the package's own assets directory", entry, ({ probe }) => {
      const r = probe(SCRIPTS_DIR);
      return sameAnswer(r) ? null : describeRun(r);
    });
  }
}

// A run's added finders against the registry (harmon-devkit#831). Every case
// starts from a run that converges, so an unchecked finder shows as exit 20.
// `flag` adds the finder on the command line, `persisted` in run.json alone.
function runSelectionCases() {
  const root = mkdtempSync(path.join(os.tmpdir(), "devflow-selection-"));
  const json = (name, value) => {
    const file = path.join(root, name);
    mkdirSync(path.dirname(file), { recursive: true });
    writeFileSync(file, JSON.stringify(value));
    return file;
  };
  const registry = json("registry.json", {
    finders: [
      { slug: "copilot-verification", surface: "local-cli", stages: ["review"] },
      { slug: "good", surface: "local-cli", kind: "cli", role: "challenger", stages: ["challenge"] },
      { slug: "wrong-surface", surface: "pr-cloud" },
      { slug: "wrong-kind", surface: "local-cli", kind: "pr" },
      { slug: "wrong-role", surface: "local-cli", kind: "cli", role: "reviewer" },
      { slug: "wrong-stage", surface: "local-cli", stages: ["review"] },
    ],
  });
  // Allows every finder the cases add, so that using it by mistake is a pass.
  const lax = json("lax.json", {
    finders: ["copilot-verification", "good", "ghost", "wrong-surface", "wrong-kind", "wrong-role", "wrong-stage"].map((slug) => ({ slug, surface: "local-cli" })),
  });
  const malformed = json("malformed.json", { finders: {} });
  const sources = {
    review: { dir: path.join(FIXTURES_DIR, "copilot-only-round"), configured: { challenge: "copilot-adversarial", review: "copilot-verification" } },
    integration: { dir: path.join(FIXTURES_DIR, "integration-p2-only-pair-converges"), configured: { integration: "codex-cli" } },
  };
  // invocation HOW SLUG — the engine's arguments for one added finder. `entry`
  // overrides fields of the persisted record.
  let runs = 0;
  const invocation = (how, slug, { at = "review", stage = at === "review" ? "challenge" : at, entry = {} } = {}) => {
    const { dir, configured } = sources[at];
    let runDir = path.join(dir, "run");
    if (how === "persisted") {
      const copy = path.join(root, `run-${++runs}`);
      cpSync(runDir, copy, { recursive: true });
      const record = readJsonIfExists(path.join(copy, "run.json"));
      record.finder_selection = [{ stage, configured: [configured[stage]], requested: [slug], effective: [configured[stage], slug], ...entry }];
      writeFileSync(path.join(copy, "run.json"), JSON.stringify(record));
      runDir = copy;
    }
    const args = ["--run", runDir, "--stage", at, "--policy", path.join(dir, "policy.toml"), "--json"];
    if (at === "review") args.push("--current-head", "0101010101010101010101010101010101010101");
    if (how === "flag") args.push("--add-finder", `${stage}:${slug}`);
    return args;
  };
  const check = (name, args, problemOf) => {
    const r = run(EXIT_SCRIPT, args, { timeout: 20_000 });
    const problem = problemOf(r);
    report(`selection: ${name}`, !problem, problem && `${problem}: ${describeRun(r)}`);
  };
  const refusal = (text) => (r) =>
    r.status === 1 && r.stdout === "" && r.stderr === `dev-flow-exit: policy fails cross-validation: ${text}\n` ? null : `expected the refusal ${JSON.stringify(text)}`;
  const failure = (text) => (r) => (r.status === 1 && r.stdout === "" && r.stderr.includes(text) ? null : `expected exit 1 naming ${JSON.stringify(text)}`);
  const converged = (r) => (r.status === 20 && JSON.parse(r.stdout).outcome === "converged" ? null : "expected a converged verdict");
  const unusedFlag = "; --registry does not count under a merge base, pass --merge-base-registry";
  const unchecked = (why, hint = "") => (r) => {
    if (r.status !== 2) return "expected exit 2";
    const body = JSON.parse(r.stdout);
    return body.outcome === "indeterminate" && body.code === "finder-selection-unchecked" && body.reason === `${why} — per-run finder additions could not be checked${hint}` ? null : `expected an unchecked selection: ${why}`;
  };

  try {
    for (const [slug, why] of [
      ["ghost", 'adds unknown finder "ghost"'],
      ["wrong-surface", "whose surface is pr-cloud, on a pre-PR stage"],
      ["wrong-kind", 'whose kind "pr" and role'],
      ["wrong-role", 'whose kind "cli" and role "reviewer" cannot run here'],
      ["wrong-stage", "whose registry entry permits only stage(s) review"],
    ]) {
      // The reader's own words for the same request are what the engine must say.
      const resolved = run(POLICY_SCRIPT, ["resolve", "--policy", path.join(sources.review.dir, "policy.toml"), "--registry", registry, "--add-finder", `challenge:${slug}`, "--json"]);
      const text = resolved.status === 1 ? JSON.parse(resolved.stdout).cross_validation.errors.find((e) => e.includes(slug) && e.includes(why)) : undefined;
      report(`selection: the reader refuses ${slug}`, text !== undefined, describeRun(resolved));
      for (const how of ["flag", "persisted"]) check(`${how}, ${slug}`, [...invocation(how, slug), "--registry", registry], refusal(text));
    }
    for (const how of ["flag", "persisted"]) {
      const added = (slug, options) => invocation(how, slug, options);
      const governed = ["--merge-base-policy", path.join(sources.review.dir, "policy.toml")];
      check(`${how}, a finder the registry allows`, [...added("good"), "--registry", registry], converged);
      check(`${how}, no registry`, added("good"), unchecked("no registry was supplied"));
      check(`${how}, a registry of the wrong shape`, [...added("good"), "--registry", malformed], unchecked("the registry is malformed"));
      check(`${how}, a registry that cannot be read`, [...added("good"), "--registry", path.join(root, "absent.json")], failure("could not read/parse the registry"));
      check(`${how}, only the branch's registry under a merge base`, [...added("ghost"), ...governed, "--registry", lax], unchecked("no registry was supplied", unusedFlag));
      check(`${how}, only the branch's registry, merge base without a policy`, [...added("ghost"), "--merge-base-policy-absent", "--registry", lax], unchecked("no registry was supplied", unusedFlag));
      check(`${how}, the merge base's registry governs`, [...added("ghost"), ...governed, "--registry", lax, "--merge-base-registry", registry], refusal('[stage.challenge] per-run selection adds unknown finder "ghost"'));
      check(`${how}, the registries swapped`, [...added("ghost"), ...governed, "--registry", registry, "--merge-base-registry", lax], converged);
      check(`${how}, at the integration stage`, [...added("ghost", { at: "integration" }), "--registry", registry], refusal('[stage.integration] per-run selection adds unknown finder "ghost"'));
      check(`${how}, at the integration stage without a registry`, added("ghost", { at: "integration" }), unchecked("no registry was supplied"));
      // Nothing was added, so a registry that is not there must not matter.
      check(`${how}, a configured finder again`, added("copilot-adversarial", { entry: { effective: ["copilot-adversarial"] } }), converged);
      check(`${how}, a configured finder again, the registry unread`, [...added("copilot-adversarial", { entry: { effective: ["copilot-adversarial"] } }), "--registry", path.join(root, "absent.json")], converged);

      // Today's engines name the registry flag in a comment and ignore it.
      const closure = path.join(root, `closure-${how}`);
      mkdirSync(closure);
      writeFileSync(path.join(closure, "dev-flow-exit.mjs"), '// --add-finder --select-finder finder_selection\n// No --registry / --merge-base-registry here.\nconsole.log("OLD ENGINE RAN");\n');
      check(`${how}, a closure engine without the check`, [...added("ghost"), "--registry", registry, "--closure", closure], failure("does not check added finders against the registry"));
    }
    check("a closure engine without the check still judges a run that added nothing", [...invocation("none"), "--closure", path.join(root, "closure-flag")], (r) =>
      r.status === 0 && r.stdout === "OLD ENGINE RAN\n" ? null : "expected the closure engine to run");
    // A repeated --run: the guard reads the run that the engine will judge.
    const [clean, selecting] = [invocation("none").slice(0, 2), invocation("persisted", "ghost")];
    const oldClosure = ["--closure", path.join(root, "closure-flag")];
    check("a repeated --run, the last one adds a finder", [...clean, ...selecting, ...oldClosure], failure("does not check added finders against the registry"));
    check("a repeated --run, the last one adds nothing", [...selecting, ...clean, ...oldClosure], (r) => (r.status === 0 && r.stdout === "OLD ENGINE RAN\n" ? null : "expected the closure engine to run"));
    check("the record cannot call its added finder configured", [...invocation("persisted", "ghost", { entry: { configured: ["copilot-adversarial", "ghost"] } }), "--registry", registry], refusal('[stage.challenge] per-run selection adds unknown finder "ghost"'));
    check("the record cannot leave its added finder unrequested", invocation("persisted", "ghost", { entry: { requested: [] } }), unchecked("no registry was supplied"));
    check("a malformed request at the integration stage", [...invocation("none", "", { at: "integration" }), "--add-finder", "nonsense"], failure('--add-finder expects <stage>:<finder-slug>, got "nonsense"'));
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

function main() {
  if (!existsSync(FIXTURES_DIR)) {
    console.error(`no fixtures directory at ${FIXTURES_DIR}`);
    process.exit(1);
  }
  const names = readdirSync(FIXTURES_DIR).sort();
  for (const name of names) {
    const dir = path.join(FIXTURES_DIR, name);
    if (existsSync(path.join(dir, "run"))) {
      runExitFixture(name, dir);
    } else {
      runPolicyFixture(name, dir);
    }
  }
  runClosureProbeCases();
  runSelectionCases();
  console.log(`\n${passes} passed, ${failures} failed`);
  process.exit(failures > 0 ? 1 : 0);
}

main();
